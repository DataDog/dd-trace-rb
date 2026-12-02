require "json"
require "open3"
require "set"
require "tempfile"

# The unity build compiles miteruby's .c files as one translation unit. We look for mistakes
# a maintainer could reasonably make where both builds compile but the profiler behaves
# differently. A missing include that only breaks the split build is easy to diagnose there.
# Deliberate attempts to evade detection are outside the scope of this check.
#
# * One .c file can use another's private static function or variable if its declaration
#   appears earlier in the unity build. Intentional cross-file helpers use MITERUBY_INTERNAL.
#   Even a block-scope `extern int count;` or function prototype can bind to the earlier
#   file's static definition when the split build would use an external symbol.
# * Two .c files can end up sharing one private object. If one defines `static int state = 7;`
#   and the other declares `static int state;`, the latter starts at 7 in unity and 0 in a split build.
# * A static variable defined in a header gives each translation unit its own copy, while
#   the unity build shares one copy. We flag mutable state, observable object identity and statics
#   inside inline functions when multiple .c files can share them. Example: `static int next_id;` in serializer.h.
#   Reading a shared header's `static const int width` by value is fine. Comparing its address can expose the difference.
# * A macro defined in one of our .c files can change later code, including bundled libraries.
#   Defining PB_ENCODE_ARRAYS_UNPACKED in consumer.c would disable packed arrays in nanopb.
#   Bundled .c files can likewise change later profiler code.
#
# We run Clang on miteruby_unity.c with the extension Makefile's flags, so the JSON AST
# covers the code active in this build. For references in .c files and headers, we follow declaration
# IDs back to the definition, using the expansion site for macros. A header can use names
# private to the .c file that included it, even through another header.
# MITERUBY_INTERNAL expands to static, so we look for the marker in the definition's source.
# For headers, we look for static variable declarations at any nesting depth.
#
# Macro uses disappear before the AST is built. Clang's -E -dD shows which definitions survive
# each include. In a temporary copy of the unity file we mark those macros deprecated after the
# include, so Clang itself reports expansions and conditional tests in the files that follow.
# A guarded header can retain the configuration from its first include even after a macro
# is undefined. For nanopb, miteruby_unity.c checks the resulting buffer-only callback type.
# Clang omits push_macro/pop_macro pragmas from -dD, so a restored definition can be misattributed.
class MiterubyUnitySpecHelper
  BUILD_SETTINGS = %w[NDEBUG PB_BUFFER_ONLY PB_ENABLE_MALLOC PB_FIELD_32BIT].freeze

  Findings = Struct.new(:private_linkage, :header_state, :macro_leaks)
  IncludeBoundary = Struct.new(:source, :macros)

  def initialize(build_dir)
    ext = File.expand_path("../../../ext/datadog_profiling_native_extension", __dir__)
    @build_dir = build_dir
    @miteruby_dir = File.join(ext, "miteruby") + "/"
    @unity = File.join(ext, "miteruby_unity.c")
    @sources = Dir["#{@miteruby_dir}*.c"]
    @headers = Dir["#{@miteruby_dir}*.h", "#{ext}/miteruby_unity.h"]
    @owned_files = (@sources + @headers).map { |file| [file, File.binread(file)] }.to_h
    @macro_sources = Dir["#{@miteruby_dir}**/*.c"]
    @extension_headers = Dir["#{ext}/*.h"]
    @macro_changes = Hash.new { |hash, name| hash[name] = [] }
    @header_sources = Hash.new { |hash, file| hash[file] = Set.new }
    @private_header_definitions = {}
    @header_constants = {}
    @findings = Findings.new([], [], [])
    @definitions = {}
    @first_decl = {}
    @static_linkage = {}
    @references = []
  end

  def analyze
    boundaries, history = macro_definitions
    Tempfile.create(["miteruby-unity", ".c"]) do |probe|
      File.foreach(@unity).with_index(1) do |text, number|
        if (boundary = boundaries.fetch(number, nil))
          probe.puts "struct miteruby_ast_include_#{number};"
          boundary.macros.each do |name|
            probe.puts %(#pragma clang deprecated(#{name}, "miteruby file-local macro"))
          end
        end
        if number == 1 || boundary
          probe.puts "#line #{number} #{JSON.generate(@unity)}"
        end
        probe.write(text)
      end
      probe.flush
      check_probe(probe.path, boundaries, history)
    end

    raise "No file-local miteruby definitions found in the Clang AST" if @definitions.empty?

    first_uses = {}
    @references.each do |id, use, source|
      first_uses[[@first_decl.fetch(id, id), source]] ||= use
    end
    first_uses.each do |(entity, source), use|
      owners = @definitions[entity]
      owners ||= @private_header_definitions[entity] unless source == @unity
      next unless owners && !owners.key?(source)

      definition, name, shared = owners.each_value.first
      next if shared

      @findings.private_linkage << "#{position(use, source)}: '#{name}' is private to #{position(definition)}"
    end
    @findings.each(&:uniq!)
    @findings
  end

  private

  def check_probe(path, boundaries, history)
    Tempfile.create("miteruby-clang-errors") do |errors|
      complete = IO.popen(["make", "-s", "-f", "Makefile", "-f", "-", "miteruby_ast", "probe=#{path}"], "r+", chdir: @build_dir, err: errors) do |ast|
        ast.puts "miteruby_ast:"
        ast.puts "\t@clang $(INCFLAGS) $(CPPFLAGS) $(CFLAGS) -Wno-error -Wno-everything -Wdeprecated-pragma " \
          "-fno-color-diagnostics -fno-caret-diagnostics -iquote \"$(srcdir)\" -fsyntax-only -Xclang -ast-dump=json \"$(probe)\""
        ast.close_write
        read_ast(ast, boundaries)
      end
      errors.rewind
      raise "Clang AST check failed:\n#{errors.read}" unless $?.success? && complete
      check_macro_uses(errors, history)
    end
  end

  def check_macro_uses(warnings, history)
    stack = []
    warnings.each_line do |warning|
      if (frame = warning.match(/\AIn file included from (.+):(\d+):$/))
        stack << [File.expand_path(frame[1], @build_dir), frame[2].to_i]
        next
      end
      include_stack = stack
      stack = []
      match = warning.match(/\A(.+):(\d+):\d+: warning: macro '([^']+)'.*miteruby file-local macro/)
      next unless match
      file = File.expand_path(match[1], @build_dir)
      next unless macro_use_file?(file)

      line = match[2].to_i
      name = match[3]
      changes = history.fetch([include_stack, file])
      change = changes.keys.reverse_each.find { |number| number <= line }
      sequence = changes.fetch(change)
      _, owner = @macro_changes.fetch(name).reverse_each.find { |index, _| index <= sequence }
      source = (include_stack.map(&:first) << file).reverse_each.find { |path| @macro_sources.include?(path) } || @unity
      if owner && owner != source && (@sources.include?(owner) || @sources.include?(source))
        use = position({"file" => file, "line" => line}, source)
        @findings.macro_leaks << "#{use}: macro '#{name}' is private to #{File.basename(owner)}"
      end
    end
  end

  def macro_definitions
    recipe = "miteruby_macros:\n\t@clang $(INCFLAGS) $(CPPFLAGS) $(CFLAGS) -w -E -dD -dI -H -fshow-skipped-includes \"$(srcdir)/miteruby_unity.c\"\n"
    output, errors, status = Open3.capture3("make", "-s", "-f", "Makefile", "-f", "-", "miteruby_macros", stdin_data: recipe, chdir: @build_dir)
    raise "Clang preprocessing failed:\n#{errors}" unless status.success?

    collect_header_sources(errors)

    owners = {}
    history = Hash.new { |hash, file| hash[file] = {} }
    boundaries = Hash.new { |hash, line| hash[line] = IncludeBoundary.new(nil, []) }
    stack = []
    file = nil
    line = 0
    settings = {}
    incoming_settings = {}
    output.each_line.with_index do |text, index|
      case text
      when /\A# (\d+) "([^"]+)"(.*)/
        previous_file = file
        previous_line = line
        line = $1.to_i
        file = File.expand_path($2, @build_dir)
        flags = $3.split
        if flags.include?("1")
          stack << [previous_file, previous_line]
          if previous_file == @unity && @macro_sources.include?(file)
            boundaries[previous_line].source = file
            incoming_settings = settings.dup
          end
        elsif flags.include?("2")
          stack.pop
          if file == @unity && @macro_sources.include?(previous_file)
            BUILD_SETTINGS.each do |name|
              if settings[name] != incoming_settings[name]
                @findings.macro_leaks << "#{File.basename(previous_file)} changes #{name} for subsequent unity sources"
              end
            end
            macros = owners.select { |_, owner| owner == previous_file }.keys
            boundaries[line] = IncludeBoundary.new(@unity, macros)
          end
        end
      when /\A#(define|undef) (\w+)/
        name = $2
        defined_here = $1 == "define"
        settings[name] = defined_here ? text.strip : nil if BUILD_SETTINGS.include?(name)
        if defined_here && @macro_sources.include?(file)
          owners[name] = file
          @macro_changes[name] << [index, file]
        elsif owners.delete(name)
          @macro_changes[name] << [index, nil]
        end
        line += 1
      else
        line += 1
        next
      end
      history[[stack.dup, file]][line] = index if macro_use_file?(file)
    end
    [boundaries, history]
  end

  def collect_header_sources(trace)
    includes = Hash.new { |hash, file| hash[file] = Set.new }
    stack = [@unity]
    trace.each_line do |line|
      next unless (match = /\A(\.+) (.+)$/.match(line))
      depth = match[1].size
      file = File.expand_path(match[2], @build_dir)
      includes[stack.fetch(depth - 1)] << file
      stack[depth] = file
    end

    # Clang skips a guarded wrapper on its second include. Its nested headers still belong to both sources.
    @macro_sources.each do |source|
      pending = [source]
      visited = Set.new
      until pending.empty?
        file = pending.pop
        next unless visited.add?(file)
        @header_sources[file] << source if @headers.include?(file)
        pending.concat(includes[file].to_a)
      end
    end
  end

  def macro_use_file?(file)
    file.start_with?(@miteruby_dir) || @extension_headers.include?(file)
  end

  def read_ast(ast, boundaries)
    source = @unity
    # The bundled libraries make the full JSON dump hundreds of MB. Clang prints each
    # top-level declaration at the same indentation, so we only need one in memory at a time.
    ast.each_line { |line| break if line == "  \"inner\": [\n" }
    ast.each_line("\n    }") do |chunk|
      json = chunk.strip.delete_prefix(",")
      return true if json == "]\n}"
      decl = JSON.parse(json, max_nesting: false)
      # Clang gives header references their immediate includer. These markers also identify
      # the enclosing .c file when the same nested header is expanded more than once.
      if decl["kind"] == "RecordDecl" && /\Amiteruby_ast_include_(\d+)\z/.match(decl["name"])
        source = boundaries.fetch($1.to_i).source
      end
      visit(decl, source)
      record_definition(decl) if ["VarDecl", "FunctionDecl"].include?(decl["kind"])
    end
    false
  end

  def visit(value, source, parent = nil)
    case value
    when Array
      value.each { |item| visit(item, source, parent) }
    when Hash
      if value.key?("offset")
        # Clang omits the filename when it matches the previous source location in dump order.
        @last_file = File.expand_path(value["file"], @build_dir) if value["file"]
        value["file"] = @last_file
      else
        if (previous = value["previousDecl"])
          @first_decl[value.fetch("id")] = @first_decl.fetch(previous, previous)
        end
        value.each_value { |item| visit(item, source, value) }
        if previous && (value["storageClass"] == "extern" || value["kind"] == "FunctionDecl" && !value["storageClass"])
          record_reference(previous, value.fetch("loc"), source)
        end
        case value["kind"]
        when "VarDecl"
          check_header_variable(value) if value["storageClass"] == "static"
        when "DeclRefExpr"
          id = value.fetch("referencedDecl").fetch("id")
          if parent["castKind"] != "LValueToRValue" && (constant = @header_constants[@first_decl.fetch(id, id)])
            report_header_variable(constant)
          end
          record_reference(id, value.fetch("range").fetch("begin"), source)
        end
      end
    end
  end

  def record_reference(id, loc, source)
    use = expansion(loc)
    @references << [id, use, source] if @owned_files.key?(use["file"])
  end

  def expansion(loc)
    loc.fetch("expansionLoc", loc)
  end

  def check_header_variable(decl)
    loc = expansion(decl.fetch("loc"))
    return unless @headers.include?(loc["file"])

    id = decl.fetch("id")
    entity = @first_decl.fetch(id, id)
    sources = @header_sources[loc.fetch("file")]
    if sources.one?
      @private_header_definitions[entity] = {sources.first => [loc, decl.fetch("name"), false]}
      return
    end

    type = decl.fetch("type").fetch("qualType")
    if type.start_with?("const ") && !type.include?("*")
      @header_constants[entity] = decl
    else
      report_header_variable(decl)
    end
  end

  def report_header_variable(decl)
    loc = expansion(decl.fetch("loc"))
    @findings.header_state << "#{position(loc)}: static variable '#{decl.fetch("name")}' in a header gets a separate copy per translation unit"
  end

  def record_definition(decl)
    id = decl.fetch("id")
    entity = @first_decl.fetch(id, id)
    @static_linkage[entity] = true if decl["storageClass"] == "static"
    loc = expansion(decl.fetch("loc"))
    return unless @static_linkage[entity] && @sources.include?(loc["file"])
    return if decl["kind"] == "VarDecl" && decl["storageClass"] == "extern" && !decl.key?("init")
    return if decl["kind"] == "FunctionDecl" && !Array(decl["inner"]).any? { |child| child["kind"] == "CompoundStmt" }

    # Both spellings have static linkage in the AST. Read the specifiers on the definition itself.
    start = expansion(decl.fetch("range").fetch("begin"))
    prefix = @owned_files.fetch(loc.fetch("file")).byteslice(start.fetch("offset")...loc.fetch("offset"))
    shared = prefix.to_s.scan(%r{/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"|\w+}m).include?("MITERUBY_INTERNAL")

    owners = (@definitions[entity] ||= {})
    return if owners.key?(loc["file"])

    name = decl.fetch("name")
    unless owners.empty?
      first, = owners.values.first
      @findings.private_linkage << "#{position(loc)}: '#{name}' shares a private object with #{position(first)} in the unity build"
    end
    owners[loc["file"]] = [loc, name, shared]
  end

  def position(loc, source = nil)
    file = loc.fetch("file")
    line = loc["line"] || @owned_files.fetch(file).byteslice(0, loc.fetch("offset")).count("\n") + 1
    location = "#{File.basename(file)}:#{line}"
    (source && @headers.include?(file)) ? "#{location} (included by #{File.basename(source)})" : location
  end
end

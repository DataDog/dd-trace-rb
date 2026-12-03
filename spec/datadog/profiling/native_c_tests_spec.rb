require "datadog/profiling/spec_helper"
require "open3"

# Runs the standalone C tests in this directory (*_test.c). Each is built as a Ruby extension with the profiling native
# extension's generated Makefile, so it gets the extension's flags and links like it, with Ruby symbols resolved when
# loaded. Requiring it runs the tests, in a separate Ruby process so a failing assert aborts that process, not RSpec.
RSpec.describe "profiling native extension C tests" do
  before(:context) { skip_if_profiling_not_supported }

  # Tests include whole sources whose functions become static, so the ones a test doesn't call are expected to be unused.
  # Extension objects go through an archive so the linker only pulls in those a test needs, not ones referencing code
  # that the test replaced with its own copy.
  let(:recipe) do
    <<~MAKE
      profiling_c_test:
      \trm -f $(archive) && $(AR) rcs $(archive) $(filter-out $(exclude),$(OBJS))
      \t$(CC) $(INCFLAGS) $(CPPFLAGS) $(CFLAGS) -UNDEBUG -Wno-error -Wno-unused-function -I$(srcdir)/miteruby \\
      \t\t-c -o $(object) $(test)
      \t$(LDSHARED) -o $(output) $(object) $(archive) $(LIBPATH) $(DLDFLAGS) $(LOCAL_LIBS) $(LIBS)
    MAKE
  end

  let(:build_dir) do
    extension = "datadog_profiling_native_extension.#{RUBY_VERSION}_#{RUBY_PLATFORM}"
    File.expand_path("../../../tmp/#{RUBY_PLATFORM}/#{extension}/#{RUBY_VERSION}", __dir__)
  end

  def build(test, name)
    output_dir = File.join(build_dir, "c_tests")
    FileUtils.mkdir_p(output_dir)
    output = File.join(output_dir, "#{name}.#{RbConfig::CONFIG["DLEXT"]}")

    # A test that includes extension sources replaces their objects, which would otherwise define the same symbols.
    included = File.read(test).scan(%r{#include "[./]*ext/datadog_profiling_native_extension/(\w+)(?:/[\w/]+)?\.c"})
    exclude = included.flatten.uniq.map { |source| (source == "miteruby") ? "miteruby_unity.o" : "#{source}.o" }

    log, status = Open3.capture2e(
      "make", "-s", "-f", "Makefile", "-f", "-", "profiling_c_test",
      "test=#{test}", "object=#{output_dir}/#{name}.o", "archive=#{output_dir}/#{name}.a", "output=#{output}",
      "exclude=#{exclude.join(" ")}",
      stdin_data: recipe, chdir: build_dir,
    )
    raise "Failed to build #{name}:\n#{log}" unless status.success?

    output
  end

  Dir[File.join(__dir__, "*_test.c")].sort.each do |test|
    name = File.basename(test, ".c")

    it name do
      extension = build(test, name)
      output, status = Open3.capture2e(RbConfig.ruby, "--disable=gems,rubyopt", "-e", "require ARGV[0]", extension)
      # A failed assert aborts Ruby, which then prints a long crash report after the assertion message.
      output = output[/\A.*?(?=^-- )/m] || output
      expect(status).to be_success, "#{name} failed (#{status}):\n#{output}"
    end
  end
end

# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# `skip_if_libdatadog_not_supported` raises, instead of skipping, when the
# libdatadog_api native extension was never compiled. The Rakefile compiles it
# only before the `spec:<library>` tasks named in DSM_ENABLED_LIBRARIES, so a
# contrib library that calls the helper without being listed fails on a clean
# checkout unless another suite happened to compile the extension first.
RSpec.describe "DSM_ENABLED_LIBRARIES in the Rakefile" do
  let(:contrib_root) { "spec/datadog/tracing/contrib" }

  def listed_libraries(rakefile)
    list = File.read(rakefile)[/^DSM_ENABLED_LIBRARIES\s*=\s*\[(.*?)\]/m, 1].to_s
    code = list.lines.reject { |line| line.lstrip.start_with?("#") }
    code.join.scan(/:(\w+)/).flatten.sort
  end

  # A call on a commented line, or after a trailing `#`, is not a call.
  def libraries_calling_helper(root)
    files = Dir.glob(File.join(root, "*", "**", "*.rb"))
    call = /\A[^#\n]*\bskip_if_libdatadog_not_supported\b/
    callers = files.select { |path| File.readlines(path).any? { |line| line.match?(call) } }
    callers.map { |path| path.sub(File.join(root, ""), "").split("/").first }.uniq.sort
  end

  describe "the detection" do
    around do |example|
      Dir.mktmpdir("dsm-enabled-libraries-spec-") do |directory|
        @directory = directory
        example.run
      end
    end

    def write(relative_path, content)
      path = File.join(@directory, relative_path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end

    it "finds a library whose spec calls the helper" do
      write("aws/data_streams_spec.rb", "before { skip_if_libdatadog_not_supported }\n")

      expect(libraries_calling_helper(@directory)).to eq(["aws"])
    end

    it "finds a call nested deeper than the library directory" do
      write("kafka/consumer/data_streams_spec.rb", "  skip_if_libdatadog_not_supported\n")

      expect(libraries_calling_helper(@directory)).to eq(["kafka"])
    end

    it "reports each library once, however many files call the helper" do
      write("kafka/a_spec.rb", "skip_if_libdatadog_not_supported\n")
      write("kafka/b_spec.rb", "skip_if_libdatadog_not_supported\n")

      expect(libraries_calling_helper(@directory)).to eq(["kafka"])
    end

    it "ignores a commented-out call" do
      write("redis/a_spec.rb", "  # skip_if_libdatadog_not_supported\n")

      expect(libraries_calling_helper(@directory)).to eq([])
    end

    it "ignores a mention in a trailing comment" do
      write("redis/a_spec.rb", "it_works # skip_if_libdatadog_not_supported\n")

      expect(libraries_calling_helper(@directory)).to eq([])
    end

    it "ignores a longer helper name that contains the text" do
      write("redis/a_spec.rb", "skip_if_libdatadog_not_supported_on_jruby\n")

      expect(libraries_calling_helper(@directory)).to eq([])
    end

    it "ignores specs that do not call the helper" do
      write("redis/a_spec.rb", "RSpec.describe(Redis) { it { expect(1).to eq(1) } }\n")

      expect(libraries_calling_helper(@directory)).to eq([])
    end

    it "ignores files directly under the root, which belong to no library" do
      write("shared_spec.rb", "skip_if_libdatadog_not_supported\n")

      expect(libraries_calling_helper(@directory)).to eq([])
    end

    it "reads every symbol of the list and skips comment lines inside it" do
      write("Rakefile", <<~RUBY)
        OTHER = [:unrelated].freeze

        DSM_ENABLED_LIBRARIES = [
          :aws,
          # :kafka,
          :shoryuken,
        ].freeze
      RUBY

      expect(listed_libraries(File.join(@directory, "Rakefile"))).to eq(["aws", "shoryuken"])
    end

    it "reads a list written on one line" do
      write("Rakefile", "DSM_ENABLED_LIBRARIES = [:aws, :kafka].freeze\n")

      expect(listed_libraries(File.join(@directory, "Rakefile"))).to eq(["aws", "kafka"])
    end

    it "reads an empty list when the constant is missing" do
      write("Rakefile", "OTHER = [:aws].freeze\n")

      expect(listed_libraries(File.join(@directory, "Rakefile"))).to eq([])
    end
  end

  describe "the repository" do
    it "finds both the Rakefile list and the contrib specs that need the native extension" do
      expect(listed_libraries("Rakefile")).not_to be_empty
      expect(libraries_calling_helper(contrib_root)).not_to be_empty
    end

    it "lists every contrib library whose specs call skip_if_libdatadog_not_supported" do
      missing = libraries_calling_helper(contrib_root) - listed_libraries("Rakefile")
      names = missing.map { |name| ":#{name}" }.join(", ")

      expect(missing).to be_empty, "Add #{names} to DSM_ENABLED_LIBRARIES in the Rakefile: specs under " \
        "#{contrib_root}/<library>/ call skip_if_libdatadog_not_supported, which raises when the native " \
        "extension is not compiled, and only the listed libraries compile it before their spec task runs."
    end
  end
end

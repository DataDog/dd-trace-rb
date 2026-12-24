require "spec_helper"
require "tmpdir"
require "rake"
require_relative "../../tasks/lockfile_edit"

RSpec.describe LockfileEdit do
  subject(:edit) { described_class.new(name, version, requirement: requirement).call(paths) }

  let(:name) { "example" }
  let(:version) { "2.0.0" }
  let(:requirement) { nil }
  let(:paths) { [File.join(dir, "example.lock")] }
  let(:dir) { @dir }
  let(:archive) { "new gem archive" }
  let(:fetcher) { Gem::RemoteFetcher.fetcher }
  let(:content) do
    <<~LOCK
      PATH
        remote: ..
        specs:
          datadog (2.51.0.dev)
            example (~> 1.0)

      GEM
        remote: https://gems.example.test/
        specs:
          example (1.0.0)
            support (~> 1.0)
          example (1.0.0-arm64-darwin)
            support (~> 1.0)
          example-extra (1.0.0)
            example (< 2)
          support (1.0.0)

      PLATFORMS
        arm64-darwin
        ruby

      DEPENDENCIES
        datadog!
        example (~> 1.0)
        example-extra

      CHECKSUMS
        datadog (2.51.0.dev)
        example (1.0.0) sha256=#{"a" * 64}
        example (1.0.0-arm64-darwin) sha256=#{"b" * 64}
        example-extra (1.0.0) sha256=#{"c" * 64}
        support (1.0.0) sha256=#{"d" * 64}

      BUNDLED WITH
         2.6.9
    LOCK
  end

  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  before do
    paths.each { |path| File.write(path, content) }
    allow(fetcher).to receive(:fetch_path).and_return(archive)
    allow($stdout).to receive(:puts)
  end

  it "edits only the named gem's versions and computes each platform checksum" do
    checksum = Digest::SHA256.hexdigest(archive)
    expected = content
      .sub("    example (1.0.0)", "    example (2.0.0)")
      .sub("    example (1.0.0-arm64-darwin)", "    example (2.0.0-arm64-darwin)")
      .sub("  example (1.0.0) sha256=#{"a" * 64}", "  example (2.0.0) sha256=#{checksum}")
      .sub("  example (1.0.0-arm64-darwin) sha256=#{"b" * 64}", "  example (2.0.0-arm64-darwin) sha256=#{checksum}")

    expect { edit }.to change { File.read(paths.first) }.from(content).to(expected)
    expect(fetcher).to have_received(:fetch_path).with(URI("https://gems.example.test/gems/example-2.0.0.gem"))
    expect(fetcher).to have_received(:fetch_path).with(URI("https://gems.example.test/gems/example-2.0.0-arm64-darwin.gem"))
  end

  context "with a requirement" do
    let(:requirement) { "~> 2.0, >= 2.0.0" }

    it "updates local and top-level requirements but preserves published gem constraints" do
      edit

      edited = File.read(paths.first)
      expect(edited).to include("      example (~> 2.0, >= 2.0.0)\n", "  example (~> 2.0, >= 2.0.0)\n")
      expect(edited).to include("      example (< 2)\n")
      expect(edited).to include("      support (~> 1.0)\n")
    end
  end

  context "with a path gem" do
    let(:name) { "datadog" }
    let(:version) { "2.52.0.dev" }

    it "updates its spec and checksum identity without fetching a published gem" do
      expect { edit }.to change { File.read(paths.first) }
        .to(content.gsub("datadog (2.51.0.dev)", "datadog (2.52.0.dev)"))
      expect(fetcher).not_to have_received(:fetch_path)
    end

    context "with a source-pinned top-level requirement" do
      let(:requirement) { "= 2.52.0.dev" }
      let(:content) { super().sub("  datadog!", "  datadog (= 2.51.0.dev)!") }

      it "replaces the requirement and preserves the source pin" do
        edit

        expect(File.read(paths.first)).to include("  datadog (= 2.52.0.dev)!\n")
      end
    end
  end

  context "without checksums" do
    let(:content) { super().sub(/CHECKSUMS\n.*?(?=BUNDLED WITH)/m, "") }

    it "does not introduce checksum entries or fetch archives" do
      edit

      expect(File.read(paths.first)).to include("    example (2.0.0)\n", "    example (2.0.0-arm64-darwin)\n")
      expect(File.read(paths.first)).not_to include("CHECKSUMS")
      expect(fetcher).not_to have_received(:fetch_path)
    end
  end

  context "when the gem is absent" do
    let(:name) { "missing" }

    it "leaves the file untouched" do
      expect(File).not_to receive(:write)
      edit
      expect(fetcher).not_to have_received(:fetch_path)
    end
  end

  context "with multiple lockfiles" do
    let(:paths) { [File.join(dir, "first.lock"), File.join(dir, "second.lock")] }

    it "fetches each archive only once" do
      edit

      expect(fetcher).to have_received(:fetch_path).exactly(2).times
      expect(File.read(paths.first)).to eq(File.read(paths.last))
    end

    it "does not write any lockfiles if an archive cannot be fetched" do
      allow(fetcher).to receive(:fetch_path).with(URI("https://gems.example.test/gems/example-2.0.0-arm64-darwin.gem"))
        .and_raise(Gem::RemoteFetcher::FetchError.new("not found", "https://gems.example.test/"))

      expect { edit }.to raise_error(Gem::RemoteFetcher::FetchError)
      expect(paths.map { |path| File.read(path) }).to eq([content, content])
    end
  end

  describe "dependency:edit" do
    around do |example|
      previous = Rake.application
      Rake.application = Rake::Application.new
      load File.expand_path("../../tasks/dependency_edit.rake", __dir__)
      example.run
    ensure
      Rake.application = previous
    end

    it "accepts comma-separated requirements and delegates the edit" do
      editor = instance_double(described_class, call: nil)
      expect(described_class).to receive(:new).with("example", "2.0.0", requirement: "~> 2.0, >= 2.0.0")
        .and_return(editor)

      Rake.application.invoke_task("dependency:edit[example,2.0.0,~> 2.0,>= 2.0.0]")
    end

    it "can be invoked for a local version bump without a requirement" do
      editor = instance_double(described_class, call: nil)
      expect(described_class).to receive(:new).with("datadog", "2.52.0.dev", requirement: nil).and_return(editor)

      Rake.application.invoke_task("dependency:edit[datadog,2.52.0.dev]")
    end

    it "requires a gem and version" do
      expect { Rake.application.invoke_task("dependency:edit[example]") }.to raise_error(SystemExit)
    end
  end
end

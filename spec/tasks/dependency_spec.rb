require "spec_helper"
require "rake"
require "tmpdir"
require "fileutils"

RSpec.describe "dependency pin tasks" do
  around do |example|
    previous = Rake.application
    Rake.application = Rake::Application.new
    load File.expand_path("../../tasks/dependency.rake", __dir__)
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) { example.run }
    end
  ensure
    Rake.application = previous
  end

  before do
    File.write("datadog.gemspec", <<~GEMSPEC)
      Gem::Specification.new do |spec|
        spec.name = "datadog"
        spec.version = "1.0.0"
        spec.add_dependency "libddwaf", "~> 2.0.1.1.0"
        spec.add_dependency "datadog-ruby_core_source", "~> 3.5", ">= 3.5.8"
      end
    GEMSPEC
    FileUtils.mkdir_p("gemfiles")
    File.write("gemfiles/test.gemfile.lock", <<~LOCK)
      PATH
        remote: ..
        specs:
          datadog (1.0.0)
            datadog-ruby_core_source (~> 3.5, >= 3.5.8)
            libddwaf (~> 2.0.1.1.0)

      GEM
        remote: https://rubygems.org/
        specs:
          datadog-ruby_core_source (3.5.8)
          libddwaf (2.0.1.1.0)

      PLATFORMS
        ruby

      DEPENDENCIES
        datadog!
    LOCK
    allow($stdout).to receive(:puts)
  end

  it "uses each edited requirement when pinning multiple gems in one invocation" do
    Rake.application.invoke_task("dependency:libddwaf:pin[2.0.2.0.0]")
    Rake.application.invoke_task("dependency:datadog-ruby_core_source:pin[3.6.0]")

    specs = Bundler::LockfileParser.new(File.read("gemfiles/test.gemfile.lock")).specs
    dependencies = specs.find { |spec| spec.name == "datadog" }.dependencies
    expect(dependencies.find { |dep| dep.name == "libddwaf" }.requirement)
      .to eq(Gem::Requirement.new("~> 2.0.2.0.0"))
    expect(dependencies.find { |dep| dep.name == "datadog-ruby_core_source" }.requirement)
      .to eq(Gem::Requirement.new("~> 3.6", ">= 3.6.0"))
    expect(specs.find { |spec| spec.name == "libddwaf" }.version.to_s).to eq("2.0.2.0.0")
    expect(specs.find { |spec| spec.name == "datadog-ruby_core_source" }.version.to_s).to eq("3.6.0")
  end
end

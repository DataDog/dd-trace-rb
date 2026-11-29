# frozen_string_literal: true

require "json"
require "open3"

RSpec.describe Datadog::Core::Configuration::StableConfig do
  before do
    Datadog::Core::Configuration::StableConfig.instance_variable_set(:@configuration, nil)
  end

  it "resolves a startup manifest through the native library config extension" do
    skip_if_libdatadog_not_supported
    unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
      skip "requires a libdatadog build with the config-core feature"
    end

    Dir.mktmpdir do |directory|
      manifest = File.join(directory, "supported-configurations.json")
      File.write(manifest, JSON.generate({
        version: "2",
        supportedConfigurations: {"DD_MODE" => [{type: "string", default: "info", allowed: "info|debug"}]},
      }))
      request = {
        version: 1,
        operation: "initialize",
        manifest: {kind: "path", value: manifest},
        inputs: {layers: [{origin: "env_var", entries: [{name: "DD_MODE", value: "debug"}]}]},
      }
      resolver = Datadog::Core::Configuration::CoreConfigResolver.new
      response = JSON.parse(resolver.request(JSON.generate(request)))

      expect(response.fetch("status")).to eq("complete")
      expect(response.fetch("settings").first.fetch("resolved")).to eq({
        "value" => {"kind" => "string", "value" => "debug"},
        "origin" => "env_var",
        "input_name" => "DD_MODE",
      })
    end
  end

  it "reuses one native schema and restores earlier startup sources" do
    skip_if_libdatadog_not_supported
    unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
      skip "requires a libdatadog build with the config-core feature"
    end

    config = Datadog::Core::Configuration
    require "datadog/core/configuration/startup_config"
    startup_config = config::StartupConfig
    previous_resolver = startup_config.instance_variable_get(:@resolver)
    startup_config.instance_variable_set(:@resolver, nil)

    allow(described_class).to receive(:configuration).and_return({
      local: {config: {"DD_ENV" => "local"}},
      fleet: {config: {"DD_ENV" => "fleet"}},
    })
    allow(Datadog::DATADOG_ENV).to receive(:[]).and_call_original
    process_value = "process".encode(Encoding::US_ASCII).freeze
    allow(Datadog::DATADOG_ENV).to receive(:[]).with("DD_ENV").and_return(process_value)
    allow(Datadog::DATADOG_ENV).to receive(:[]).with("DD_VERSION").and_return("version")

    resolver = config::CoreConfigResolver.new
    allow(config::CoreConfigResolver).to receive(:new).and_return(resolver)
    operations = []
    source_orders = []
    allow(resolver).to receive(:request).and_wrap_original do |request, value|
      operations << JSON.parse(value).fetch("operation")
      result = request.call(value)
      snapshot = JSON.parse(result)
      expect(snapshot.fetch("status")).to eq("complete")
      source_orders << snapshot.fetch("sources").map { |source| source.fetch("origin") }
      result
    end

    settings = config::Settings.new
    expect(settings.env).to eq("fleet")
    expect(settings.version).to eq("version")
    expect(config::CoreConfigResolver).to have_received(:new).once
    expect(operations).to eq(["initialize", "resolve"])
    expect(source_orders).to contain_exactly(
      ["local_stable_config", "env_var", "fleet_stable_config"],
      ["env_var"],
    )
    settings.unset_option(:env, precedence: config::Option::Precedence::FLEET_STABLE)
    expect(settings.env).to equal(process_value)
    settings.unset_option(:env, precedence: config::Option::Precedence::ENVIRONMENT)
    expect(settings.env).to eq("local")
  ensure
    startup_config&.instance_variable_set(:@resolver, previous_resolver)
  end

  it "resolves real environment strings in the C locale without changing their encoding" do
    skip_if_libdatadog_not_supported
    unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
      skip "requires a libdatadog build with the config-core feature"
    end

    script = <<~RUBY
      requested = false
      trace = TracePoint.new(:c_call) do |event|
        if event.method_id == :request && event.defined_class.name == "Datadog::Core::Configuration::CoreConfigResolver"
          requested = true
        end
      end
      trace.enable do
        require "datadog"
        settings = Datadog.configuration
        source = ENV.fetch("DD_ENV")
        abort "configuration value differs" unless settings.env == source && settings.version == "native-release"
        abort "environment string metadata differs" unless settings.env.encoding == source.encoding &&
          settings.env.frozen? == source.frozen?
      end
      abort "the native resolver did not run" unless requested
    RUBY

    _, stderr, status = Open3.capture3(
      {"LC_ALL" => "C", "DD_ENV" => "native-env", "DD_VERSION" => "native-release"},
      RbConfig.ruby, "-Ilib", "-e", script,
    )
    expect(status).to be_success, stderr
  end

  describe "#extract_configuration" do
    context "when libdatadog API is not available" do
      it "returns an empty hash" do
        stub_const("Datadog::Core::LIBDATADOG_API_FAILURE", "test")
        expect(Datadog.config_init_logger).to receive(:debug).with("Cannot enable stable config: test")
        expect(described_class.extract_configuration).to eq({})
      end
    end
  end

  describe "#configuration" do
    let(:tmpdir) { Dir.mktmpdir }
    before do
      skip_if_libdatadog_not_supported

      Datadog::Core::Configuration::StableConfig.instance_variable_set(:@configuration, nil)

      if defined?(local_config_content)
        File.write(
          File.join(tmpdir, "local_config.yaml"),
          local_config_content,
        )
      end
      if defined?(fleet_config_content)
        File.write(
          File.join(tmpdir, "fleet_config.yaml"),
          fleet_config_content,
        )
      end

      test_configurator = Datadog::Core::Configuration::StableConfig::Configurator.new
      if defined?(local_config_content)
        Datadog::Core::Configuration::StableConfig::Testing.with_local_path(
          test_configurator,
          File.join(tmpdir, "local_config.yaml"),
        )
      end
      if defined?(fleet_config_content)
        Datadog::Core::Configuration::StableConfig::Testing.with_fleet_path(
          test_configurator,
          File.join(tmpdir, "fleet_config.yaml"),
        )
      end

      allow_any_instance_of(Datadog::Core::Configuration::StableConfig::Configurator).to receive(:get).and_return(
        test_configurator.get,
      )
    end

    after do
      FileUtils.remove_entry_secure(tmpdir)

      Datadog::Core::Configuration::StableConfig.instance_variable_set(:@configuration, nil)
    end

    context "when libdatadog API is available" do
      context "with config_id" do
        let(:local_config_content) do
          <<~YAML
            config_id: 12345
            apm_configuration_default:
              DD_LOGS_INJECTION: false
          YAML
        end

        let(:fleet_config_content) do
          <<~YAML
            config_id: 56789
            apm_configuration_default:
              DD_APPSEC_ENABLED: true
          YAML
        end

        it "returns the configuration" do
          expect(described_class.configuration).to include(
            {
              local: {id: "12345", config: {"DD_LOGS_INJECTION" => "false"}},
              fleet: {id: "56789", config: {"DD_APPSEC_ENABLED" => "true"}},
              logs: be_a(String),
            },
          )
        end

        it "sets Datadog.configuration accordingly" do
          expect(Datadog.configuration.tracing.log_injection).to be false
          expect(Datadog.configuration.tracing.send(:resolve_option, :log_injection).precedence_set).to eq(Datadog::Core::Configuration::Option::Precedence::LOCAL_STABLE)
          expect(Datadog.configuration.appsec.enabled).to be true
          expect(Datadog.configuration.appsec.send(:resolve_option, :enabled).precedence_set).to eq(Datadog::Core::Configuration::Option::Precedence::FLEET_STABLE)
        end
      end

      context "without config_id" do
        let(:local_config_content) do
          <<~YAML
            apm_configuration_default:
              DD_LOGS_INJECTION: false
          YAML
        end

        let(:fleet_config_content) do
          <<~YAML
            apm_configuration_default:
              DD_APPSEC_ENABLED: true
          YAML
        end

        it "returns the configuration" do
          expect(described_class.configuration).to include(
            {
              local: {config: {"DD_LOGS_INJECTION" => "false"}},
              fleet: {config: {"DD_APPSEC_ENABLED" => "true"}},
              logs: be_a(String),
            },
          )
        end

        it "sets Datadog.configuration accordingly" do
          expect(Datadog.configuration.tracing.log_injection).to be false
          expect(Datadog.configuration.tracing.send(:resolve_option, :log_injection).precedence_set).to eq(Datadog::Core::Configuration::Option::Precedence::LOCAL_STABLE)
          expect(Datadog.configuration.appsec.enabled).to be true
          expect(Datadog.configuration.appsec.send(:resolve_option, :enabled).precedence_set).to eq(Datadog::Core::Configuration::Option::Precedence::FLEET_STABLE)
        end
      end

      context "with local and fleet config setting the same option" do
        let(:local_config_content) do
          <<~YAML
            apm_configuration_default:
              DD_TRACE_RATE_LIMIT: 10
          YAML
        end

        let(:fleet_config_content) do
          <<~YAML
            apm_configuration_default:
              DD_TRACE_RATE_LIMIT: 20
          YAML
        end

        it "sets Datadog.configuration accordingly" do
          expect(Datadog.configuration.tracing.sampling.rate_limit).to eq(20)
          expect(Datadog.configuration.tracing.sampling.send(:resolve_option, :rate_limit).precedence_set).to eq(Datadog::Core::Configuration::Option::Precedence::FLEET_STABLE)
          # Currently, libdatadog only returns the fleet config value if both are set. This will change in the future, and it will returns both values.
          # Datadog.configuration.tracing.sampling.unset_option(:rate_limit, precedence: Datadog::Core::Configuration::Option::Precedence::FLEET_STABLE)
          # # Should fallback to local config
          # expect(Datadog.configuration.tracing.sampling.rate_limit).to eq(10)
          # expect(Datadog.configuration.tracing.sampling.send(:resolve_option, :rate_limit).precedence_set).to eq(Datadog::Core::Configuration::Option::Precedence::LOCAL_STABLE)
        end
      end
    end
  end

  describe "#log_result" do
    before do
      described_class.const_get(:LOG_ONLY_ONCE).send(:reset_ran_once_state_for_tests)
    end

    it "calls logger.debug" do
      logger = double("test logger")
      expect(logger).to receive(:debug).with(/Reading stable configuration from files/)

      described_class.log_result(logger)
    end
  end
end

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

  it "reuses one native schema when startup sources need to be resolved again" do
    skip_if_libdatadog_not_supported
    unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
      skip "requires a libdatadog build with the config-core feature"
    end

    config = Datadog::Core::Configuration
    require "datadog/core/configuration/startup_config"
    startup_config = config::StartupConfig
    previous_resolver = startup_config.instance_variable_get(:@resolver)
    startup_config.instance_variable_set(:@resolver, nil)
    allow(startup_config).to receive(:startup_sources).and_return(nil)

    allow(described_class).to receive(:configuration).and_return({
      local: {id: "local-site", config: {"DD_SITE" => "local"}},
      fleet: {id: "fleet-site", config: {"DD_SITE" => "fleet"}},
    })
    allow(Datadog::DATADOG_ENV).to receive(:[]).and_call_original
    process_value = "process".encode(Encoding::US_ASCII).freeze
    allow(Datadog::DATADOG_ENV).to receive(:[]).with("DD_SITE").and_return(process_value)
    allow(Datadog::DATADOG_ENV).to receive(:[]).with("DD_VERSION").and_return("version")

    resolver = config::CoreConfigResolver.new
    allow(config::CoreConfigResolver).to receive(:new).and_return(resolver)
    operations = []
    input_names = []
    source_policies = []
    allow(resolver).to receive(:request).and_wrap_original do |request, value|
      payload = JSON.parse(value)
      operations << payload.fetch("operation")
      names = payload.fetch("inputs").fetch("layers").flat_map do |layer|
        layer.fetch("entries").map { |entry| entry.fetch("name") }
      end
      input_names << names
      result = request.call(value)
      snapshot = JSON.parse(result)
      expect(snapshot.fetch("status")).to eq("complete")
      source_policies << snapshot.fetch("sources").map { |source| [source.fetch("origin"), source["config_id"]] }
      result
    end

    settings = config::Settings.new
    expect(settings.site).to eq("fleet")
    expect(settings.version).to eq("version")
    settings.site = "code-site"
    settings.tracing.client_ip.header_name = "x-client-ip"
    expect(settings.site).to eq("code-site")
    expect(settings.tracing.client_ip.header_name).to eq("x-client-ip")
    expect(config::CoreConfigResolver).to have_received(:new).once
    expect(operations).to eq(["initialize", "resolve", "resolve", "resolve"])
    expect(input_names).to contain_exactly(["DD_SITE", "DD_SITE", "DD_SITE"], ["DD_VERSION"], ["site"], ["clientIpHeader"])
    expect(source_policies).to contain_exactly(
      [["local_stable_config", "local-site"], ["env_var", nil], ["fleet_stable_config", "fleet-site"]],
      [["env_var", nil]],
      [["code", nil]],
      [["code", nil]],
    )
    settings.unset_option(:site, precedence: config::Option::Precedence::PROGRAMMATIC)
    expect(settings.site).to eq("fleet")
    settings.unset_option(:site, precedence: config::Option::Precedence::FLEET_STABLE)
    expect(settings.site).to equal(process_value)
    settings.unset_option(:site, precedence: config::Option::Precedence::ENVIRONMENT)
    expect(settings.site).to eq("local")
  ensure
    startup_config&.instance_variable_set(:@resolver, previous_resolver)
  end

  it "resolves sampler numbers in source order after Ruby parses them" do
    skip_if_libdatadog_not_supported
    unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
      skip "requires a libdatadog build with the config-core feature"
    end

    config = Datadog::Core::Configuration
    allow(described_class).to receive(:configuration).and_return({
      local: {id: "sampler-local", config: {"DD_TRACE_SAMPLE_RATE" => "0.25tail"}},
      fleet: {id: "sampler-fleet", config: {"OTEL_TRACES_SAMPLER" => "traceidratio"}},
    })
    events = []
    logger = Datadog.logger
    allow(logger).to receive(:warn).and_call_original
    warning = "The value 'traceidratio' is not yet supported. 'parentbased_traceidratio' will be used instead."
    allow(logger).to receive(:warn).with(warning).and_wrap_original do |log, message|
      events << :sampler_warning
      log.call(message)
    end

    allow_any_instance_of(config::CoreConfigResolver).to receive(:request).and_wrap_original do |request, payload|
      response = request.call(payload)
      value = JSON.parse(payload).dig("inputs", "layers", 0, "entries", 0)
      if value && ["DD_TRACE_SAMPLE_RATE", "sampleRate"].include?(value["name"])
        snapshot = JSON.parse(response)
        expect(snapshot.fetch("status")).to eq("complete")
        source = snapshot.fetch("sources").fetch(0)
        expect(source.fetch("value")).to eq(value.fetch("value"))
        events << [source.fetch("origin"), source.dig("value", "value"), source["config_id"]]
      end
      response
    end

    ClimateControl.modify("DD_TRACE_SAMPLE_RATE" => "0.5tail", "OTEL_TRACES_SAMPLER_ARG" => "0.75tail") do
      sampling = config::Settings.new.tracing.sampling
      expect(sampling.default_rate).to eq(0.75)
      sampling.default_rate = 0.125
      expect(sampling.default_rate).to eq(0.125)
      sampling.default_rate = 1
      expect(sampling.default_rate).to equal(1)
      ratio = Rational(1, 3)
      sampling.default_rate = ratio
      expect(sampling.default_rate).to equal(ratio)
      sampling.default_rate = Float::INFINITY
      expect(sampling.default_rate).to eq(Float::INFINITY)
      sampling.unset_option(:default_rate, precedence: config::Option::Precedence::PROGRAMMATIC)
      expect(sampling.default_rate).to eq(0.75)
    end

    allow(described_class).to receive(:configuration).and_return({})
    ClimateControl.modify("DD_TRACE_SAMPLE_RATE" => "1e1000") do
      expect(config::Settings.new.tracing.sampling.default_rate).to eq(Float::INFINITY)
    end

    expect(events).to eq([
      ["local_stable_config", 0.25, "sampler-local"],
      ["env_var", 0.5, nil],
      :sampler_warning,
      ["fleet_stable_config", 0.75, "sampler-fleet"],
      ["code", 0.125, nil],
      ["code", 1, nil],
      ["code", "Infinity", nil],
      ["env_var", "Infinity", nil],
    ])
  end

  it "resolves decimal options after Ruby parses their sources" do
    skip_if_libdatadog_not_supported
    unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
      skip "requires a libdatadog build with the config-core feature"
    end

    config = Datadog::Core::Configuration
    poll_key = "DD_REMOTE_CONFIG_POLL_INTERVAL_SECONDS"
    code_name = "remoteConfig.pollInterval"
    heartbeat_key = "DD_TELEMETRY_HEARTBEAT_INTERVAL"
    allow(described_class).to receive(:configuration).and_return({
      local: {id: "poll-local", config: {poll_key => "1_024.125"}},
      fleet: {id: "poll-fleet", config: {poll_key => "-0.0"}},
    })
    events = []
    allow_any_instance_of(config::CoreConfigResolver).to receive(:request).and_wrap_original do |request, payload|
      response = request.call(payload)
      layer = JSON.parse(payload).dig("inputs", "layers", 0)
      input = layer&.dig("entries", 0)
      if input && [poll_key, code_name, heartbeat_key].include?(input["name"])
        snapshot = JSON.parse(response)
        expect(snapshot.fetch("status")).to eq("complete")
        source = snapshot.fetch("sources").fetch(0)
        expect(source.fetch("value")).to eq(input.fetch("value"))
        events << [input.fetch("name"), source.fetch("origin"), source.dig("value", "value"), source["config_id"]]
      end
      response
    end

    ClimateControl.modify(poll_key => "0x1.fp4", heartbeat_key => "2.5e1") do
      settings = config::Settings.new
      remote = settings.remote
      expect(1.0 / remote.poll_interval_seconds).to eq(-Float::INFINITY)
      remote.poll_interval_seconds = -Float::INFINITY
      expect(remote.poll_interval_seconds).to eq(-Float::INFINITY)
      remote.poll_interval_seconds = Float::NAN
      expect(remote.poll_interval_seconds).to be_nan
      remote.unset_option(:poll_interval_seconds, precedence: config::Option::Precedence::PROGRAMMATIC)
      expect(1.0 / remote.poll_interval_seconds).to eq(-Float::INFINITY)
      remote.unset_option(:poll_interval_seconds, precedence: config::Option::Precedence::FLEET_STABLE)
      expect(remote.poll_interval_seconds).to eq(31.0)
      remote.unset_option(:poll_interval_seconds, precedence: config::Option::Precedence::ENVIRONMENT)
      expect(remote.poll_interval_seconds).to eq(1024.125)
      expect(settings.telemetry.heartbeat_interval_seconds).to eq(25.0)
    end

    allow(described_class).to receive(:configuration).and_return({})
    ClimateControl.modify(poll_key => "1.0tail") do
      expect { config::Settings.new.remote.poll_interval_seconds }.to raise_error(
        ArgumentError, "Expected environment variable #{poll_key} to be a float, but '1.0tail' was provided.",
      )
    end

    expect(events).to eq([
      [poll_key, "local_stable_config", 1024.125, "poll-local"],
      [poll_key, "env_var", 31.0, nil],
      [poll_key, "fleet_stable_config", -0.0, "poll-fleet"],
      [code_name, "code", "-Infinity", nil],
      [heartbeat_key, "env_var", 25.0, nil],
    ])
  end

  it "keeps the Ruby sampler result and policy ID after a native rejection" do
    skip_if_libdatadog_not_supported
    unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
      skip "requires a libdatadog build with the config-core feature"
    end

    config = Datadog::Core::Configuration
    allow(described_class).to receive(:configuration).and_return({
      fleet: {id: "sampler-fleet", config: {"OTEL_TRACES_SAMPLER" => "traceidratio"}},
    })
    attempts = []
    allow_any_instance_of(config::CoreConfigResolver).to receive(:request).and_wrap_original do |request, payload|
      input = JSON.parse(payload).dig("inputs", "layers", 0, "entries", 0)
      if input && input["name"] == "DD_TRACE_SAMPLE_RATE"
        attempts << input
        JSON.generate({"status" => "error"})
      else
        request.call(payload)
      end
    end
    logger = Datadog.logger
    allow(logger).to receive(:warn).and_call_original
    warning = "The value 'traceidratio' is not yet supported. 'parentbased_traceidratio' will be used instead."

    ClimateControl.modify("DD_TRACE_SAMPLE_RATE" => nil, "OTEL_TRACES_SAMPLER" => nil, "OTEL_TRACES_SAMPLER_ARG" => "0.625tail") do
      sampling = config::Settings.new.tracing.sampling
      expect(sampling.default_rate).to eq(0.625)
      option = sampling.send(:resolve_option, :default_rate)
      sources = []
      option.each_value_by_precedence { |precedence, value, id| sources << [precedence, value, id] }
      expect(sources).to include([config::Option::Precedence::FLEET_STABLE, 0.625, "sampler-fleet"])
    end

    expect(attempts).to eq([
      {"name" => "DD_TRACE_SAMPLE_RATE", "value" => {"kind" => "number", "value" => 0.625}, "config_id" => "sampler-fleet"},
    ])
    expect(logger).to have_received(:warn).with(warning).once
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

  it "recomputes environment tags after resetting settings" do
    script = <<~RUBY
      require "datadog"
      settings = Datadog.configuration
      abort "initial tags differ" unless settings.tags == {"team" => "apm", "env" => "first"}

      ENV.delete("DD_ENV")
      settings.reset!
      abort "previous environment persisted" unless settings.env.nil?
      abort "previous tags persisted" unless settings.tags == {"team" => "apm"}
    RUBY

    _, stderr, status = Open3.capture3(
      {"DD_TAGS" => "team:apm", "DD_ENV" => "first", "DD_VERSION" => nil},
      RbConfig.ruby, "-Ilib", "-e", script,
    )
    expect(status).to be_success, stderr
  end

  describe "native startup settings" do
    with_env "DD_ENV" => nil, "DD_SERVICE" => nil, "DD_VERSION" => nil, "OTEL_SERVICE_NAME" => nil,
      "DD_TAGS" => nil, "OTEL_RESOURCE_ATTRIBUTES" => nil

    let(:configuration) { Datadog::Core::Configuration }
    let(:settings) { configuration::Settings.new }
    let(:sources) { [] }
    let(:diagnostics) { [] }

    before do
      skip_if_libdatadog_not_supported
      unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
        skip "requires a libdatadog build with the config-core feature"
      end

      allow(described_class).to receive(:configuration).and_return({})
      allow_any_instance_of(configuration::CoreConfigResolver).to receive(:request).and_wrap_original do |request, payload|
        reply = request.call(payload)
        result = JSON.parse(reply)
        sources.concat(result.fetch("sources"))
        diagnostics.concat(result.fetch("diagnostics"))
        reply
      end
    end

    context "when service is configured in each startup source" do
      with_env "OTEL_SERVICE_NAME" => "process"

      it "applies each service before reading the next source" do
        allow(described_class).to receive(:configuration).and_return({
          local: {id: "local-service", config: {"OTEL_SERVICE_NAME" => "local"}},
          fleet: {id: "fleet-service", config: {"DD_SERVICE" => "fleet", "OTEL_SERVICE_NAME" => "ignored"}},
        })

        process = Datadog::Core::Environment::Process
        published = []
        allow(process).to receive(:set_service).and_wrap_original do |set_service, value, **options|
          published << value
          set_service.call(value, **options)
        end
        allow(Datadog::DATADOG_ENV).to receive(:[]).and_wrap_original do |get, name|
          if name == "DD_SERVICE"
            expect(published.last).to eq("local")
            expect(process.tags).to include("svc.user:true")
          end
          get.call(name)
        end

        expect(settings.service).to eq("fleet")
        expect(sources.map { |source| [source.fetch("origin"), source.dig("value", "value"), source["config_id"]] }).to eq([
          ["local_stable_config", "local", "local-service"],
          ["env_var", "process", nil],
          ["fleet_stable_config", "fleet", "fleet-service"],
        ])
        settings.unset_option(:service, precedence: configuration::Option::Precedence::FLEET_STABLE)
        expect(settings.service).to eq("process")
        expect(published.last).to eq("process")
        settings.unset_option(:service, precedence: configuration::Option::Precedence::ENVIRONMENT)
        expect(settings.service).to eq("local")
        expect(published.last).to eq("local")
      end
    end

    it "uses the manifest's typed code inputs and preserves caller-owned strings" do
      service = Class.new(String) do
        def to_json(*)
          raise "must not serialize the original string object"
        end
      end.new("service").freeze

      settings.env = "environment"
      settings.service = service
      settings.version = "release"

      expect(sources.map { |source| [source.fetch("name"), source.fetch("input_name"), source.fetch("input")] }).to eq([
        ["DD_ENV", "env", {"kind" => "string", "value" => "environment"}],
        ["DD_SERVICE", "service", {"kind" => "string", "value" => "service"}],
        ["DD_VERSION", "version", {"kind" => "string", "value" => "release"}],
      ])
      expect(settings.service).to equal(service)
      expect(settings.env).to eq("environment")
      expect(settings.version).to eq("release")
    end

    context "with Ruby collections in the environment" do
      with_env "OTEL_RESOURCE_ATTRIBUTES" => "service.name=api,service.version=2,deployment.environment.name=prod,bare",
        "DD_TRACE_PROPAGATION_STYLE_EXTRACT" => " tracecontext ,\vdatadog, , ",
        "DD_TRACE_PEER_SERVICE_MAPPING" => " database : physical-db ,cache:redis"

      it "resolves lists and maps before applying Ruby settings" do
        expect(settings.service).to eq("api")
        expect(settings.tags).to include("service" => "api", "version" => "2", "env" => "prod", "bare" => "")
        expect(settings.tracing.propagation_style_extract).to eq(["tracecontext", "datadog"])
        expect(settings.tracing.contrib.peer_service_mapping).to eq("database " => " physical-db", "cache" => "redis")
        expect(sources.map { |source| source.fetch("name") }).to include(
          "DD_TAGS", "DD_TRACE_PROPAGATION_STYLE_EXTRACT", "DD_TRACE_PEER_SERVICE_MAPPING",
        )
      end
    end

    context "with a peer mapping that contains a bare key" do
      with_env "DD_TRACE_PEER_SERVICE_MAPPING" => "bare,cache:redis"

      it "preserves the nil value when the native resolver cannot represent the map" do
        expect(settings.tracing.contrib.peer_service_mapping).to eq("bare" => nil, "cache" => "redis")
        expect(diagnostics.map { |diagnostic| diagnostic.fetch("name") }).to include("DD_TRACE_PEER_SERVICE_MAPPING")
      end
    end

    it "uses the reference code names and preserves caller-owned collection entries" do
      item = Class.new(String) do
        def to_json(*)
          raise "must not serialize the original collection entry"
        end
      end.new("configured").freeze
      baggage = [item]

      settings.tracing.baggage_tag_keys = baggage
      settings.tags = {"tier" => item}

      expect(settings.tracing.baggage_tag_keys).to equal(baggage)
      expect(settings.tags.fetch("tier")).to equal(item)
      code_sources = sources.select { |source| source.fetch("origin") == "code" }
      expect(code_sources.map { |source| source["input_name"] }).to eq([
        "baggageTagKeys", "tags",
      ])
    end

    context "when a standard boolean is configured in each startup source" do
      with_env "DD_RUNTIME_METRICS_ENABLED" => " \tTrUe "

      it "resolves raw values and retains false when restoring a source" do
        allow(described_class).to receive(:configuration).and_return({
          local: {config: {"DD_RUNTIME_METRICS_ENABLED" => "unexpected"}},
          fleet: {config: {"DD_RUNTIME_METRICS_ENABLED" => ""}},
        })
        runtime_metrics = settings.runtime_metrics
        precedence = configuration::Option::Precedence

        expect(runtime_metrics.enabled).to be(false)
        expect(sources.map { |source| [source.fetch("origin"), source.fetch("input"), source.dig("value", "value")] }).to eq([
          ["local_stable_config", "unexpected", false],
          ["env_var", " \tTrUe ", true],
          ["fleet_stable_config", "", false],
        ])
        runtime_metrics.unset_option(:enabled, precedence: precedence::FLEET_STABLE)
        expect(runtime_metrics.enabled).to be(true)
        runtime_metrics.unset_option(:enabled, precedence: precedence::ENVIRONMENT)
        expect(runtime_metrics.enabled).to be(false)
      end
    end

    it "uses the reference programmatic names for typed booleans" do
      settings.runtime_metrics.enabled = false
      settings.tracing.log_injection = true

      expect(sources.map { |source| [source.fetch("name"), source.fetch("input_name"), source.fetch("input")] }).to eq([
        ["DD_RUNTIME_METRICS_ENABLED", "runtimeMetrics.enabled", {"kind" => "boolean", "value" => false}],
        ["DD_LOGS_INJECTION", "logInjection", {"kind" => "boolean", "value" => true}],
      ])
      expect(settings.runtime_metrics.enabled).to be(false)
      expect(settings.tracing.log_injection).to be(true)
    end

    context "when an integer is configured in each startup source" do
      with_env "DD_TRACE_RATE_LIMIT" => " \t+0D1_234\n"

      it "uses the Ruby integer grammar before applying source precedence" do
        allow(described_class).to receive(:configuration).and_return({
          local: {config: {"DD_TRACE_RATE_LIMIT" => "3_2"}},
          fleet: {config: {"DD_TRACE_RATE_LIMIT" => "0d4321"}},
        })
        sampling = settings.tracing.sampling
        precedence = configuration::Option::Precedence

        expect(sampling.rate_limit).to eq(4321)
        expect(sources.map { |source| [source.fetch("origin"), source.fetch("input"), source.dig("value", "value")] }).to eq([
          ["local_stable_config", "3_2", 32],
          ["env_var", " \t+0D1_234\n", 1234],
          ["fleet_stable_config", "0d4321", 4321],
        ])
        sampling.unset_option(:rate_limit, precedence: precedence::FLEET_STABLE)
        expect(sampling.rate_limit).to eq(1234)
        sampling.unset_option(:rate_limit, precedence: precedence::ENVIRONMENT)
        expect(sampling.rate_limit).to eq(32)
      end
    end

    it "uses the reference name and preserves exact code integers" do
      sampling = settings.tracing.sampling
      sampling.rate_limit = -(2**63)
      expect(sampling.rate_limit).to eq(-(2**63))
      expect(sources.map { |source| [source.fetch("input_name"), source.fetch("input")] }).to eq([
        ["rateLimit", {"kind" => "number", "value" => -(2**63)}],
      ])

      sampling.rate_limit = 2**63
      expect(sampling.rate_limit).to eq(2**63)
      sampling.rate_limit = nil
      expect(sampling.rate_limit).to be_nil
      expect(sources.size).to eq(1)
    end

    context "when a Stable Config integer needs Ruby's parser" do
      with_env "DD_TRACE_RATE_LIMIT" => nil

      it "preserves arbitrary precision and the runtime's handling of NUL" do
        embedded_nul = "1_2\0tail"
        allow(described_class).to receive(:configuration).and_return({
          local: {config: {"DD_TRACE_RATE_LIMIT" => embedded_nul}},
          fleet: {config: {"DD_TRACE_RATE_LIMIT" => "9_223_372_036_854_775_808"}},
        })
        sampling = settings.tracing.sampling

        expect(sampling.rate_limit).to eq(2**63)
        sampling.unset_option(:rate_limit, precedence: configuration::Option::Precedence::FLEET_STABLE)
        expect(sampling.rate_limit).to eq(Integer(embedded_nul, 10))
        expect(sources.map { |source| source.fetch("value") }).to eq([nil, nil])
        expect(diagnostics.map { |diagnostic| diagnostic.dig("problem", "kind") }).to eq(["invalid_value", "invalid_value"])
      end
    end

    context "when the process integer is invalid" do
      with_env "DD_TRACE_RATE_LIMIT" => "nope"

      it "reports the environment name and keeps the applied local value" do
        allow(described_class).to receive(:configuration).and_return({local: {config: {"DD_TRACE_RATE_LIMIT" => "0d12"}}})
        sampling = settings.tracing.sampling

        expect { sampling.rate_limit }.to raise_error(ArgumentError,
          "Expected environment variable DD_TRACE_RATE_LIMIT to be a int, but 'nope' was provided.")
        expect(sampling.rate_limit).to eq(12)
        expect(sources.map { |source| source.fetch("origin") }).to eq(["local_stable_config", "env_var"])
      end
    end

    context "when the fleet integer is invalid" do
      with_env "DD_TRACE_RATE_LIMIT" => "0d12"

      it "reports the Fleet Stable Config variable and keeps the applied process value" do
        allow(described_class).to receive(:configuration).and_return({fleet: {config: {"DD_TRACE_RATE_LIMIT" => "1__2"}}})
        sampling = settings.tracing.sampling

        expect { sampling.rate_limit }.to raise_error(ArgumentError,
          "Expected fleet configuration file variable DD_TRACE_RATE_LIMIT to be a int, but '1__2' was provided.")
        expect(sampling.rate_limit).to eq(12)
        expect(sources.map { |source| source.fetch("origin") }).to eq(["env_var", "fleet_stable_config"])
      end
    end

    context "when a standard integer has a Ruby setter" do
      with_env "DD_APPSEC_MAX_STACK_TRACES" => "-0d5"

      it "applies the setter to the parsed value" do
        expect(settings.appsec.stack_trace.max_stack_traces).to eq(0)
        expect(sources.map { |source| [source.fetch("name"), source.dig("value", "value")] }).to eq([
          ["DD_APPSEC_MAX_STACK_TRACES", -5],
        ])
      end
    end

    it "keeps the applied local boolean when reading the process value raises" do
      allow(described_class).to receive(:configuration).and_return({
        local: {config: {"DD_RUNTIME_METRICS_ENABLED" => "true"}},
      })
      allow(Datadog::DATADOG_ENV).to receive(:[]).and_call_original
      invalid = (+"\xFF").force_encoding(::Encoding::UTF_8)
      allow(Datadog::DATADOG_ENV).to receive(:[]).with("DD_RUNTIME_METRICS_ENABLED").and_return(invalid)

      runtime_metrics = settings.runtime_metrics
      expect { runtime_metrics.enabled }.to raise_error(ArgumentError) do |error|
        expect(error.message.b).to include("Expected environment variable DD_RUNTIME_METRICS_ENABLED")
      end
      expect(runtime_metrics.enabled).to be(true)
      expect(sources.map { |source| source.fetch("origin") }).to eq(["local_stable_config"])
    end

    context "when a boolean has a custom parser" do
      with_env "DD_TRACE_DEBUG" => nil, "OTEL_LOG_LEVEL" => "debug"

      it "lets the Ruby parser interpret the OTel alias" do
        expect(settings.diagnostics.debug).to be(true)
        expect(sources).to be_empty
      end
    end

    it "preserves nil and byte strings in code assignments" do
      settings.service = nil
      expect(settings.service).to be_nil

      bytes = "\xFF".b.freeze
      settings.service = bytes
      expect(settings.service).to equal(bytes)
      expect(sources).to be_empty
    end

    context "when the canonical service is empty" do
      with_env "DD_SERVICE" => "", "OTEL_SERVICE_NAME" => "alias"

      it "uses the explicit empty service" do
        expect(settings.service).to eq("")
        expect(settings.service_without_fallback).to eq("")
        expect(sources.map { |source| source.dig("value", "value") }).to eq([""])
      end
    end

    context "when the service environment value contains non-UTF-8 bytes" do
      with_env "DD_SERVICE" => "\xFF".b

      it "preserves the original bytes" do
        expect(settings.service.bytes).to eq([255])
        expect(sources).to be_empty
      end
    end

    context "when the native resolver reports an error" do
      with_env "DD_SERVICE" => "environment-service", "DD_RUNTIME_METRICS_ENABLED" => " TrUe "

      it "preserves the environment and code values" do
        allow_any_instance_of(configuration::CoreConfigResolver).to receive(:request).and_return(
          '{"status":"error","message":"invalid manifest"}',
        )

        expect(settings.service).to eq("environment-service")
        service = "code-service"
        settings.service = service
        expect(settings.service).to equal(service)
        expect(settings.runtime_metrics.enabled).to be(true)
        settings.runtime_metrics.enabled = false
        expect(settings.runtime_metrics.enabled).to be(false)
      end
    end

    it "keeps the service when the manifest path cannot be JSON encoded" do
      script = <<~'RUBY'
        manifest_requested = false
        File.singleton_class.prepend(Module.new do
          define_method(:expand_path) do |path, *arguments|
            if path == "../../../../supported-configurations.json"
              manifest_requested = true
              "/datadog-\xFF/supported-configurations.json".b
            else
              super(path, *arguments)
            end
          end
        end)

        require "datadog"
        abort "service value differs" unless Datadog.configuration.service == "environment-service"
        abort "manifest path was not requested" unless manifest_requested
      RUBY

      _, stderr, status = Open3.capture3(
        {"DD_SERVICE" => "environment-service"}, RbConfig.ruby, "-Ilib", "-e", script,
      )
      expect(status).to be_success, stderr
    end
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

        it "reports the policy IDs supplied by native startup resolution" do
          unless defined?(Datadog::Core::Configuration::CoreConfigResolver)
            skip "requires a libdatadog build with the config-core feature"
          end

          sources = []
          allow_any_instance_of(Datadog::Core::Configuration::CoreConfigResolver).to receive(:request).and_wrap_original do |request, payload|
            result = JSON.parse(request.call(payload))
            result.fetch("sources").each do |source|
              next unless source["config_id"] && ["DD_LOGS_INJECTION", "DD_APPSEC_ENABLED"].include?(source["name"])

              sources << source.values_at("name", "origin", "config_id")
              # Use a distinct ID to verify telemetry takes it from the native response.
              source["config_id"] = "resolved-#{source["config_id"]}"
            end
            JSON.generate(result)
          end

          components = Datadog.send(:components)
          components.settings.appsec.enabled = false
          components.settings.appsec.unset_option(:enabled, precedence: Datadog::Core::Configuration::Option::Precedence::PROGRAMMATIC)
          expect(components.settings.appsec.enabled).to be true

          event = Datadog::Core::Telemetry::Event::AppStarted.new(components: components)
          expect(sources).to contain_exactly(
            ["DD_LOGS_INJECTION", "local_stable_config", "12345"],
            ["DD_APPSEC_ENABLED", "fleet_stable_config", "56789"],
          )
          expect(event.payload[:configuration]).to include(
            {name: "DD_LOGS_INJECTION", origin: "local_stable_config", seq_id: 2, value: false, config_id: "resolved-12345"},
            {name: "DD_APPSEC_ENABLED", origin: "fleet_stable_config", seq_id: 4, value: true, config_id: "resolved-56789"},
          )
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

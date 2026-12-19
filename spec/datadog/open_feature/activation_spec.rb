# frozen_string_literal: true

require "spec_helper"
require "datadog/open_feature/activation"
require "datadog/open_feature/provider"

RSpec.describe Datadog::OpenFeature::Activation do
  let(:debug_messages) { [] }

  before do
    allow(logger).to receive(:debug) do |message, &block|
      debug_messages << (block ? block.call : message) if logger.debug?
    end
  end

  subject(:activation) do
    described_class.new(settings, agent_settings, remote, logger: logger, telemetry: telemetry)
  end

  let(:settings) { Datadog::Core::Configuration::Settings.new }
  let(:agent_settings) { instance_double(Datadog::Core::Configuration::AgentSettings) }
  let(:remote) { instance_double(Datadog::Core::Remote::Component, register: nil, start: nil) }
  let(:logger) { instance_double(Datadog::Core::Logger, warn: nil, debug: nil, debug?: true) }
  let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component) }
  let(:provider) { instance_double(Datadog::OpenFeature::Provider, after_fork: nil, flag_selection: nil) }
  let(:second_provider) { instance_double(Datadog::OpenFeature::Provider, after_fork: nil, flag_selection: nil) }
  let(:component) do
    instance_double(
      Datadog::OpenFeature::Component,
      configuration_received?: false,
      reconfigure!: nil,
      shutdown!: nil,
    )
  end
  let(:endpoint) do
    Datadog::OpenFeature::Configuration::AgentlessEndpoint.new(
      URI("https://example.test/config"),
      managed: true,
    )
  end
  let(:configuration_source) do
    instance_double(Datadog::OpenFeature::Agentless::ConfigurationSource, start: true, stop: true, api_key: "secret")
  end

  before do
    settings.api_key = "secret" if settings.respond_to?(:feature_flags)
    allow(Datadog::OpenFeature::Component).to receive(:build).and_return(component)
    allow(Datadog::OpenFeature::Configuration::AgentlessEndpoint).to receive(:build).and_return(endpoint)
    allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build).and_return(configuration_source)
  end

  describe "#activate" do
    it "does not build or start agentless delivery before provider adoption" do
      activation

      expect(Datadog::OpenFeature::Component).not_to have_received(:build)
      expect(configuration_source).not_to have_received(:start)
      expect(remote).not_to have_received(:register)
    end

    it "starts agentless delivery asynchronously once" do
      expect(activation.activate(provider)).to be(component)
      expect(activation.activate(provider)).to be(component)

      expect(Datadog::OpenFeature::Component).to have_received(:build).once
      expect(configuration_source).to have_received(:start).once
      expect(remote).not_to have_received(:register)
    end

    it "serializes concurrent activation" do
      start = Queue.new
      ready = Queue.new
      threads = 2.times.map do
        Thread.new do
          ready << true
          start.pop
          activation.activate(provider)
        end
      end

      2.times { ready.pop }
      2.times { start << true }

      expect(threads.map(&:value)).to eq([component, component])
      expect(configuration_source).to have_received(:start).once
    ensure
      threads&.each { |thread| thread.join(1) }
    end

    it "forwards component configuration events to every adopted provider" do
      callback = nil
      allow(Datadog::OpenFeature::Component).to receive(:build) do |_settings, _agent_settings, **options|
        callback = options.fetch(:on_configuration_change)
        component
      end
      expect(provider).to receive(:configuration_changed).with(:ready)
      expect(second_provider).to receive(:configuration_changed).with(:ready)
      activation.activate(provider)
      activation.activate(second_provider)

      callback.call(:ready)
    end

    it "adopts a provider only once" do
      activation.activate(provider)
      activation.activate(provider)

      expect(activation.providers).to eq([provider])
    end

    it "cleans up a failed agentless startup and allows another activation" do
      allow(configuration_source).to receive(:start).and_raise("startup failed")

      expect { activation.activate(provider) }.to raise_error("startup failed")

      expect(activation).not_to be_activated
      expect(activation.component).to be_nil
      expect(configuration_source).to have_received(:stop).once
      expect(component).to have_received(:shutdown!).once
      expect(activation.providers).to eq([provider])

      allow(configuration_source).to receive(:start).and_return(true)
      expect(activation.activate(provider)).to be(component)
    end

    it "tracks value-equal providers by identity" do
      allow(provider).to receive(:hash).and_return(0)
      allow(second_provider).to receive(:hash).and_return(0)
      allow(provider).to receive(:eql?).with(second_provider).and_return(true)
      activation.activate(provider)
      activation.activate(second_provider)

      expect(activation.providers).to eq([provider, second_provider])
    end

    it "applies agentless configuration to the component" do
      apply = nil
      allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build) do |_settings, **options|
        apply = options.fetch(:apply)
        configuration_source
      end
      activation.activate(provider)

      apply.call("ufc-payload", "v1")

      expect(component).to have_received(:reconfigure!).with("ufc-payload", notify: false)
    end

    it "saves an accepted payload and its ETag before notifying providers" do
      apply = nil
      allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build) do |_settings, **options|
        apply = options.fetch(:apply)
        configuration_source
      end
      allow(component).to receive(:reconfigure!).and_return(:changed)
      handovers = []
      allow(provider).to receive(:configuration_changed).with(:changed) do
        handovers << activation.send(:agentless_handover)
      end
      activation.activate(provider)

      apply.call("ufc-payload", "v2")

      expect(handovers).to eq(
        [
          {
            uri: "https://example.test/config",
            api_key: "secret",
            configuration: "ufc-payload",
            etag: "v2",
            providers: [provider],
          },
        ],
      )
    end

    it "stops notifying providers once a handler shuts the activation down" do
      apply = nil
      allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build) do |_settings, **options|
        apply = options.fetch(:apply)
        configuration_source
      end
      allow(component).to receive(:reconfigure!).and_return(:ready)
      allow(component).to receive(:configuration_received?).and_return(true)
      second_provider_events = []
      allow(provider).to receive(:configuration_changed)
      allow(provider).to receive(:configuration_changed).with(:ready) { activation.shutdown! }
      allow(second_provider).to receive(:configuration_changed) { |event| second_provider_events << event }
      activation.activate(provider)
      activation.activate(second_provider)

      apply.call("ufc-payload", "v1")

      expect(second_provider_events).to eq([:lost])
    end

    context "when a handler hands the configuration over" do
      let(:replacement) { instance_double(described_class, resume_from: nil, handover_lost?: handover_lost) }
      let(:handover_lost) { false }
      let(:apply) do
        apply = nil
        allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build) do |_settings, **options|
          apply = options.fetch(:apply)
          configuration_source
        end
        activation.activate(provider)
        activation.activate(second_provider)
        apply
      end

      before do
        # A double is not an Activation, so Ruby rejects the protected call on it.
        replacement.singleton_class.send(:public, :handover_lost?)
        allow(component).to receive(:reconfigure!).and_return(:changed)
        allow(component).to receive(:configuration_received?).and_return(true)
        allow(provider).to receive(:configuration_changed).with(:changed) { activation.shutdown!(replacement) }
        allow(second_provider).to receive(:configuration_changed)
      end

      it "keeps notifying providers" do
        apply.call("ufc-payload", "v2")

        expect(replacement).to have_received(:resume_from).with(hash_including(configuration: "ufc-payload"))
        expect(second_provider).to have_received(:configuration_changed).once.with(:changed)
      end

      context "and the replacement rejects it" do
        let(:handover_lost) { true }

        it "stops notifying providers" do
          apply.call("ufc-payload", "v2")

          expect(second_provider).not_to have_received(:configuration_changed)
        end
      end
    end

    it "starts agentless delivery with debug logging enabled" do
      expect(activation.activate(provider)).to be(component)
      expect(configuration_source).to have_received(:start).once
      expect(debug_messages).to include(
        "Feature Flags: starting agentless configuration source at https://example.test " \
          "(sdk_env is unset, requested_env is unset, poll interval 30s, request timeout 5s)",
      )
    end

    it "distinguishes an environment named unset from a missing environment" do
      settings.env = "unset"

      activation.activate(provider)

      expect(debug_messages).to include(
        "Feature Flags: starting agentless configuration source at https://example.test " \
          '(sdk_env="unset", requested_env="unset", poll interval 30s, request timeout 5s)',
      )
    end

    context "with a custom endpoint and debug logging enabled" do
      let(:endpoint) do
        Datadog::OpenFeature::Configuration::AgentlessEndpoint.new(
          URI("https://example.test/config"),
          managed: false,
        )
      end

      it "starts agentless delivery" do
        settings.env = "production"

        expect(activation.activate(provider)).to be(component)
        expect(configuration_source).to have_received(:start).once
        expect(debug_messages).to include(
          "Feature Flags: starting agentless configuration source at https://example.test " \
            '(sdk_env="production", requested_env is not sent (custom endpoint), poll interval 30s, request timeout 5s)',
        )
      end
    end

    context "with Remote Configuration selected" do
      before { settings.feature_flags.configuration_source = "remote_config" }

      it "cleans up a failed Remote Configuration registration and reuses receivers on retry" do
        registrations = []
        allow(remote).to receive(:register) do |**options|
          registrations << options.fetch(:receivers)
          raise "startup failed" if registrations.length == 1
        end
        expect(remote).not_to receive(:shutdown!)

        expect { activation.start! }.to raise_error("startup failed")

        expect(activation).not_to be_activated
        expect(activation.component).to be_nil
        expect(component).to have_received(:shutdown!).once

        expect(activation.activate(provider)).to be(component)
        expect(registrations.length).to eq(2)
        expect(registrations.last.first).to be(registrations.first.first)
      end

      it "registers Remote Configuration without starting it" do
        expect(activation.start!).to be(component)

        expect(remote).to have_received(:register).with(
          capabilities: Datadog::OpenFeature::Remote.capabilities,
          products: ["FFE_FLAGS"],
          receivers: [instance_of(Datadog::Core::Remote::Dispatcher::Receiver)],
        ).once
        expect(remote).not_to have_received(:start)
        expect(configuration_source).not_to have_received(:start)
      end

      it "logs the SDK environment when Remote Configuration is registered" do
        settings.env = "production"

        activation.start!

        expect(debug_messages).to include(
          'Feature Flags: registered Remote Configuration source (sdk_env="production"); ' \
            "polling starts on the first request through Datadog's Rack middleware " \
            "or when a reconfiguration replaces a started worker",
        )
      end

      it "logs when the SDK environment is unset" do
        activation.start!

        expect(debug_messages).to include(
          "Feature Flags: registered Remote Configuration source (sdk_env is unset); " \
            "polling starts on the first request through Datadog's Rack middleware " \
            "or when a reconfiguration replaces a started worker",
        )
      end

      it "reuses Remote Configuration delivery when the provider is adopted" do
        activation.start!

        expect(activation.activate(provider)).to be(component)
        expect(Datadog::OpenFeature::Component).to have_received(:build).once
        expect(remote).to have_received(:register).once
        expect(remote).not_to have_received(:start)
      end

      it "preserves Remote Configuration delivery when the provider is replaced" do
        replacement_provider = instance_double(Datadog::OpenFeature::Provider, flag_selection: nil)
        activation.start!
        activation.activate(provider)

        activation.deactivate(provider)

        expect(component).not_to have_received(:shutdown!)
        expect(activation.activate(replacement_provider)).to be(component)
        expect(Datadog::OpenFeature::Component).to have_received(:build).once
        expect(remote).to have_received(:register).once
        expect(remote).not_to have_received(:start)
      end

      context "when Remote Configuration is unavailable" do
        let(:remote) { nil }

        it "fails immediately and remembers why" do
          expect(activation.start!).to be_nil
          expect(activation.failure).to eq("Feature Flags Remote Configuration is unavailable")
          expect(activation.component).to be_nil
          expect(component).to have_received(:shutdown!).once
          expect(logger).to have_received(:warn).with(
            "Feature Flags Remote Configuration is unavailable. To enable Remote Configuration, " \
              "see https://docs.datadoghq.com/remote_configuration/.",
          ).once
        end
      end
    end

    context "when Feature Flags are disabled" do
      before { settings.feature_flags.enabled = false }

      it "does not build or start a delivery source" do
        expect(activation.activate(provider)).to be_nil
        expect(activation.failure).to eq("Feature Flags are disabled")
        expect(Datadog::OpenFeature::Component).not_to have_received(:build)
        expect(debug_messages).to eq(["Feature Flags: disabled because feature_flags.enabled is false"])
      end
    end

    context "when the configuration source resolves to offline" do
      ["offline", "unsupported"].each do |source|
        it "explains why delivery is disabled for #{source} even though Feature Flags are enabled" do
          settings.feature_flags.configuration_source = source

          expect(activation.activate(provider)).to be_nil

          expect(settings.feature_flags.enabled).to be(true)
          expect(Datadog::OpenFeature::Component).not_to have_received(:build)
          expect(debug_messages).to eq(["Feature Flags: disabled because the resolved configuration source is offline"])
        end
      end

      it "explains why the legacy setting disables delivery" do
        settings.open_feature.enabled = false

        expect(activation.activate(provider)).to be_nil

        expect(settings.feature_flags.enabled).to be(true)
        expect(Datadog::OpenFeature::Component).not_to have_received(:build)
        expect(debug_messages).to eq(["Feature Flags: disabled because the resolved configuration source is offline"])
      end
    end

    context "when OpenFeature settings are unavailable" do
      let(:settings) { instance_double(Datadog::Core::Configuration::Settings, respond_to?: false) }

      it "does not start delivery eagerly" do
        expect(activation.start!).to be_nil
        expect(Datadog::OpenFeature::Component).not_to have_received(:build)
      end

      it "does not activate delivery for a provider" do
        expect(activation.activate(provider)).to be_nil
        expect(Datadog::OpenFeature::Component).not_to have_received(:build)
      end
    end

    context "when only legacy OpenFeature settings are available" do
      let(:settings) { instance_double(Datadog::Core::Configuration::Settings) }

      before do
        allow(settings).to receive(:respond_to?).with(:open_feature).and_return(true)
        allow(settings).to receive(:respond_to?).with(:feature_flags).and_return(false)
      end

      it "does not start delivery" do
        expect(activation.start!).to be_nil
        expect(Datadog::OpenFeature::Component).not_to have_received(:build)
      end
    end

    context "when the agentless source cannot be built" do
      before do
        allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build).and_return(nil)
      end

      it "fails immediately and does not retry activation" do
        expect(activation.activate(provider)).to be_nil
        expect(activation.activate(provider)).to be_nil
        expect(activation.failure).to eq("Feature Flags agentless delivery could not start")
        expect(activation.component).to be_nil
        expect(Datadog::OpenFeature::Agentless::ConfigurationSource).to have_received(:build).once
        expect(component).to have_received(:shutdown!).once
      end
    end
  end

  describe "#startup!" do
    before do
      allow(Datadog::OpenFeature).to receive(:reattach).with(activation)
    end

    it "reattaches providers after registering Remote Configuration" do
      settings.feature_flags.configuration_source = "remote_config"
      expect(remote).to receive(:register).ordered
      expect(Datadog::OpenFeature).to receive(:reattach).with(activation).ordered

      activation.startup!
    end

    it "reattaches providers when agentless delivery is deferred" do
      activation.startup!

      expect(Datadog::OpenFeature).to have_received(:reattach).with(activation).once
      expect(configuration_source).not_to have_received(:start)
    end

    context "when Remote Configuration registration raises" do
      let(:error) { RuntimeError.new("startup failed") }

      before do
        settings.feature_flags.configuration_source = "remote_config"
        allow(remote).to receive(:register).and_raise(error)
      end

      it "reports the failure without interrupting library startup" do
        expect(logger).to receive(:error)
          .with("Feature Flags delivery failed to start: RuntimeError: startup failed")
        expect(telemetry).to receive(:report)
          .with(error, description: "Feature Flags delivery failed to start")
        expect(Datadog::OpenFeature).not_to receive(:reattach)

        expect { activation.startup! }.not_to raise_error
        expect(activation).not_to be_activated
      end
    end

    context "with a handover from the replaced activation" do
      let(:handover) do
        {uri: "https://example.test/config", api_key: "secret", configuration: "ufc", etag: "v1", providers: [provider]}
      end

      before do
        allow(provider).to receive(:configuration_changed)
        allow(configuration_source).to receive(:etag=)
        allow(configuration_source).to receive(:before_first_poll=)
        allow(Datadog::OpenFeature).to receive(:reattach).with(activation) { activation.activate(provider) }
      end

      it "resumes agentless delivery from the handed-over configuration" do
        activation.resume_from(handover)
        activation.startup!

        expect(component).to have_received(:reconfigure!).with("ufc", notify: false)
        expect(configuration_source).to have_received(:etag=).with("v1")
      end

      it "reports configuration ready to handed-over providers from the poller before its first poll" do
        before_first_poll = nil
        allow(configuration_source).to receive(:before_first_poll=) { |callback| before_first_poll = callback }
        activation.resume_from(handover)
        activation.startup!

        expect(provider).not_to have_received(:configuration_changed)
        before_first_poll.call
        expect(provider).to have_received(:configuration_changed).with(:ready).once
      end

      it "stops reporting configuration ready once a handler shuts the activation down" do
        before_first_poll = nil
        allow(configuration_source).to receive(:before_first_poll=) { |callback| before_first_poll = callback }
        allow(component).to receive(:configuration_received?).and_return(true)
        allow(second_provider).to receive(:configuration_changed)
        allow(provider).to receive(:configuration_changed).with(:ready) { activation.shutdown! }
        activation.resume_from(handover.merge(providers: [provider, second_provider]))
        activation.startup!

        before_first_poll.call

        expect(second_provider).not_to have_received(:configuration_changed).with(:ready)
      end

      it "reports configuration lost when the engine rejects the handed-over configuration" do
        allow(component).to receive(:reconfigure!).with("ufc", notify: false)
          .and_raise(Datadog::OpenFeature::EvaluationEngine::ReconfigurationError, "rejected")
        activation.resume_from(handover)
        activation.startup!

        expect(configuration_source).not_to have_received(:etag=)
        expect(configuration_source).not_to have_received(:before_first_poll=)
        expect(provider).to have_received(:configuration_changed).once.with(:lost)
      end

      it "reports configuration lost when the API key changed" do
        activation.resume_from(handover.merge(api_key: "previous"))
        activation.startup!

        expect(component).not_to have_received(:reconfigure!)
        expect(provider).to have_received(:configuration_changed).with(:lost).once
      end

      it "reports only configuration lost when the agentless poller does not start" do
        allow(configuration_source).to receive(:start).and_return(false)
        activation.resume_from(handover)
        activation.startup!

        expect(provider).not_to have_received(:configuration_changed).with(:ready)
        expect(provider).to have_received(:configuration_changed).once.with(:lost)
      end

      it "reports configuration lost before registering Remote Configuration" do
        settings.feature_flags.configuration_source = "remote_config"
        expect(provider).to receive(:configuration_changed).with(:lost).ordered
        expect(remote).to receive(:register).ordered
        activation.resume_from(handover)

        activation.startup!
      end
    end

    context "when provider reattachment raises" do
      let(:error) { RuntimeError.new("reattachment failed") }

      before do
        allow(Datadog::OpenFeature).to receive(:reattach).with(activation).and_raise(error)
      end

      it "reports the failure without interrupting library startup" do
        expect(logger).to receive(:error)
          .with("Feature Flags delivery failed to start: RuntimeError: reattachment failed")
        expect(telemetry).to receive(:report)
          .with(error, description: "Feature Flags delivery failed to start")

        expect { activation.startup! }.not_to raise_error
      end
    end
  end

  describe "#after_fork" do
    it "re-enters agentless delivery start" do
      activation.activate(provider)

      activation.after_fork

      expect(configuration_source).to have_received(:start).twice
    end

    it "leaves Remote Configuration polling to the core" do
      settings.feature_flags.configuration_source = "remote_config"
      activation.start!

      activation.after_fork

      expect(remote).not_to have_received(:start)
    end

    it "does not start delivery before activation" do
      activation.after_fork

      expect(configuration_source).not_to have_received(:start)
    end

    it "does not restart delivery after shutdown" do
      activation.activate(provider)
      activation.shutdown!

      activation.after_fork

      expect(configuration_source).to have_received(:start).once
    end

    context "when delivery restart raises" do
      let(:error) { RuntimeError.new("restart failed") }

      before do
        activation.activate(provider)
        allow(configuration_source).to receive(:start).and_raise(error)
      end

      it "reports the failure without interrupting post-fork handling" do
        expect(logger).to receive(:error)
          .with("Feature Flags delivery failed to restart after fork: RuntimeError: restart failed")
        expect(telemetry).to receive(:report)
          .with(error, description: "Feature Flags delivery failed to restart after fork")

        expect { activation.after_fork }.not_to raise_error
      end
    end
  end

  describe "#shutdown!" do
    it "stops agentless delivery and the component" do
      activation.activate(provider)

      activation.shutdown!

      expect(configuration_source).to have_received(:stop).once
      expect(component).to have_received(:shutdown!).once
    end

    it "releases the saved payload once the handover is taken" do
      apply = nil
      allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build) do |_settings, **options|
        apply = options.fetch(:apply)
        configuration_source
      end
      allow(component).to receive(:configuration_received?).and_return(true)
      replacement = instance_double(described_class, resume_from: nil)
      activation.activate(provider)
      apply.call("ufc-payload", "v1")

      activation.shutdown!(replacement)

      expect(replacement).to have_received(:resume_from).with(hash_including(configuration: "ufc-payload"))
      expect(activation.send(:agentless_handover)).to be_nil
    end

    it "prevents activation after shutdown" do
      activation.shutdown!

      expect(activation.activate(provider)).to be_nil
      expect(configuration_source).not_to have_received(:start)
    end

    it "reports configuration received during delivery shutdown as lost" do
      events = []
      activation.activate(provider)
      activation.activate(second_provider)
      allow(configuration_source).to receive(:stop) { events << :source_stopped }
      allow(component).to receive(:configuration_received?) do
        events << :configuration_checked
        true
      end
      allow(provider).to receive(:configuration_changed).with(:lost) { events << :provider_notified }
      allow(second_provider).to receive(:configuration_changed).with(:lost) { events << :second_provider_notified }
      allow(component).to receive(:shutdown!) { events << :component_shutdown }

      activation.shutdown!

      expect(events).to eq(
        [
          :source_stopped,
          :configuration_checked,
          :provider_notified,
          :second_provider_notified,
          :component_shutdown,
        ],
      )
    end
  end

  describe "#deactivate" do
    it "stops delivery and clears the final adopted provider and component" do
      activation.activate(provider)

      activation.deactivate(provider)

      expect(configuration_source).to have_received(:stop).once
      expect(component).to have_received(:shutdown!).once
      expect(activation.providers).to be_empty
      expect(activation.component).to be_nil
    end

    it "does not stop delivery when deactivating an unknown provider" do
      activation.activate(provider)

      activation.deactivate(second_provider)

      expect(configuration_source).not_to have_received(:stop)
      expect(component).not_to have_received(:shutdown!)
      expect(activation.providers).to eq([provider])
      expect(activation.component).to be(component)
    end

    it "keeps delivery and lifecycle events for providers in other domains" do
      callback = nil
      allow(Datadog::OpenFeature::Component).to receive(:build) do |_settings, _agent_settings, **options|
        callback = options.fetch(:on_configuration_change)
        component
      end
      activation.activate(provider)
      activation.activate(second_provider)

      activation.deactivate(second_provider)

      expect(configuration_source).not_to have_received(:stop)
      expect(component).not_to have_received(:shutdown!)
      expect(activation.providers).to eq([provider])
      expect(provider).to receive(:configuration_changed).with(:ready)
      expect(second_provider).not_to receive(:configuration_changed)
      callback.call(:ready)
    end

    it "stops delivery only after the final provider deactivates" do
      activation.activate(provider)
      activation.activate(second_provider)

      activation.deactivate(second_provider)
      activation.deactivate(provider)

      expect(configuration_source).to have_received(:stop).once
      expect(component).to have_received(:shutdown!).once
      expect(activation.providers).to be_empty
      expect(activation.component).to be_nil
    end

    it "allows a later provider to activate fresh delivery" do
      replacement_component = instance_double(Datadog::OpenFeature::Component, shutdown!: nil)
      replacement_source = instance_double(Datadog::OpenFeature::Agentless::ConfigurationSource, start: true, api_key: nil)
      allow(Datadog::OpenFeature::Component).to receive(:build).and_return(component, replacement_component)
      allow(Datadog::OpenFeature::Agentless::ConfigurationSource)
        .to receive(:build).and_return(configuration_source, replacement_source)
      activation.activate(provider)
      activation.deactivate(provider)

      expect(activation.activate(second_provider)).to be(replacement_component)
      expect(replacement_source).to have_received(:start).once
      expect(activation.providers).to eq([second_provider])
    end
  end

  describe "flag selection" do
    let(:logger) { instance_double(Datadog::Core::Logger, warn: nil, error: nil, debug: nil, debug?: true) }
    let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component, inc: nil) }
    let(:provider_selection) { selection(tags: ["team:a"]) }
    let(:second_selection) { selection(tags: ["team:b"]) }
    let(:provider) do
      instance_double(Datadog::OpenFeature::Provider, after_fork: nil, flag_selection: provider_selection)
    end
    let(:second_provider) do
      instance_double(Datadog::OpenFeature::Provider, after_fork: nil, flag_selection: second_selection)
    end
    let(:requested_endpoints) { [] }
    let(:differs_warning) do
      "flag_selection differs from the flag selection already in use in this process. Using the first selection."
    end

    def selection(option)
      Datadog::OpenFeature::Configuration::FlagSelection.canonicalize(option)
    end

    def requested_urls
      requested_endpoints.map { |requested| requested.uri.to_s }
    end

    before do
      Datadog::OpenFeature::FlagSelectionReporter.reset_once_guards
      allow(Datadog::OpenFeature::Agentless::ConfigurationSource).to receive(:build) do |_settings, **options|
        requested_endpoints << options.fetch(:endpoint)
        configuration_source
      end
    end

    after { Datadog::OpenFeature::FlagSelectionReporter.reset_once_guards }

    it "requests the selection of the provider that starts delivery" do
      activation.activate(provider)

      expect(requested_urls).to eq(["https://example.test/config?selected_flag_tags=team%3Aa"])
      expect(requested_endpoints.first).to be_flag_selection_sent
    end

    context "without a selection" do
      let(:provider_selection) { nil }

      it "requests the endpoint as built" do
        activation.activate(provider)

        expect(requested_endpoints).to eq([endpoint])
        expect(endpoint).not_to be_flag_selection_sent
        expect(logger).not_to have_received(:error)
        expect(telemetry).not_to have_received(:inc)
      end

      it "claims all flags, so a later provider with a selection gets the warning" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(requested_endpoints).to eq([endpoint])
        expect(logger).to have_received(:warn).with(differs_warning).once
      end
    end

    it "keeps the first selection and warns once per process when later selections differ" do
      third_provider = instance_double(
        Datadog::OpenFeature::Provider,
        after_fork: nil,
        flag_selection: selection(key_patterns: ["checkout.*"]),
      )
      activation.activate(provider)

      expect(activation.activate(second_provider)).to be(component)
      expect(activation.activate(third_provider)).to be(component)
      expect(requested_urls).to eq(["https://example.test/config?selected_flag_tags=team%3Aa"])
      expect(logger).to have_received(:warn).with(differs_warning).once
      expect(logger).not_to have_received(:error)
      expect(telemetry).not_to have_received(:inc)
    end

    context "when a later provider has no selection" do
      let(:second_selection) { nil }

      it "warns and keeps the first selection" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(requested_urls).to eq(["https://example.test/config?selected_flag_tags=team%3Aa"])
        expect(logger).to have_received(:warn).with(differs_warning).once
      end
    end

    context "when a later provider has the same canonical selection" do
      let(:second_selection) { selection("tags" => [" team:a", "team:a "]) }

      it "does not warn" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(logger).not_to have_received(:warn).with(differs_warning)
        expect(logger).not_to have_received(:error)
        expect(telemetry).not_to have_received(:inc)
      end
    end

    it "releases the claim when the last provider detaches" do
      replacement_component = instance_double(Datadog::OpenFeature::Component, shutdown!: nil)
      allow(Datadog::OpenFeature::Component).to receive(:build).and_return(component, replacement_component)
      third_provider = instance_double(Datadog::OpenFeature::Provider, after_fork: nil, flag_selection: second_selection)
      activation.activate(provider)
      activation.deactivate(provider)

      expect(activation.activate(second_provider)).to be(replacement_component)
      activation.activate(third_provider)
      expect(requested_urls).to eq(
        [
          "https://example.test/config?selected_flag_tags=team%3Aa",
          "https://example.test/config?selected_flag_tags=team%3Ab",
        ],
      )
      expect(logger).not_to have_received(:warn).with(differs_warning)
    end

    it "releases the claim when agentless delivery fails to start" do
      allow(configuration_source).to receive(:start).and_raise("startup failed")
      expect { activation.activate(provider) }.to raise_error("startup failed")
      allow(configuration_source).to receive(:start).and_return(true)

      activation.activate(second_provider)

      expect(requested_urls.last).to eq("https://example.test/config?selected_flag_tags=team%3Ab")
      expect(logger).not_to have_received(:warn).with(differs_warning)
    end

    context "when the selection is invalid" do
      let(:provider_selection) { selection(tags: ["a" * 201]) }
      let(:second_selection) { selection(tags: ["b" * 201]) }
      let(:not_sent_error) do
        "flag_selection was not sent (invalid_tag: each tag is at most 200 UTF-8 bytes). " \
          "Loading the full flag configuration."
      end

      it "requests the full configuration, logs once per provider init, and counts once" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(requested_endpoints).to eq([endpoint])
        expect(logger).to have_received(:error).with(not_sent_error).twice
        expect(telemetry).to have_received(:inc)
          .with("tracers", "flag_selection.dropped", 1, tags: {reason: "invalid_tag"}).once
        expect(logger).not_to have_received(:warn).with(differs_warning)
      end

      it "does not log for a later provider with a different selection" do
        allow(second_provider).to receive(:flag_selection).and_return(selection(tags: ["team:b"]))
        activation.activate(provider)
        activation.activate(second_provider)

        expect(logger).to have_received(:error).with(not_sent_error).once
        expect(logger).to have_received(:warn).with(differs_warning).once
      end

      it "counts the inherited drop again in a forked child without logging it" do
        activation.activate(provider)

        activation.after_fork

        expect(telemetry).to have_received(:inc)
          .with("tracers", "flag_selection.dropped", 1, tags: {reason: "invalid_tag"}).twice
        expect(logger).to have_received(:error).with(not_sent_error).once
      end
    end

    context "when a later provider's different selection is malformed" do
      let(:provider_selection) { nil }
      let(:second_selection) { selection(tags: [1]) }

      it "logs and counts its own drop without the differs warning" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(logger).to have_received(:error).with(
          "flag_selection was not sent (malformed_selection: flag_selection must be a Hash with optional " \
            "tags and key_patterns string arrays). Loading the full flag configuration.",
        ).once
        expect(telemetry).to have_received(:inc)
          .with("tracers", "flag_selection.dropped", 1, tags: {reason: "malformed_selection"}).once
        expect(logger).not_to have_received(:warn).with(differs_warning)
      end
    end

    context "when a later provider has no selection after a dropped one" do
      let(:provider_selection) { selection(tags: ["a" * 201]) }
      let(:second_selection) { nil }

      it "does not warn, since both load every flag" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(logger).to have_received(:error).once
        expect(logger).not_to have_received(:warn).with(differs_warning)
      end
    end

    context "when a later provider's selection is dropped after a sent one" do
      let(:second_selection) { selection(tags: ["b" * 201]) }

      it "logs its own drop and warns" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(logger).to have_received(:error).with(
          "flag_selection was not sent (invalid_tag: each tag is at most 200 UTF-8 bytes). " \
            "Loading the full flag configuration.",
        ).once
        expect(logger).to have_received(:warn).with(differs_warning).once
      end
    end

    context "when a later provider has no selection after one the request URL cannot carry" do
      let(:provider_selection) { selection(tags: Array.new(31) { |index| format("%02d", index) + "\u00E9" * 99 }) }
      let(:second_selection) { nil }

      it "does not warn" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(logger).not_to have_received(:warn).with(differs_warning)
      end
    end

    context "when agentless delivery does not start" do
      let(:provider_selection) { selection(tags: ["a" * 201]) }

      before { allow(configuration_source).to receive(:start).and_return(false) }

      it "reports nothing for the starting or a joining provider" do
        expect(activation.activate(provider)).to be_nil
        expect(activation.activate(second_provider)).to be_nil
        expect(logger).not_to have_received(:error)
        expect(logger).not_to have_received(:warn).with(differs_warning)
        expect(telemetry).not_to have_received(:inc)
      end
    end

    context "when the custom endpoint query ends in a stray percent sign" do
      let(:endpoint) do
        Datadog::OpenFeature::Configuration::AgentlessEndpoint.new(
          URI("https://example.test/config?token=abc%"),
          managed: false,
        )
      end

      it "requests the endpoint as built and reports the selection as not sent" do
        expect(activation.activate(provider)).to be(component)
        expect(requested_endpoints).to eq([endpoint])
        expect(logger).to have_received(:error).with(/\Aflag_selection was not sent \(/).once
      end
    end

    context "when the selection makes the request URL too long" do
      let(:provider_selection) { selection(tags: Array.new(31) { |index| format("%02d", index) + "\u00E9" * 99 }) }
      let(:second_selection) { provider_selection }

      it "requests the full configuration and reports the URL limit" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(requested_endpoints).to eq([endpoint])
        expect(logger).to have_received(:error).with(
          "flag_selection was not sent (too_many_values: the request URL is at most 8192 bytes). " \
            "Loading the full flag configuration.",
        ).twice
        expect(telemetry).to have_received(:inc)
          .with("tracers", "flag_selection.dropped", 1, tags: {reason: "too_many_values"}).once
      end

      it "counts the inherited URL-limit drop again in a forked child" do
        activation.activate(provider)

        activation.after_fork

        expect(telemetry).to have_received(:inc)
          .with("tracers", "flag_selection.dropped", 1, tags: {reason: "too_many_values"}).twice
      end
    end

    context "with Remote Configuration delivery" do
      let(:remote_config_warning) do
        "flag_selection is not supported when flags are delivered through Remote Config. " \
          "Loading the full flag configuration."
      end

      before { settings.feature_flags.configuration_source = "remote_config" }

      it "warns once per process when providers set a selection" do
        activation.activate(provider)
        activation.activate(second_provider)

        expect(logger).to have_received(:warn).with(remote_config_warning).once
        expect(logger).not_to have_received(:warn).with(differs_warning)
        expect(logger).not_to have_received(:error)
        expect(telemetry).not_to have_received(:inc)
      end

      it "warns when Remote Configuration started before the provider" do
        activation.start!
        activation.activate(provider)

        expect(logger).to have_received(:warn).with(remote_config_warning).once
      end

      it "warns for a selection that would be dropped" do
        allow(provider).to receive(:flag_selection).and_return(selection(tags: [1]))
        activation.activate(provider)

        expect(logger).to have_received(:warn).with(remote_config_warning).once
        expect(logger).not_to have_received(:error)
      end

      it "warns for a selection that would be dropped when Remote Configuration started before the provider" do
        allow(provider).to receive(:flag_selection).and_return(selection(tags: [1]))
        activation.start!
        activation.activate(provider)

        expect(logger).to have_received(:warn).with(remote_config_warning).once
        expect(logger).not_to have_received(:error)
      end

      context "without a selection" do
        let(:provider_selection) { nil }

        it "does not warn" do
          activation.activate(provider)

          expect(logger).not_to have_received(:warn).with(remote_config_warning)
        end

        it "does not warn when Remote Configuration started before the provider" do
          activation.start!
          activation.activate(provider)

          expect(logger).not_to have_received(:warn).with(remote_config_warning)
        end
      end
    end

    context "with Remote Configuration delivery from the legacy setting" do
      before { settings.open_feature.enabled = true }

      it "warns" do
        activation.activate(provider)

        expect(logger).to have_received(:warn).with(
          "flag_selection is not supported when flags are delivered through Remote Config. " \
            "Loading the full flag configuration.",
        ).once
      end
    end

    it "keeps the once-per-process warnings when the activation is rebuilt" do
      activation.activate(provider)
      activation.activate(second_provider)
      rebuilt = described_class.new(settings, agent_settings, remote, logger: logger, telemetry: telemetry)
      rebuilt.activate(provider)
      rebuilt.activate(second_provider)

      expect(logger).to have_received(:warn).with(differs_warning).once
    end

    it "resets the once-per-process warnings in a forked child" do
      third_provider = instance_double(
        Datadog::OpenFeature::Provider,
        after_fork: nil,
        flag_selection: selection(tags: ["team:c"]),
      )
      activation.activate(provider)
      activation.activate(second_provider)

      activation.after_fork
      activation.activate(third_provider)

      expect(logger).to have_received(:warn).with(differs_warning).twice
    end

    it "counts nothing in a forked child when the claimed selection was sent" do
      activation.activate(provider)

      activation.after_fork

      expect(telemetry).not_to have_received(:inc)
    end
  end
end

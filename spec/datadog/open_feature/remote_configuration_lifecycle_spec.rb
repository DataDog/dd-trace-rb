# frozen_string_literal: true

require "spec_helper"
require "datadog/open_feature"
require "datadog/open_feature/provider"

RSpec.describe "Feature Flags Remote Configuration lifecycle" do
  let(:configuration) { ::OpenFeature::SDK::Configuration.new }

  def configure(source = nil)
    Datadog.configure do |c|
      c.feature_flags.configuration_source = source if source
      c.feature_flags.agentless.base_url = "http://ffe.test/config"
      c.feature_flags.agentless.poll_interval_seconds = 600
      c.open_feature.evaluation_counts_enabled = false
      c.remote.enabled = true
      c.telemetry.enabled = false
    end
  end

  def remote
    Datadog.send(:components, allow_initialization: false).remote
  end

  let(:flags) do
    '{"id":"1","createdAt":"2024-04-17T19:40:53.716Z","format":"SERVER",' \
      '"environment":{"name":"test"},"flags":{}}'
  end

  before do
    allow_any_instance_of(Datadog::Core::Remote::Negotiation).to receive(:endpoint?).and_return(false)
  end

  after do
    configuration.send(:reset)
    Datadog.shutdown!
    Datadog.configuration.reset!
    Datadog::OpenFeature.instance_variable_set(:@adopted_providers, nil)
  end

  context "with Remote Configuration delivery" do
    it "registers Feature Flags without starting polling" do
      configure("remote_config")

      expect(remote).not_to be_started
      expect(remote.instance_variable_get(:@capabilities).products).to include("FFE_FLAGS")
    end

    it "times out set_provider_and_wait before the first request and names the cause" do
      Datadog.configure { |c| c.feature_flags.initialization_timeout_ms = 200 }
      configure("remote_config")
      errors = []
      allow(Datadog.logger).to receive(:error) { |message| errors << message }

      expect { configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new) }
        .to raise_error(::OpenFeature::SDK::ProviderInitializationError)

      expect(remote).not_to be_started
      expect(errors).to include(a_string_including("Remote Configuration polling starts with the first request"))
    end

    def hold_provider_event(event_type)
      dispatching = Queue.new
      release = Queue.new
      held = false
      allow(configuration).to receive(:dispatch_provider_event).and_wrap_original do |method, provider, event, *rest|
        if event == event_type && !held
          held = true
          dispatching << true
          release.pop
        end
        method.call(provider, event, *rest)
      end
      [dispatching, release]
    end

    def deliver_first_configuration(provider)
      activation = Datadog.send(:components, allow_initialization: false).send(:open_feature_activation)
      try_wait_until { activation.providers.include?(provider) }
      Thread.new do
        # Returns when Remote Configuration would release the first request.
        activation.component.reconfigure!(flags)
        configuration.send(:provider_state, provider)
      end
    end

    it "keeps the first configuration from returning until the SDK marks the provider ready" do
      configure("remote_config")
      ready_dispatching, release_ready = hold_provider_event(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY)
      provider = Datadog::OpenFeature::Provider.new
      configuration.set_provider(provider)

      delivery = deliver_first_configuration(provider)
      ready_dispatching.pop

      returned_early = !delivery.join(0.2).nil?
      release_ready << true

      expect(returned_early).to be(false)
      expect(delivery.value).to eq(::OpenFeature::SDK::ProviderState::READY)
    end

    it "keeps the first configuration from returning until a timed-out provider recovers" do
      Datadog.configure { |c| c.feature_flags.initialization_timeout_ms = 100 }
      configure("remote_config")
      error_dispatching, release_error = hold_provider_event(::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR)
      allow(Datadog.logger).to receive(:error)
      provider = Datadog::OpenFeature::Provider.new
      configuration.set_provider(provider)
      error_dispatching.pop

      delivery = deliver_first_configuration(provider)

      returned_early = !delivery.join(0.2).nil?
      release_error << true

      expect(returned_early).to be(false)
      expect(delivery.value).to eq(::OpenFeature::SDK::ProviderState::READY)
    end

    it "starts one worker, on the first request after a Rails-style reconfiguration" do
      started_workers = []
      allow_any_instance_of(Datadog::Core::Remote::Worker).to receive(:start).and_wrap_original do |method|
        started_workers << method.receiver
        method.call
      end
      configure("remote_config")
      configuration.set_provider(Datadog::OpenFeature::Provider.new)
      configure("remote_config")

      expect(started_workers).to be_empty

      Datadog::Core::Remote::Tie.boot

      expect(started_workers).to eq([remote.worker])
    end

    it "leaves polling in a forked child to the child's first request" do
      skip "Fork not supported" unless Process.respond_to?(:fork)
      configure("remote_config")

      expect_in_fork do
        started_before_boot = remote.started?
        Datadog::Core::Remote::Tie.boot
        started_after_boot = remote.started?
        remote.shutdown!

        raise "Remote Configuration started before the first request" if started_before_boot
        raise "Remote Configuration did not start on the first request" unless started_after_boot
      end
    end
  end

  context "with the default configuration source", webmock: true do
    let!(:configuration_requests) do
      stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return(
        status: 200,
        body: %({"data":{"type":"universal-flag-configuration","id":"1","attributes":#{flags}}}),
      )
    end

    it "uses agentless delivery when the provider initializes, without starting Remote Configuration" do
      configure

      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new)

      expect(configuration_requests).to have_been_requested.once
      expect(remote).not_to be_started
    end
  end
end

# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "datadog/open_feature"
require "datadog/open_feature/provider"

# Rails calls Datadog.configure in an initializer and again after initialization, with a provider set in between.
RSpec.describe "Feature Flags agentless delivery across Datadog.configure", webmock: true do
  let(:flags) do
    '{"id":"1","createdAt":"2024-04-17T19:40:53.716Z","format":"SERVER",' \
      '"environment":{"name":"test"},"flags":{}}'
  end
  let(:agentless_body) { %({"data":{"type":"universal-flag-configuration","id":"1","attributes":#{flags}}}) }
  let(:configuration) { ::OpenFeature::SDK::Configuration.new }
  let(:events) { Queue.new }
  let(:requests) { Queue.new }
  let(:base_url) { "http://ffe.test/config" }

  def configure(base_url: self.base_url, api_key: nil)
    Datadog.configure do |c|
      c.feature_flags.configuration_source = "agentless"
      c.feature_flags.initialization_timeout_ms = 10_000
      c.feature_flags.agentless.base_url = base_url
      if api_key
        c.site = "ffe.test"
        c.api_key = api_key
      end
      c.feature_flags.agentless.poll_interval_seconds = 600
      c.open_feature.evaluation_counts_enabled = false
      c.remote.enabled = false
      c.telemetry.enabled = false
      c.env = "test"
    end
  end

  def drain(queue)
    items = []
    items << queue.pop until queue.empty?
    items
  end

  def stub_configuration(url = %r{\Ahttp://ffe\d?\.test/config})
    stub_request(:get, url).to_return do |request|
      requests << request
      if request.headers["If-None-Match"] == "v1"
        {status: 304}
      else
        {status: 200, body: agentless_body, headers: {"ETag" => "v1"}}
      end
    end
  end

  def flag_configuration(created_at, value)
    flags = %({"id":"1","createdAt":"#{created_at}","format":"SERVER","environment":{"name":"test"},) +
      %("flags":{"f":{"key":"f","enabled":true,"variationType":"STRING",) +
      %("variations":{"a":{"key":"a","value":"#{value}"}},) +
      %("allocations":[{"key":"al","rules":[],"splits":[{"variationKey":"a","shards":[]}],"doLog":false}]}}})
    %({"data":{"type":"universal-flag-configuration","id":"1","attributes":#{flags}}})
  end

  def next_request
    Timeout.timeout(5) { requests.pop }
  end

  before do
    configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, ->(_) { events << :ready })
    configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR, ->(_) { events << :error })
    configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE, ->(_) { events << :stale })
  end

  after do
    configuration.send(:reset)
    Datadog.shutdown!
    Datadog.configuration.reset!
    Datadog::OpenFeature.instance_variable_set(:@adopted_providers, nil)
  end

  context "with a READY provider" do
    before do
      stub_configuration
      configure
      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new)
      next_request
      drain(events)
    end

    it "keeps the provider READY without a state event" do
      configure

      expect(drain(events)).to eq([])
      expect(Datadog.send(:components).open_feature.configuration_received?).to be(true)
    end

    it "revalidates with the replaced source's ETag" do
      configure

      expect(next_request.headers["If-None-Match"]).to eq("v1")
    end

    it "reports configuration lost when the replacement requests other configuration" do
      configure(base_url: "http://ffe2.test/config")

      expect(next_request.headers).not_to include("If-None-Match")
      expect(Timeout.timeout(5) { [events.pop, events.pop] }).to eq([:stale, :ready])
    end

    it "reports configuration lost on Datadog.shutdown!" do
      Datadog.shutdown!

      expect(drain(events)).to eq([:stale])
    end
  end

  context "with a READY provider on the managed endpoint" do
    before do
      stub_configuration(%r{\Ahttps://ufc-server\.ff-cdn\.ffe\.test/})
      configure(base_url: nil, api_key: "first-key")
      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new)
      next_request
      drain(events)
    end

    it "reports configuration lost when the API key changes" do
      configure(base_url: nil, api_key: "second-key")

      request = next_request
      expect(request.headers["Dd-Api-Key"]).to eq("second-key")
      expect(request.headers).not_to include("If-None-Match")
      expect(Timeout.timeout(5) { [events.pop, events.pop] }).to eq([:stale, :ready])
    end
  end

  context "after the engine rejects a later payload" do
    def evaluate
      configuration.provider.fetch_string_value(flag_key: "f", default_value: "default", evaluation_context: nil).value
    end

    before do
      responses = Queue.new
      responses << {status: 200, body: flag_configuration("2024-04-17T19:40:53.716Z", "accepted"), headers: {"ETag" => "v1"}}
      responses << {status: 200, body: flag_configuration("not-a-date", "rejected"), headers: {"ETag" => "v2"}}
      stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return do |request|
        requests << request
        responses.empty? ? {status: 304} : responses.pop
      end
      configure
      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new)
      next_request
      Datadog.send(:components).send(:open_feature_activation).instance_variable_get(:@configuration_source).send(:poll)
      next_request
      drain(events)
    end

    it "keeps serving the accepted configuration and revalidates its ETag" do
      configure

      expect(evaluate).to eq("accepted")
      expect(drain(events)).to eq([])
      expect(next_request.headers["If-None-Match"]).to eq("v1")
    end
  end

  context "when a configuration-changed handler calls Datadog.configure" do
    before do
      responses = Queue.new
      responses << {status: 200, body: flag_configuration("2024-04-17T19:40:53.716Z", "first"), headers: {"ETag" => "v1"}}
      responses << {status: 200, body: flag_configuration("2024-04-18T19:40:53.716Z", "second"), headers: {"ETag" => "v2"}}
      stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return do |request|
        requests << request
        responses.empty? ? {status: 304} : responses.pop
      end
      configure
      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new, domain: "first")
      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new, domain: "second")
      next_request
      drain(events)
    end

    it "notifies every provider of the change" do
      changed_events = 0
      reconfigured = false
      configuration.add_handler(
        ::OpenFeature::SDK::ProviderEvent::PROVIDER_CONFIGURATION_CHANGED,
        ->(_) {
          changed_events += 1
          next if reconfigured

          reconfigured = true
          configure
        },
      )

      Datadog.send(:components).send(:open_feature_activation).instance_variable_get(:@configuration_source).send(:poll)

      expect(changed_events).to eq(2)
    end
  end

  it "reports READY to a provider still initializing when its component is replaced" do
    release = Queue.new
    stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return(
      lambda do |request|
        requests << request
        release.pop
        {status: 200, body: agentless_body, headers: {"ETag" => "v1"}}
      end,
    )
    configure
    initialization = Thread.new do
      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new)
    rescue => e
      e
    end
    next_request

    replacement = Thread.new { configure }
    next_request
    release << true
    release << true
    expect(replacement.join(5)).not_to be_nil
    expect(initialization.join(5)).not_to be_nil
    expect(initialization.value).not_to be_a(Exception)
    expect(drain(events)).to eq([:ready])
  ensure
    3.times { release << true }
    replacement&.join(5)
    initialization&.join(5)
  end

  # Every provider times out, and the first payload's READY reaches only the first provider: a blocking handler holds
  # the poller until Datadog.configure kills it. Requests after the first wait for `hold`. Returns the other providers.
  def miss_ready_for_later_providers(release, hold, count: 2)
    stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return(
      lambda do |request|
        requests << request
        (requests.size == 1) ? release.pop : hold.pop
        {status: 200, body: agentless_body, headers: {"ETag" => "v1"}}
      end,
    )
    configure
    Datadog.configure { |c| c.feature_flags.initialization_timeout_ms = 1 }
    providers = Array.new(count) { Datadog::OpenFeature::Provider.new }
    providers.each_with_index do |provider, index|
      configuration.set_provider_and_wait(provider, domain: "domain-#{index}")
    rescue ::OpenFeature::SDK::ProviderInitializationError
      nil
    end
    later_providers = providers.drop(1)
    later_providers.each do |provider|
      expect(configuration.send(:provider_state, provider)).to eq(::OpenFeature::SDK::ProviderState::ERROR)
    end

    ready_handler_entered = Queue.new
    blocking_ready_handler = ->(_) {
      ready_handler_entered << true
      Queue.new.pop
    }
    configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, blocking_ready_handler)
    release << true
    Timeout.timeout(5) { ready_handler_entered.pop }
    configuration.remove_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, blocking_ready_handler)
    later_providers
  end

  it "times out a provider initializing while the replacement components stall at startup" do
    release = Queue.new
    stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return(
      lambda do |request|
        requests << request
        release.pop
        {status: 200, body: agentless_body, headers: {"ETag" => "v1"}}
      end,
    )
    configure
    Datadog.configure { |c| c.feature_flags.initialization_timeout_ms = 1500 }
    initialization = Thread.new do
      configuration.set_provider_and_wait(Datadog::OpenFeature::Provider.new)
    rescue => e
      e
    end
    next_request
    stall = Queue.new
    stalled = Queue.new
    allow(Datadog::OpenFeature).to receive(:reattach).and_wrap_original do |original, activation|
      stalled << true
      stall.pop
      original.call(activation)
    end
    replacement = Thread.new { configure }
    Timeout.timeout(5) { stalled.pop }

    expect(initialization.join(5)).not_to be_nil
    expect(initialization.value.message).to include("timed out")
  ensure
    3.times { stall&.push(true) }
    3.times { release << true }
    replacement&.join(5)
    initialization&.join(5)
    # Provider#init stops waiting for its replacement lookup thread on timeout.
    # The thread finishes after `replacement` releases the Datadog.configure lock.
    Thread.list
      .select { |thread| thread.name == "Datadog::OpenFeature::Provider#reactivate_until" }
      .each { |lookup_thread| lookup_thread.join(5) }
  end

  it "does not repeat READY after a timed-out provider's READY handler moved it to another endpoint" do
    release = Queue.new
    hold = Queue.new
    stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return(
      lambda do |request|
        requests << request
        release.pop
        {status: 200, body: agentless_body, headers: {"ETag" => "v1"}}
      end,
    )
    stub_request(:get, %r{\Ahttp://ffe2\.test/config}).to_return(
      lambda do |request|
        requests << request
        hold.pop
        if request.headers["If-None-Match"] == "v2"
          {status: 304}
        else
          {status: 200, body: agentless_body, headers: {"ETag" => "v2"}}
        end
      end,
    )
    configure
    Datadog.configure { |c| c.feature_flags.initialization_timeout_ms = 1 }
    provider = Datadog::OpenFeature::Provider.new
    begin
      configuration.set_provider_and_wait(provider)
    rescue ::OpenFeature::SDK::ProviderInitializationError
      nil
    end
    ready_events = Queue.new
    configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, ->(_) { ready_events << true })
    moved = false
    configuration.add_handler(
      ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY,
      ->(_) {
        next if moved

        moved = true
        configure(base_url: "http://ffe2.test/config")
      },
    )

    release << true
    Timeout.timeout(5) { ready_events.pop }
    hold << true
    Timeout.timeout(5) { ready_events.pop }
    expect(configuration.send(:provider_state, provider)).to eq(::OpenFeature::SDK::ProviderState::READY)
    drain(requests)

    configure(base_url: "http://ffe2.test/config")
    expect(next_request.headers["If-None-Match"]).to eq("v2")

    expect(drain(ready_events)).to eq([])
  ensure
    3.times { release << true }
    3.times { hold << true }
  end

  context "with a provider that missed READY when Datadog.configure stopped the poller" do
    let(:release) { Queue.new }
    let(:hold) { Queue.new }

    after { 3.times { hold << true } }

    it "reports READY to it from the replacement poller" do
      second_provider, = miss_ready_for_later_providers(release, hold)
      ready_threads = Queue.new
      configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, ->(_) { ready_threads << Thread.current })
      # The SDK runs a new handler at once for the first provider, which is already READY.
      ready_threads.clear

      configure

      expect(Timeout.timeout(5) { ready_threads.pop }).not_to eq(Thread.current)
      expect(configuration.send(:provider_state, second_provider)).to eq(::OpenFeature::SDK::ProviderState::READY)
    end

    it "reports READY to it when Datadog.configure kills the poller before the SDK records READY" do
      stub_request(:get, %r{\Ahttp://ffe\.test/config}).to_return(
        lambda do |request|
          requests << request
          (requests.size == 1) ? release.pop : hold.pop
          {status: 200, body: agentless_body, headers: {"ETag" => "v1"}}
        end,
      )
      configure
      Datadog.configure { |c| c.feature_flags.initialization_timeout_ms = 1 }
      first_provider = Datadog::OpenFeature::Provider.new
      second_provider = Datadog::OpenFeature::Provider.new
      [[first_provider, "first"], [second_provider, "second"]].each do |provider, domain|
        configuration.set_provider_and_wait(provider, domain: domain)
      rescue ::OpenFeature::SDK::ProviderInitializationError
        nil
      end
      dispatch_entered = Queue.new
      blocked = false
      allow(configuration).to receive(:dispatch_provider_event).and_wrap_original do |original, provider, *args|
        if !blocked && provider.equal?(second_provider) &&
            args.first == ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY && Thread.current != Thread.main
          blocked = true
          dispatch_entered << true
          Queue.new.pop
        end
        original.call(provider, *args)
      end
      release << true
      Timeout.timeout(5) { dispatch_entered.pop }

      ready_providers = Queue.new
      configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, ->(_) { ready_providers << true })
      # The SDK runs a new handler at once for the first provider, which is already READY.
      ready_providers.clear

      configure

      Timeout.timeout(5) { ready_providers.pop }
      expect(configuration.send(:provider_state, second_provider)).to eq(::OpenFeature::SDK::ProviderState::READY)
    end

    it "stops the READY replay when a handler's Datadog.configure rejects the handover" do
      second_provider, third_provider = miss_ready_for_later_providers(release, hold, count: 3)
      replaying_threads = Queue.new
      armed = false
      configuration.add_handler(
        ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY,
        ->(_) {
          next unless armed

          armed = false
          replaying_threads << Thread.current
          Datadog.configure { |c| c.feature_flags.enabled = false }
        },
      )
      armed = true

      configure

      expect(Timeout.timeout(5) { replaying_threads.pop }.join(5)).not_to be_nil
      expect(configuration.send(:provider_state, second_provider)).to eq(::OpenFeature::SDK::ProviderState::STALE)
      expect(configuration.send(:provider_state, third_provider)).not_to eq(::OpenFeature::SDK::ProviderState::READY)
    end

    it "stops the READY replay when a later Datadog.configure rejects an accepted handover" do
      second_provider, third_provider = miss_ready_for_later_providers(release, hold, count: 3)
      replaying_threads = Queue.new
      armed = false
      configuration.add_handler(
        ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY,
        ->(_) {
          next unless armed

          armed = false
          replaying_threads << Thread.current
          configure
          Datadog.configure { |c| c.feature_flags.enabled = false }
        },
      )
      armed = true

      configure

      expect(Timeout.timeout(5) { replaying_threads.pop }.join(5)).not_to be_nil
      expect(configuration.send(:provider_state, second_provider)).to eq(::OpenFeature::SDK::ProviderState::STALE)
      expect(configuration.send(:provider_state, third_provider)).not_to eq(::OpenFeature::SDK::ProviderState::READY)
    end

    it "hands the configuration over when the replayed READY handler calls Datadog.configure" do
      miss_ready_for_later_providers(release, hold)
      handed_over = Queue.new
      armed = false
      configuration.add_handler(
        ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY,
        ->(_) {
          next unless armed

          armed = false
          configure
          handed_over << Datadog.send(:components).open_feature.configuration_received?
        },
      )
      armed = true

      configure

      expect(Timeout.timeout(5) { handed_over.pop }).to be(true)
    end
  end
end

# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "datadog/open_feature/configuration/agentless_endpoint"
require "datadog/open_feature/agentless/configuration_source"
require "datadog/open_feature/flag_selection_reporter"
require "datadog/tracing/span_operation"

RSpec.describe Datadog::OpenFeature::Agentless::ConfigurationSource do
  subject(:source) do
    described_class.new(
      endpoint: endpoint,
      api_key: "secret",
      service: "checkout",
      poll_interval_seconds: 30,
      request_timeout_seconds: 5,
      apply: apply,
      logger: logger,
      flag_selection_reporter: flag_selection_reporter,
      transport: transport,
      random: random,
      retry_wait: retry_wait,
    )
  end

  let(:endpoint) do
    Datadog::OpenFeature::Configuration::AgentlessEndpoint.new(
      URI("https://example.test/config"),
      managed: true,
    )
  end
  let(:transport) { instance_double(Datadog::OpenFeature::Agentless::Transport) }
  let(:logger) { instance_double(Datadog::Core::Logger, warn: nil, error: nil, debug: nil, debug?: true) }
  let(:flag_selection_reporter) { instance_double(Datadog::OpenFeature::FlagSelectionReporter, report_ignored: nil) }
  let(:apply) { ->(_configuration, _etag) {} }
  let(:random) { -> { 0.5 } }
  let(:retry_wait) { ->(_delay) { false } }
  let(:attributes) do
    {
      "format" => "SERVER",
      "createdAt" => "2026-09-08T00:00:00Z",
      "environment" => {"name" => "test"},
      "flags" => {},
    }
  end
  let(:body) do
    JSON.generate(
      "data" => {
        "type" => "universal-flag-configuration",
        "attributes" => attributes,
      },
    )
  end

  def response(status:, etag: nil, body: nil, error: nil, flag_selection_ignored: nil)
    Datadog::OpenFeature::Agentless::Response.new(
      status: status,
      etag: etag,
      body: body,
      error: error,
      flag_selection_ignored: flag_selection_ignored,
    )
  end

  describe ".build" do
    subject(:built_source) do
      described_class.build(
        settings,
        endpoint: endpoint,
        apply: apply,
        logger: logger,
        flag_selection_reporter: flag_selection_reporter,
      )
    end

    let(:settings) { Datadog::Core::Configuration::Settings.new }

    before { settings.api_key = nil }

    it "rejects a managed endpoint without an API key" do
      expect(logger).to receive(:warn).with(a_string_including("requires DD_API_KEY"))

      expect(built_source).to be_nil
    end

    context "with a custom endpoint" do
      let(:endpoint) do
        Datadog::OpenFeature::Configuration::AgentlessEndpoint.new(
          URI("https://example.test/config"),
          managed: false,
        )
      end

      it "does not require an API key" do
        expect(built_source).to be_a(described_class)
      end
    end

    context "when polling the endpoint", webmock: true do
      subject(:source) do
        described_class.build(
          settings,
          endpoint: endpoint,
          apply: apply,
          flag_selection_reporter: flag_selection_reporter,
          logger: logger,
        )
      end

      let(:debug_messages) { [] }
      let(:request_without_service) do
        a_request(:get, "https://example.test/config").with { |request| !request.headers.key?("Dd-Service") }
      end

      before do
        settings.api_key = "secret"
        allow(Datadog::OpenFeature::EvaluatorCapabilities).to receive(:dependent_flags?).and_return(false)
        allow(logger).to receive(:debug) { |message, &block| debug_messages << (block ? block.call : message) }
        stub_request(:get, "https://example.test/config").to_return(status: 200, body: body)
      end

      context "with DD_SERVICE set" do
        around do |example|
          ClimateControl.modify("DD_SERVICE" => "checkout") { example.run }
        end

        it "sends the service in DD-Service on every poll" do
          stub_request(:get, "https://example.test/config").to_return(
            {status: 200, body: body, headers: {"ETag" => "v1"}},
            {status: 304},
          )

          2.times { source.poll }

          expect(
            a_request(:get, "https://example.test/config").with(headers: {"DD-Service" => "checkout"}),
          ).to have_been_made.twice
          expect(
            a_request(:get, "https://example.test/config")
              .with(headers: {"DD-Service" => "checkout", "If-None-Match" => "v1"}),
          ).to have_been_made.once
        end
      end

      context "without a configured service" do
        around do |example|
          ClimateControl.modify("DD_SERVICE" => nil, "OTEL_SERVICE_NAME" => nil) { example.run }
        end

        it "sends the inferred default service" do
          source.poll

          expect(
            a_request(:get, "https://example.test/config")
              .with(headers: {"DD-Service" => Datadog::Core::Environment::Ext::FALLBACK_SERVICE_NAME}),
          ).to have_been_made.once
        end
      end

      [nil, "", "   "].each do |service|
        context "with no service (#{service.inspect})" do
          before { settings.service = service }

          it "does not send DD-Service or log why" do
            source.poll

            expect(request_without_service).to have_been_made.once
            expect(debug_messages.grep(/DD-Service header not sent/)).to be_empty
          end
        end
      end

      # Core::TagNormalizer has its own specs. These rows check only that the source sends the normalized name, and
      # that it sends no header when that name is empty. Net::HTTP sends a non-ASCII name as raw UTF-8 bytes.
      [
        ["checkout", "checkout"],
        ["My Service", "my_service"],
        ["Default Web Site/Shop", "default_web_site/shop"],
        ["caf\u00E9-api", "caf\u00E9-api"],
        ["\u652F\u4ED8", "\u652F\u4ED8"],
        ["___", nil],
      ].each do |service, header|
        label = (service.length > 30) ? "#{service[0, 3].inspect}... (#{service.bytesize} bytes)" : service.inspect

        context "when the service is #{label}" do
          before { settings.service = service }

          if header
            it "sends DD-Service: #{(header.length > 30) ? "#{header.length} characters" : header} on every poll" do
              2.times { source.poll }

              expect(
                a_request(:get, "https://example.test/config").with(headers: {"DD-Service" => header}),
              ).to have_been_made.twice
            end
          else
            it "does not send DD-Service and keeps polling" do
              2.times { source.poll }

              expect(request_without_service).to have_been_made.twice
            end
          end
        end
      end

      context "when the service has an empty normalized name" do
        before { settings.service = "___" }

        it "logs why once, without a warning" do
          message = "Feature Flags: service \"___\" has an empty normalized name; DD-Service header not sent"

          2.times { source.poll }

          expect(debug_messages.count(message)).to eq(1)
          expect(logger).not_to have_received(:warn)
          expect(logger).not_to have_received(:error)
        end
      end

      # Each row is a service in another encoding or with invalid UTF-8, and the DD-Service value it sends, or nil for no
      # header. The source converts the service as the tracer does for spans, then Core::TagNormalizer runs.
      [
        ["invalid UTF-8", "My caf\xFF", "my_caf"],
        ["invalid UTF-8 at the 100-byte cut", "#{"a" * 97}\xFFbc", "a" * 97],
        ["a binary encoding and non-ASCII bytes", "My caf\xC3\xA9".b, nil],
        ["a binary encoding and only ASCII bytes", "My Service".b, "my_service"],
        ["a UTF-16 encoding", "My Service".encode(Encoding::UTF_16LE), "my_service"],
      ].each do |description, service, header|
        context "when the service has #{description}" do
          before { settings.service = service }

          if header
            it "sends DD-Service: #{(header.length > 30) ? "#{header.length} characters" : header} on every poll" do
              2.times { source.poll }

              expect(
                a_request(:get, "https://example.test/config").with(headers: {"DD-Service" => header}),
              ).to have_been_made.twice
            end
          else
            it "does not send DD-Service and keeps polling" do
              2.times { source.poll }

              expect(request_without_service).to have_been_made.twice
            end
          end
        end
      end

      # Without a locale, Ruby reads a non-ASCII environment variable as ASCII-8BIT.
      context "when DD_SERVICE is a non-ASCII name that Ruby reads as ASCII-8BIT" do
        let(:service) { "caf\u00E9-api".b }

        around do |example|
          ClimateControl.modify("DD_SERVICE" => "caf\u00E9-api") { example.run }
        end

        # Settings.new reads DD_SERVICE, and an outer `before` builds the settings, so stub ENV first.
        let(:settings) do
          allow(ENV).to receive(:[]).and_call_original
          allow(ENV).to receive(:[]).with("DD_SERVICE").and_return(service)
          Datadog::Core::Configuration::Settings.new
        end

        it "does not send DD-Service, logs why once and keeps polling" do
          message = "Feature Flags: the tracer cannot convert service #{service.inspect} to UTF-8, so spans do not " \
            "use it; DD-Service header not sent"

          2.times { source.poll }

          expect(request_without_service).to have_been_made.twice
          expect(debug_messages.count(message)).to eq(1)
          expect(logger).not_to have_received(:warn)
          expect(logger).not_to have_received(:error)
        end

        it "matches the tracer, which sets no service on a span" do
          expect(settings.service).to eq(service)
          expect(Datadog::Tracing::SpanOperation.new("op", service: settings.service).service).to eq("")
        end
      end

      context "when the service is set with Datadog.configure" do
        subject(:source) do
          described_class.build(
            Datadog.configuration,
            endpoint: endpoint,
            apply: apply,
            flag_selection_reporter: flag_selection_reporter,
            logger: logger,
          )
        end

        before do
          Datadog.configure do |c|
            c.api_key = "secret"
            c.service = service
          end
        end

        context "to a name that the normalizer changes" do
          let(:service) { "My Service" }

          it "sends the normalized name and does not change the configured service" do
            source.poll

            expect(
              a_request(:get, "https://example.test/config").with(headers: {"DD-Service" => "my_service"}),
            ).to have_been_made.once
            expect(Datadog.configuration.service).to eq("My Service")
          end
        end

        ["caf\u00E9-api", "\u652F\u4ED8"].each do |name|
          context "to the non-ASCII name #{name.inspect}" do
            let(:service) { name }

            it "sends the name as it is and does not change the configured service" do
              source.poll

              expect(
                a_request(:get, "https://example.test/config").with(headers: {"DD-Service" => name}),
              ).to have_been_made.once
              expect(Datadog.configuration.service).to eq(name)
            end
          end
        end
      end
    end
  end

  describe "#poll" do
    it "applies a 200 response with its ETag and advances the ETag" do
      expect(transport).to receive(:get).with(nil).and_return(response(status: 200, etag: " next ", body: body))
      expect(apply).to receive(:call).with(JSON.generate(attributes), "next")

      expect { source.poll }.to change(source, :etag).from(nil).to("next")
    end

    it "sends the accepted ETag on the next poll" do
      allow(transport).to receive(:get).with(nil).and_return(response(status: 200, etag: "first", body: body))
      source.poll
      expect(transport).to receive(:get).with("first").and_return(response(status: 304))

      source.poll
    end

    it "does not apply a 304 response" do
      expect(transport).to receive(:get).with(nil).and_return(response(status: 304))
      expect(apply).not_to receive(:call)

      source.poll
    end

    it "retries transport errors three times" do
      error_response = response(status: nil, error: Net::ReadTimeout.new)
      expect(transport).to receive(:get).with(nil).exactly(3).times.and_return(error_response)
      expect(logger).to receive(:warn).once.with(a_string_including("after 3 attempt(s): Net::ReadTimeout"))

      source.poll
    end

    context "when retrying" do
      let(:retry_delays) { [] }
      let(:retry_wait) do
        lambda do |delay|
          retry_delays << delay
          false
        end
      end

      it "uses interval-derived backoff between attempts" do
        allow(transport).to receive(:get).and_return(response(status: 500))

        source.poll

        expect(retry_delays).to eq([5.0, 10.0])
      end

      context "at the bottom of the random range" do
        let(:random) { -> { 0.0 } }

        it "subtracts the full jitter from the backoff" do
          allow(transport).to receive(:get).and_return(response(status: 500))

          source.poll

          expect(retry_delays).to eq([4.0, 8.0])
        end
      end
    end

    [408, 429, 500, 599].each do |status|
      it "retries HTTP #{status} three times" do
        status_response = response(status: status)
        expect(transport).to receive(:get).with(nil).exactly(3).times.and_return(status_response)

        source.poll
      end
    end

    it "does not retry a non-retryable status" do
      expect(transport).to receive(:get).with(nil).once.and_return(response(status: 400))

      source.poll
    end

    {
      401 => "configuration request lacks valid authentication credentials",
      403 => "access to the configuration endpoint is forbidden",
    }.each do |status, reason|
      it "reports HTTP #{status} as an authentication failure without retrying" do
        expect(transport).to receive(:get).with(nil).once.and_return(response(status: status))
        expect(logger).to receive(:warn).once.with(
          "Feature Flags agentless #{reason}; verify endpoint authentication (HTTP #{status})",
        )

        source.poll
      end
    end

    it "reports an unexpected status after a retryable status has warned" do
      allow(transport).to receive(:get).and_return(response(status: 500))
      source.poll

      allow(transport).to receive(:get).and_return(response(status: 404))
      source.poll

      expect(logger).to have_received(:warn)
        .with("Feature Flags agentless configuration endpoint encountered an internal error after 3 attempt(s) (HTTP 500); next poll in 30s").once
      expect(logger).to have_received(:warn)
        .with("Feature Flags agentless configuration endpoint not found after 1 attempt(s) (HTTP 404)").once
    end

    it "keeps the ETag when the next payload is malformed" do
      allow(transport).to receive(:get).with(nil).and_return(response(status: 200, etag: "good", body: body))
      source.poll
      allow(transport).to receive(:get).with("good").and_return(response(status: 200, etag: "bad", body: "{"))

      expect { 2.times { source.poll } }.not_to change(source, :etag).from("good")
      expect(logger).to have_received(:error).once.with(a_string_including("malformed UFC payload"))
    end

    it "keeps the ETag when configuration cannot be applied" do
      expect(transport).to receive(:get).with(nil).and_return(response(status: 200, etag: "rejected", body: body))
      allow(apply).to receive(:call).and_raise(Datadog::OpenFeature::EvaluationEngine::ReconfigurationError)

      expect { source.poll }.not_to change(source, :etag).from(nil)
    end

    context "when the server ignored the flag selection" do
      it "reports the ignored reason after applying the configuration" do
        allow(transport).to receive(:get).with(nil)
          .and_return(response(status: 200, etag: "next", body: body, flag_selection_ignored: "tag_load_failed"))
        expect(apply).to receive(:call).ordered
        expect(flag_selection_reporter).to receive(:report_ignored).with("tag_load_failed").ordered

        source.poll
      end

      it "does not report it for a malformed payload" do
        allow(transport).to receive(:get).with(nil)
          .and_return(response(status: 200, body: "{", flag_selection_ignored: "tag_load_failed"))

        source.poll

        expect(flag_selection_reporter).not_to have_received(:report_ignored)
      end

      it "does not report it when the configuration cannot be applied" do
        allow(transport).to receive(:get).with(nil)
          .and_return(response(status: 200, body: body, flag_selection_ignored: "tag_load_failed"))
        allow(apply).to receive(:call).and_raise(Datadog::OpenFeature::EvaluationEngine::ReconfigurationError)

        source.poll

        expect(flag_selection_reporter).not_to have_received(:report_ignored)
      end
    end

    it "retries through each response outcome with debug logging enabled" do
      allow(logger).to receive(:debug) { |message, &block| block ? block.call : message }
      allow(transport).to receive(:get).and_return(
        response(status: nil, error: SocketError.new),
        response(status: 503),
        response(status: 304),
      )

      source.poll

      expect(transport).to have_received(:get).exactly(3).times
      expect(logger).not_to have_received(:error)
    end

    context "with debug logging enabled" do
      let(:debug_messages) { [] }

      before { allow(logger).to receive(:debug) { |message, &block| debug_messages << (block ? block.call : message) } }

      [
        [400, "configuration request rejected as invalid", 1],
        [404, "configuration endpoint not found", 1],
        [408, "configuration request timed out", 3],
        [429, "configuration request rate limited", 3],
        [500, "configuration endpoint encountered an internal error", 3],
        [502, "configuration endpoint received an invalid upstream response", 3],
        [503, "configuration endpoint is temporarily unavailable", 3],
        [504, "configuration endpoint timed out waiting for an upstream response", 3],
        [599, "configuration endpoint reported a server error", 3],
        [302, "unexpected response from the configuration endpoint", 1],
        [499, "unexpected response from the configuration endpoint", 1],
      ].each do |status, reason, attempts|
        it "explains HTTP #{status} in poll diagnostics and the failure warning" do
          allow(transport).to receive(:get).and_return(response(status: status))

          source.poll

          expect(debug_messages.grep(/poll attempt/)).to eq(
            (1..attempts).map do |attempt|
              "Feature Flags: agentless configuration poll attempt #{attempt}/3: #{reason} (HTTP #{status})"
            end,
          )
          refresh = (attempts == 3) ? "; next poll in 30s" : ""
          expect(logger).to have_received(:warn).once.with(
            "Feature Flags agentless #{reason} after #{attempts} attempt(s) (HTTP #{status})#{refresh}",
          )
        end
      end

      it "logs the ETag of a received configuration" do
        allow(transport).to receive(:get).and_return(response(status: 200, etag: '"v42"', body: body))

        source.poll

        expect(debug_messages).to eq(['Feature Flags: agentless configuration poll attempt 1/3: configuration received (ETag "v42"; HTTP 200)'])
      end

      it "logs a received configuration without an ETag" do
        allow(transport).to receive(:get).and_return(response(status: 200, body: body))

        source.poll

        expect(debug_messages).to eq(["Feature Flags: agentless configuration poll attempt 1/3: configuration received (HTTP 200)"])
      end

      it "logs when the configuration is unchanged" do
        allow(transport).to receive(:get).and_return(response(status: 304))

        source.poll

        expect(debug_messages).to eq(["Feature Flags: agentless configuration poll attempt 1/3: configuration unchanged (HTTP 304)"])
      end

      it "logs when the configuration could not be retrieved" do
        allow(transport).to receive(:get).and_return(response(status: 404))

        source.poll

        expect(debug_messages).to eq(["Feature Flags: agentless configuration poll attempt 1/3: configuration endpoint not found (HTTP 404)"])
      end

      it "logs every ignored malformed payload" do
        allow(transport).to receive(:get).and_return(response(status: 200, body: "{"))

        2.times { source.poll }

        expect(debug_messages.grep(/ignoring malformed/)).to eq(
          ["Feature Flags: ignoring malformed agentless configuration payload"] * 2,
        )
      end

      it "logs when polling stops" do
        source.stop

        expect(debug_messages).to eq(["Feature Flags: stopped agentless configuration polling"])
      end

      it "logs repeated terminal failures at debug after the first warning" do
        allow(transport).to receive(:get).and_return(response(status: 500))
        message = "Feature Flags agentless configuration endpoint encountered an internal error after 3 attempt(s) (HTTP 500); next poll in 30s"

        2.times { source.poll }

        expect(logger).to have_received(:warn).with(message).once
        expect(debug_messages.count(message)).to eq(1)
      end

      it "logs recovery once after failed polls" do
        allow(transport).to receive(:get).and_return(
          response(status: 404),
          response(status: 401),
          response(status: 304),
          response(status: 304),
        )

        4.times { source.poll }

        expect(debug_messages.grep(/recovered/)).to eq(
          ["Feature Flags: agentless configuration delivery recovered after 2 failed poll(s)"],
        )
      end
    end
  end

  describe "#perform" do
    let(:perform_iteration) do
      perform_iteration = source.method(:perform)
      until perform_iteration.owner == described_class
        wrapped_method = perform_iteration.super_method
        raise "ConfigurationSource#perform is missing" unless wrapped_method

        perform_iteration = wrapped_method
      end
      perform_iteration
    end

    it "continues polling after an unexpected error" do
      request_count = 0
      allow(transport).to receive(:get) do
        request_count += 1
        raise TypeError unless request_count == 2

        response(status: 304)
      end

      expect { 3.times { perform_iteration.call } }.not_to raise_error
      expect(request_count).to eq(3)
      expect(logger).to have_received(:error).once.with(
        "Feature Flags agentless poll failed with TypeError; polling continues",
      )
    end

    it "keeps the before-first-poll callback while it runs, so a child forked meanwhile replays it" do
      allow(transport).to receive(:get).and_return(response(status: 304))
      pending_while_running = nil
      source.before_first_poll = -> { pending_while_running = source.instance_variable_get(:@before_first_poll) }

      perform_iteration.call

      expect(pending_while_running).to be_a(Proc)
      expect(source.instance_variable_get(:@before_first_poll)).to be_nil
    end

    it "runs the before-first-poll callback once, before the first request" do
      calls = []
      allow(transport).to receive(:get) do
        calls << :poll
        response(status: 304)
      end
      source.before_first_poll = -> { calls << :before_first_poll }

      2.times { perform_iteration.call }

      expect(calls).to eq([:before_first_poll, :poll, :poll])
    end
  end

  describe "#after_fork" do
    it "allows the child process to report a failure already reported by the parent" do
      allow(transport).to receive(:get).and_return(response(status: 404))

      2.times { source.poll }
      expect(logger).to have_received(:warn)
        .with("Feature Flags agentless configuration endpoint not found after 1 attempt(s) (HTTP 404)").once

      source.send(:after_fork)
      source.poll

      expect(logger).to have_received(:warn)
        .with("Feature Flags agentless configuration endpoint not found after 1 attempt(s) (HTTP 404)").twice
    end
  end

  describe "lifecycle" do
    let(:retry_wait) { nil }

    it "performs no request before start" do
      allow(transport).to receive(:get)

      expect(source).to be_a(described_class)
      expect(transport).not_to have_received(:get)
    end

    it "starts asynchronously once" do
      requested = SizedQueue.new(1)
      allow(transport).to receive(:get) do
        requested.push(true, true)
        response(status: 304)
      rescue ThreadError
        response(status: 304)
      end

      expect(source.start).to be(true)
      expect(source.start).to be(true)
      Timeout.timeout(1) { requested.pop }
      expect(source.stop(false, 1)).to be(true)
      expect(transport).to have_received(:get).once
    ensure
      source&.stop
    end

    it "stops from a handler running on its own polling thread" do
      stopped = Queue.new
      allow(transport).to receive(:get).and_return(response(status: 304))
      source.before_first_poll = lambda do
        stopped << begin
          source.stop
        rescue ThreadError => e
          e
        end
      end

      expect(source.start).to be(true)
      expect(Timeout.timeout(1) { stopped.pop }).to be(true)
    ensure
      source&.stop
    end

    it "cannot start after it has stopped" do
      allow(transport).to receive(:get)
      expect(source.stop).to be(true)

      expect(source.start).to be(false)
      expect(transport).not_to have_received(:get)
    end
  end
end

require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/analytics_examples"

# FFI::Function background native thread
ThreadHelpers.with_leaky_thread_creation(:rdkafka) do
  require "karafka"
end
require "datadog"

RSpec.describe "Karafka patcher" do
  let(:client_id) { SecureRandom.uuid }
  let(:span) do
    spans.find { |s| s.name == span_name }
  end
  let(:config_block) do
    ->(c) {
      c.tracing.instrument :karafka, distributed_tracing: true
      c.tracing.instrument :karafka, describes: /special_/, distributed_tracing: false
    }
  end

  before do
    Datadog.configure(&config_block)
  end

  around do |example|
    # Reset before and after each example; don't allow global state to linger.
    Datadog.registry[:karafka].reset_configuration!
    example.run
    Datadog.registry[:karafka].reset_configuration!
  end

  describe "Karafka::message#consume" do
    let(:span_name) { Datadog::Tracing::Contrib::Karafka::Ext::SPAN_MESSAGE_CONSUME }
    let(:topic_name) { "topic_a" }
    let(:message) do
      metadata = ::Karafka::Messages::Metadata.new(offset: 412, timestamp: Datadog::Core::Utils::Time.now, topic: topic_name)
      ::Karafka::Messages::Message.new(rand.to_s, metadata)
    end
    let(:messages) do
      topic = ::Karafka::Routing::Topic.new(topic_name, double(id: 0))
      ::Karafka::Messages::Builders::Messages.call([message], topic, 0, Datadog::Core::Utils::Time.now)
    end

    it "is expected to send a span" do
      metadata = ::Karafka::Messages::Metadata.new(offset: 412, timestamp: Datadog::Core::Utils::Time.now, topic: "topic_a")
      raw_payload = rand.to_s

      message = ::Karafka::Messages::Message.new(raw_payload, metadata)

      topic = ::Karafka::Routing::Topic.new(message.topic, double(id: 0))
      messages = ::Karafka::Messages::Builders::Messages.call([message], topic, 0, Datadog::Core::Utils::Time.now)

      expect(messages).to all(be_a(::Karafka::Messages::Message))

      expect(spans).to have(1).items
      expect(span).to_not be nil
      expect(span.get_tag("kafka.offset")).to eq 412
      expect(span.get_tag("messaging.destination")).to eq "topic_a"
      expect(span.get_tag("messaging.system")).to eq "kafka"
      expect(span.get_tag("span.kind")).to eq "consumer"
      expect(span).to_not have_error
      expect(span.resource).to eq "topic_a"
    end

    context "when bootstrap.servers is configured" do
      before do
        allow(::Karafka::App.config).to receive(:kafka).and_return({"bootstrap.servers": "kafka-1:9092"})
      end

      it "sets the bootstrap servers tag" do
        metadata = ::Karafka::Messages::Metadata.new
        metadata["offset"] = 412
        message = ::Karafka::Messages::Message.new(rand.to_s, metadata)
        allow(message).to receive(:timestamp).and_return(Datadog::Core::Utils::Time.now)
        allow(message).to receive(:topic).and_return("topic_a")
        topic = ::Karafka::Routing::Topic.new("topic_a", double(id: 0))

        messages = ::Karafka::Messages::Builders::Messages.call([message], topic, 0, Datadog::Core::Utils::Time.now)
        messages.each {}

        expect(span.get_tag("messaging.kafka.bootstrap.servers")).to eq "kafka-1:9092"
      end
    end

    context "when iterated in a worker job whose topic overrides bootstrap.servers" do
      before do
        allow(::Karafka::App.config).to receive(:kafka).and_return({"bootstrap.servers": "kafka-1:9092"})
      end

      it "sets the brokers of the consumed cluster" do
        metadata = ::Karafka::Messages::Metadata.new
        metadata["offset"] = 412
        message = ::Karafka::Messages::Message.new(rand.to_s, metadata)
        allow(message).to receive(:timestamp).and_return(Datadog::Core::Utils::Time.now)
        allow(message).to receive(:topic).and_return("topic_a")
        topic = ::Karafka::Routing::Topic.new("topic_a", double(id: 0))

        messages = ::Karafka::Messages::Builders::Messages.call([message], topic, 0, Datadog::Core::Utils::Time.now)
        Datadog::Tracing::Contrib::Karafka::KafkaConfig.with_job_bootstrap_servers("other-kafka:9092") do
          messages.each {}
        end

        expect(span.get_tag("messaging.kafka.bootstrap.servers")).to eq "other-kafka:9092"
      end
    end

    context "when the message has tracing headers" do
      let(:topic_name) { "topic_a" }
      let(:message) do
        headers = {}
        Datadog::Tracing.trace("producer") do |span, trace|
          Datadog::Tracing::Contrib::Karafka.inject(trace.to_digest, headers)
        end
        metadata = ::Karafka::Messages::Metadata.new(
          :offset => 412,
          headers_accessor => headers,
          :topic => topic_name,
          :timestamp => Datadog::Core::Utils::Time.now,
        )
        raw_payload = rand.to_s

        ::Karafka::Messages::Message.new(raw_payload, metadata)
      end
      let(:headers_accessor) do
        ::Karafka::Messages::Metadata.members.include?(:raw_headers) ? "raw_headers" : "headers"
      end

      context "when distributed tracing is enabled" do
        it "continues the span that produced the message" do
          producer_trace_digest = Datadog::Tracing::Contrib::Karafka.extract(message.metadata[headers_accessor])

          consumer_span = nil
          consumer_trace = nil

          Datadog::Tracing.trace("consumer") do
            consumer_span = Datadog::Tracing.active_span
            consumer_trace = Datadog::Tracing.active_trace

            topic = ::Karafka::Routing::Topic.new(topic_name, double(id: 0))
            messages = ::Karafka::Messages::Builders::Messages.call([message], topic, 0, Datadog::Core::Utils::Time.now)
            # NOTE: The following will iterate through the messages and create a new span representing
            #       the individual message processing (and `span` will refer to that particular span)
            expect(messages).to all(be_a(::Karafka::Messages::Message))

            # assert that the current trace re-set to the original trace after iterating the messages
            expect(Datadog::Tracing.active_trace).to eq(consumer_trace)
            expect(Datadog::Tracing.active_span).to eq(consumer_span)
          end

          # spans:
          #  [consumer span]
          #  [producer span]
          #  ↳ [message processing span]
          expect(spans).to have(3).items

          # assert that the message processing span is a continuation of the producer span, NOT of the consumer span
          expect(span.parent_id).to eq producer_trace_digest.span_id
          expect(span.trace_id).to eq producer_trace_digest.trace_id
        end
      end

      context "when distributed tracing is disabled for the topic in particular" do
        let(:topic_name) { "special_topic" }

        it "correctly sets the configuration" do
          expect(Datadog.configuration.tracing[:karafka][:enabled]).to be true
          expect(Datadog.configuration.tracing[:karafka][:distributed_tracing]).to be true

          expect(Datadog.configuration.tracing[:karafka, "special_topic"][:enabled]).to be true
          expect(Datadog.configuration.tracing[:karafka, "special_topic"][:distributed_tracing]).to be false
        end

        it "does not continue the span that produced the message" do
          consumer_span = nil
          consumer_trace = nil

          Datadog::Tracing.trace("consumer") do
            consumer_span = Datadog::Tracing.active_span
            consumer_trace = Datadog::Tracing.active_trace

            topic = ::Karafka::Routing::Topic.new(topic_name, double(id: 0))
            messages = ::Karafka::Messages::Builders::Messages.call([message], topic, 0, Datadog::Core::Utils::Time.now)
            expect(messages).to all(be_a(::Karafka::Messages::Message))

            # assert that the current trace re-set to the original trace after iterating the messages
            expect(Datadog::Tracing.active_trace).to eq(consumer_trace)
            expect(Datadog::Tracing.active_span).to eq(consumer_span)
          end

          expect(spans).to have(3).items

          # assert that the message span is not continuation of the producer span
          expect(span.parent_id).to eq(consumer_span.id)
          expect(span.trace_id).to eq(consumer_trace.id)
        end
      end

      context "when distributed tracing is not enabled" do
        let(:config_block) do
          ->(c) { c.tracing.instrument :karafka, distributed_tracing: false }
        end

        it "does not continue the span that produced the message" do
          consumer_span = nil
          consumer_trace = nil

          Datadog::Tracing.trace("consumer") do
            consumer_span = Datadog::Tracing.active_span
            consumer_trace = Datadog::Tracing.active_trace

            topic = ::Karafka::Routing::Topic.new(topic_name, double(id: 0))

            messages = ::Karafka::Messages::Builders::Messages.call([message], topic, 0, Datadog::Core::Utils::Time.now)
            # NOTE: The following will iterate through the messages and create a new span representing
            #       the individual message processing (and `span` will refer to that particular span)
            expect(messages).to all(be_a(::Karafka::Messages::Message))

            # assert that the current trace re-set to the original trace after iterating the messages
            expect(Datadog::Tracing.active_trace).to eq(consumer_trace)
            expect(Datadog::Tracing.active_span).to eq(consumer_span)
          end

          # spans:
          #  [consumer span]
          #  ↳ [message processing span]
          #  [producer span]
          expect(spans).to have(3).items

          # assert that the message processing span is a continuation of the consumer span, NOT of the producer span
          expect(span.parent_id).to eq(consumer_span.id)
          expect(span.trace_id).to eq(consumer_trace.id)
        end
      end

      context "when several topic configurations match the topic" do
        let(:topic_name) { "special_topic" }
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka, describes: "special_topic", distributed_tracing: false
            c.tracing.instrument :karafka, describes: /special_/, distributed_tracing: true
          }
        end

        it "applies the configuration added last, continuing the span that produced the message" do
          producer_trace_digest = Datadog::Tracing::Contrib::Karafka.extract(message.metadata[headers_accessor])

          messages.each {}

          expect(span.parent_id).to eq producer_trace_digest.span_id
          expect(span.trace_id).to eq producer_trace_digest.trace_id
        end
      end
    end

    context "when tracing is disabled for the integration" do
      let(:config_block) { ->(c) { c.tracing.instrument :karafka, enabled: false } }

      it "yields each message without creating spans" do
        expect { |probe| messages.each(&probe) }.to yield_successive_args(message)
        expect(spans).to be_empty
      end
    end

    context "when tracing is disabled for a topic" do
      let(:config_block) do
        ->(c) {
          c.tracing.instrument :karafka
          c.tracing.instrument :karafka, describes: /special_/, enabled: false
        }
      end

      context "when consuming messages of that topic" do
        let(:topic_name) { "special_topic" }

        it "yields each message without creating spans" do
          expect { |probe| messages.each(&probe) }.to yield_successive_args(message)
          expect(spans).to be_empty
        end
      end

      context "when consuming messages of another topic" do
        it "yields each message and creates a span for it" do
          expect { |probe| messages.each(&probe) }.to yield_successive_args(message)
          expect(span.resource).to eq "topic_a"
        end
      end
    end

    context "when tracing is disabled for the integration after a broader topic configuration enabled it" do
      let(:topic_name) { "special_topic" }
      let(:config_block) do
        ->(c) {
          c.tracing.instrument :karafka, describes: /special_/, enabled: true
          c.tracing.instrument :karafka, enabled: false
        }
      end

      it "yields each message of a topic that the topic configuration matches and creates a span for it" do
        expect { |probe| messages.each(&probe) }.to yield_successive_args(message)
        expect(span.resource).to eq "special_topic"
      end

      context "when a configuration block disables tracing for the topic name" do
        before do
          Datadog.configure do |c|
            c.tracing.instrument(:karafka, describes: "special_topic") { |topic_settings| topic_settings.enabled = false }
          end
        end

        it "yields each message of that topic without creating spans" do
          expect { |probe| messages.each(&probe) }.to yield_successive_args(message)
          expect(spans).to be_empty
        end
      end

      context "when a configuration block disables tracing for the topic name given as a Symbol" do
        before do
          Datadog.configure do |c|
            c.tracing.instrument(:karafka, describes: :special_topic) { |topic_settings| topic_settings.enabled = false }
          end
        end

        it "yields each message of that topic without creating spans" do
          expect { |probe| messages.each(&probe) }.to yield_successive_args(message)
          expect(spans).to be_empty
        end
      end
    end
  end

  describe "worker.processed" do
    let(:span_name) { Datadog::Tracing::Contrib::Karafka::Ext::SPAN_WORKER_PROCESS }
    let(:job_topic_name) { "topic_a" }
    let(:job) do
      metadata = ::Karafka::Messages::Metadata.new(offset: 412, topic: job_topic_name)
      message = ::Karafka::Messages::Message.new(rand.to_s, metadata)
      double(executor: double(topic: double(name: message.topic, consumer: "ABC"), partition: 0), messages: [message])
    end

    context "when tracing is disabled for the integration" do
      let(:config_block) { ->(c) { c.tracing.instrument :karafka, enabled: false } }

      it "runs the job without creating spans" do
        expect { |probe| Karafka.monitor.instrument("worker.processed", {job: job}, &probe) }.to yield_control
        expect(spans).to be_empty
      end
    end

    context "when tracing is disabled for the job's topic" do
      let(:job_topic_name) { "special_topic" }
      let(:config_block) do
        ->(c) {
          c.tracing.instrument :karafka
          c.tracing.instrument :karafka, describes: /special_/, enabled: false
        }
      end

      it "runs the job without creating spans" do
        expect { |probe| Karafka.monitor.instrument("worker.processed", {job: job}, &probe) }.to yield_control
        expect(spans).to be_empty
      end
    end

    it "is expected to send a span" do
      metadata = ::Karafka::Messages::Metadata.new(offset: 412, topic: "topic_a")
      raw_payload = rand.to_s

      message = ::Karafka::Messages::Message.new(raw_payload, metadata)
      job = double(executor: double(topic: double(name: message.topic, consumer: "ABC"), partition: 0), messages: [message])

      Karafka.monitor.instrument("worker.processed", {job: job}) do
        # Noop
      end

      expect(spans).to have(1).items
      expect(span).to_not be nil
      expect(span.get_tag("kafka.offset")).to eq 412
      expect(span.get_tag("kafka.partition")).to eq 0
      expect(span.get_tag("kafka.message_count")).to eq 1
      expect(span.get_tag("messaging.destination")).to eq "topic_a"
      expect(span.get_tag("messaging.system")).to eq "kafka"
      expect(span.resource).to eq "ABC#consume"
    end
  end

  describe "framework auto-instrumentation" do
    around do |example|
      # Reset before and after each example; don't allow global state to linger.
      Datadog.registry[:waterdrop].reset_configuration!
      reset_activate_framework_once!
      example.run
      Datadog.registry[:waterdrop].reset_configuration!
      reset_activate_framework_once!

      # reset Karafka internal state as well
      Karafka::App.config.internal.status.reset!
      Karafka::App.config.producer = nil
      Karafka.refresh!
    end

    let(:producer_middlewares) { Karafka.producer.middleware.instance_variable_get(:@steps) }

    def reset_activate_framework_once!
      Datadog::Tracing::Contrib::Karafka::Patcher::ACTIVATE_FRAMEWORK_ONLY_ONCE.send(:reset_ran_once_state_for_tests)
    end

    def waterdrop_compatible?
      Datadog::Tracing::Contrib::WaterDrop::Integration.compatible?
    end

    context "when WaterDrop integration is on a compatible version" do
      before do
        skip "WaterDrop is not activated unless it is on a supported version" unless waterdrop_compatible?
      end

      it "automatically enables WaterDrop instrumentation" do
        Karafka::App.setup do |c|
          c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
        end

        expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be true
        expect(Datadog.configuration.tracing[:waterdrop][:distributed_tracing]).to be true

        expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be true
        expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:distributed_tracing]).to be false
      end

      context "when tracing is disabled for the Karafka integration" do
        let(:config_block) { ->(c) { c.tracing.instrument :karafka, enabled: false } }

        it "disables WaterDrop tracing" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be false
        end
      end

      context "when tracing is disabled for the Karafka integration and enabled for a Karafka topic" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka, describes: /special_/, enabled: true
            c.tracing.instrument :karafka, enabled: false
          }
        end

        it "enables WaterDrop tracing for that topic only" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be false
          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be true
        end

        context "when WaterDrop tracing is disabled after initialization" do
          it "disables WaterDrop tracing for that topic" do
            Karafka::App.setup do |c|
              c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
            end
            Datadog.configure { |c| c.tracing.instrument :waterdrop, enabled: false }

            expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
          end
        end

        context "when Karafka tracing is disabled for that topic after initialization" do
          it "disables Karafka and WaterDrop tracing for that topic" do
            Karafka::App.setup do |c|
              c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
            end
            Datadog.configure { |c| c.tracing.instrument :karafka, describes: /special_/, enabled: false }

            expect(Datadog.configuration.tracing[:karafka, "special_topic"][:enabled]).to be false
            expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
          end
        end

        context "when Karafka tracing is disabled for that topic with a configuration block after initialization" do
          it "disables Karafka and WaterDrop tracing for that topic" do
            Karafka::App.setup do |c|
              c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
            end
            Datadog.configure do |c|
              c.tracing.instrument(:karafka, describes: /special_/) { |topic_settings| topic_settings.enabled = false }
            end

            expect(Datadog.configuration.tracing[:karafka, "special_topic"][:enabled]).to be false
            expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
          end
        end

        context "when WaterDrop tracing is disabled for that topic after initialization" do
          it "disables WaterDrop tracing for that topic" do
            Karafka::App.setup do |c|
              c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
            end
            Datadog.configure { |c| c.tracing.instrument :waterdrop, describes: /special_/, enabled: false }

            expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
          end
        end
      end

      context "when tracing is disabled for the Karafka integration and explicitly enabled for WaterDrop" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka, enabled: false
            c.tracing.instrument :waterdrop, enabled: true
          }
        end

        it "keeps WaterDrop tracing enabled" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be true
        end
      end

      context "when distributed tracing is configured for both integrations" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka, distributed_tracing: true
            c.tracing.instrument :waterdrop, distributed_tracing: false
          }
        end

        it "keeps the WaterDrop distributed tracing setting" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:waterdrop][:distributed_tracing]).to be false
        end
      end

      context "when tracing is disabled for the WaterDrop integration" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka
            c.tracing.instrument :waterdrop, enabled: false
          }
        end

        it "keeps WaterDrop tracing disabled" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be false
        end

        context "when WaterDrop tracing is enabled after initialization" do
          let(:config_block) do
            ->(c) {
              c.tracing.instrument :karafka, distributed_tracing: true
              c.tracing.instrument :karafka, describes: /special_/, enabled: false
              c.tracing.instrument :waterdrop, enabled: false
            }
          end

          it "applies the Karafka configurations to WaterDrop" do
            Karafka::App.setup do |c|
              c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
            end
            Datadog.configure { |c| c.tracing.instrument :waterdrop, enabled: true }

            expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be true
            expect(Datadog.configuration.tracing[:waterdrop][:distributed_tracing]).to be true
            expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
          end
        end
      end

      context "when tracing is disabled for a Karafka topic" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka
            c.tracing.instrument :karafka, describes: /special_/, enabled: false
          }
        end

        it "disables WaterDrop tracing for that topic only" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be true
          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
        end
      end

      context "when several Karafka topic configurations match a topic" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka, describes: "special_topic", distributed_tracing: false
            c.tracing.instrument :karafka, describes: /special_/, distributed_tracing: true
          }
        end

        it "applies the Karafka configuration added last to WaterDrop for that topic" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:distributed_tracing]).to be true
        end
      end

      context "when a Karafka topic configuration is changed after initialization" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka
            c.tracing.instrument :karafka, describes: /special_/, distributed_tracing: true
          }
        end

        it "applies the changed Karafka configuration to WaterDrop for that topic" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end
          Datadog.configure do |c|
            c.tracing.instrument :karafka, describes: /special_/, enabled: false, distributed_tracing: false
          end

          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:distributed_tracing]).to be false
        end
      end

      context "when WaterDrop tracing is disabled after initialization" do
        let(:config_block) { ->(c) { c.tracing.instrument :karafka } }

        it "keeps WaterDrop tracing disabled for the topics of Karafka topic configurations added afterwards" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end
          Datadog.configure do |c|
            c.tracing.instrument :waterdrop, enabled: false
            c.tracing.instrument :karafka, describes: /special_/, enabled: true
          end

          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be false
        end
      end

      context "when a WaterDrop topic configuration is added after initialization for the topic of a Karafka topic configuration" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka
            c.tracing.instrument :karafka, describes: "orders-priority", distributed_tracing: true
            c.tracing.instrument :waterdrop, describes: /^orders-/, distributed_tracing: true
          }
        end

        it "applies the added WaterDrop configuration to that topic" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end
          Datadog.configure do |c|
            c.tracing.instrument :waterdrop, describes: "orders-priority", distributed_tracing: false
          end

          expect(Datadog.configuration.tracing[:waterdrop, "orders-priority"][:distributed_tracing]).to be false
        end
      end

      context "when user does not supply a custom producer" do
        it "sets up Karafka.producer with the datadog waterdrop middleware" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(producer_middlewares).to eq([
            Datadog::Tracing::Contrib::WaterDrop::Middleware,
          ])
        end
      end

      context "when the user does supply a custom producer with custom middlewares" do
        let(:custom_middleware) { ->(message) { messsage } }

        it "appends the datadog middleware at the end of the Karafka.producer middleware stack" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
            c.producer = WaterDrop::Producer.new do |producer_config|
              producer_config.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
              producer_config.middleware.append(custom_middleware)
            end
          end

          expect(producer_middlewares).to eq([
            custom_middleware,
            Datadog::Tracing::Contrib::WaterDrop::Middleware,
          ])
        end
      end

      context "when the waterdrop integration is manually configured" do
        let(:config_block) do
          ->(c) {
            c.tracing.instrument :karafka, distributed_tracing: true
            c.tracing.instrument :karafka, describes: /special_/, distributed_tracing: false
            c.tracing.instrument :waterdrop, describes: /special_/, distributed_tracing: true
          }
        end

        it "does not overwrite custom WaterDrop configurations" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(Datadog.configuration.tracing[:karafka][:enabled]).to be true
          expect(Datadog.configuration.tracing[:karafka][:distributed_tracing]).to be(true)
          expect(Datadog.configuration.tracing[:karafka, "special_topic"][:enabled]).to be true
          expect(Datadog.configuration.tracing[:karafka, "special_topic"][:distributed_tracing]).to be(false)

          expect(Datadog.configuration.tracing[:waterdrop][:enabled]).to be true
          expect(Datadog.configuration.tracing[:waterdrop][:distributed_tracing]).to be(true)
          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:enabled]).to be(true)
          expect(Datadog.configuration.tracing[:waterdrop, "special_topic"][:distributed_tracing]).to be(true)
        end

        context "when a WaterDrop topic configuration overlaps a Karafka topic configuration" do
          let(:config_block) do
            ->(c) {
              c.tracing.instrument :karafka
              c.tracing.instrument :waterdrop, describes: "orders-priority", distributed_tracing: false
              c.tracing.instrument :karafka, describes: /^orders-/, distributed_tracing: true
            }
          end

          it "applies the WaterDrop configuration to the topics that both configurations match" do
            Karafka::App.setup do |c|
              c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
            end

            expect(Datadog.configuration.tracing[:waterdrop, "orders-priority"][:distributed_tracing]).to be false
            expect(Datadog.configuration.tracing[:waterdrop, "orders-other"][:distributed_tracing]).to be true
          end
        end

        it "appends the datadog middleware to Karafka.producer only once" do
          Karafka::App.setup do |c|
            c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
          end

          expect(producer_middlewares).to eq([
            Datadog::Tracing::Contrib::WaterDrop::Middleware,
          ])
        end
      end
    end

    context "when the waterdrop integration is not on a compatible version" do
      before do
        skip "WaterDrop is on a supported version" if waterdrop_compatible?
      end

      it "does not attempt to activate waterdrop or append any producer middleware" do
        Karafka::App.setup do |c|
          c.kafka = {"bootstrap.servers": "127.0.0.1:9092"}
        end

        expect(producer_middlewares).to be_empty
      end
    end
  end
end

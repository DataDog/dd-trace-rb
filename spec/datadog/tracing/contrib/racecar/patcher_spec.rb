require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/analytics_examples"
require "datadog/tracing/contrib/span_attribute_schema_examples"
require "datadog/tracing/contrib/svc_src_examples"

require "spec/support/thread_helpers"

# FFI::Function background native thread
ThreadHelpers.with_leaky_thread_creation(:racecar) do
  require "racecar"
end

require "racecar/cli"
require "active_support"
require "datadog"
require "datadog/tracing/contrib/racecar/instrumentation/consumer"
RSpec.describe "Racecar patcher" do
  let(:configuration_options) { {} }

  before do
    Datadog.configure do |c|
      c.tracing.instrument :racecar, configuration_options
    end
  end

  around do |example|
    # Reset before and after each example; don't allow global state to linger.
    Datadog.registry[:racecar].reset_configuration!
    example.run
    Datadog.registry[:racecar].reset_configuration!
  end

  describe "for both single and batch message processing" do
    let(:consumer) { "DummyConsumer" }
    let(:payload) { {consumer_class: consumer} }

    let(:span) do
      spans.find { |s| s.name == Datadog::Tracing::Contrib::Racecar::Ext::SPAN_CONSUME }
    end

    context "that doesn't raise an error" do
      it_behaves_like "tags _dd.svc_src", "racecar" do
        before { ActiveSupport::Notifications.instrument("main_loop.racecar", payload) }
      end

      it "is expected to send a span" do
        ActiveSupport::Notifications.instrument("main_loop.racecar", payload)

        span.tap do |span|
          expect(span).to_not be nil
          expect(span.service).to eq("racecar")
          expect(span.name).to eq("racecar.consume")
          expect(span.resource).to eq(consumer)
          expect(span.get_tag("kafka.consumer")).to eq(consumer)
          expect(span).to_not have_error
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT)).to eq("racecar")
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION)).to eq("consume")
          expect(span.get_tag("span.kind")).not_to eq("consumer")
          expect(span.get_tag("messaging.system")).to eq("kafka")
        end
      end
    end

    context "that raises an error" do
      let(:error_class) { Class.new(StandardError) }

      it "is expected to send a span" do
        # Emulate failure
        begin
          ActiveSupport::Notifications.instrument("main_loop.racecar", payload) do
            raise error_class
          end
        rescue error_class
          nil
        end

        span.tap do |span|
          expect(span).to_not be nil
          expect(span.service).to eq("racecar")
          expect(span.name).to eq("racecar.consume")
          expect(span.resource).to eq(consumer)
          expect(span.get_tag("kafka.consumer")).to eq(consumer)
          expect(span).to have_error
          expect(span.get_tag("span.kind")).not_to eq("consumer")
          expect(span.get_tag("messaging.system")).to eq("kafka")
        end
      end
    end

    it_behaves_like "analytics for integration" do
      before { ActiveSupport::Notifications.instrument("main_loop.racecar", payload) }

      let(:analytics_enabled_var) { Datadog::Tracing::Contrib::Racecar::Ext::ENV_ANALYTICS_ENABLED }
      let(:analytics_sample_rate_var) { Datadog::Tracing::Contrib::Racecar::Ext::ENV_ANALYTICS_SAMPLE_RATE }
    end

    it_behaves_like "measured span for integration", true do
      before { ActiveSupport::Notifications.instrument("main_loop.racecar", payload) }
    end
  end

  describe "for single message processing" do
    let(:topic) { "datadog_tracing_test_dummy" }
    let(:consumer) { "DummyConsumer" }
    let(:partition) { 1 }
    let(:offset) { 2 }
    let(:payload) do
      {
        consumer_class: consumer,
        topic: topic,
        partition: partition,
        offset: offset,
      }
    end

    let(:span) do
      spans.find { |s| s.name == Datadog::Tracing::Contrib::Racecar::Ext::SPAN_MESSAGE }
    end

    context "that doesn't raise an error" do
      it "is expected to send a span" do
        ActiveSupport::Notifications.instrument("process_message.racecar", payload)

        span.tap do |span|
          expect(span).to_not be nil
          expect(span.service).to eq("racecar")
          expect(span.name).to eq("racecar.message")
          expect(span.resource).to eq(consumer)
          expect(span.get_tag("kafka.topic")).to eq(topic)
          expect(span.get_tag("kafka.consumer")).to eq(consumer)
          expect(span.get_tag("kafka.partition")).to eq(partition)
          expect(span.get_tag("kafka.offset")).to eq(offset)
          expect(span.get_tag("kafka.first_offset")).to be nil
          expect(span).to_not have_error
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT)).to eq("racecar")
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION)).to eq("message")
          expect(span.get_tag("span.kind")).to eq("consumer")
          expect(span.get_tag("messaging.system")).to eq("kafka")
        end
      end
    end

    context "with brokers configured" do
      before { allow(Racecar.config).to receive(:brokers).and_return(["kafka-1:9092", "kafka-2:9092"]) }

      it "sets the bootstrap servers tag from the brokers config" do
        ActiveSupport::Notifications.instrument("process_message.racecar", payload)

        expect(span.get_tag("messaging.kafka.bootstrap.servers")).to eq("kafka-1:9092,kafka-2:9092")
      end
    end

    context "that raises an error" do
      let(:error_class) { Class.new(StandardError) }

      it "is expected to send a span" do
        # Emulate failure
        begin
          ActiveSupport::Notifications.instrument("process_message.racecar", payload) do
            raise error_class
          end
        rescue error_class
          nil
        end

        span.tap do |span|
          expect(span).to_not be nil
          expect(span.service).to eq("racecar")
          expect(span.name).to eq("racecar.message")
          expect(span.resource).to eq(consumer)
          expect(span.get_tag("kafka.topic")).to eq(topic)
          expect(span.get_tag("kafka.consumer")).to eq(consumer)
          expect(span.get_tag("kafka.partition")).to eq(partition)
          expect(span.get_tag("kafka.offset")).to eq(offset)
          expect(span.get_tag("kafka.first_offset")).to be nil
          expect(span).to have_error
          expect(span.get_tag("span.kind")).to eq("consumer")
          expect(span.get_tag("messaging.system")).to eq("kafka")
        end
      end
    end

    it_behaves_like "analytics for integration" do
      before { ActiveSupport::Notifications.instrument("process_message.racecar", payload) }

      let(:analytics_enabled_var) { Datadog::Tracing::Contrib::Racecar::Ext::ENV_ANALYTICS_ENABLED }
      let(:analytics_sample_rate_var) { Datadog::Tracing::Contrib::Racecar::Ext::ENV_ANALYTICS_SAMPLE_RATE }
    end

    it_behaves_like "measured span for integration", true do
      before { ActiveSupport::Notifications.instrument("process_message.racecar", payload) }
    end
  end

  describe "for batch message processing" do
    let(:topic) { "datadog_tracing_test_dummy_batch" }
    let(:consumer) { "DummyBatchConsumer" }
    let(:partition) { 1 }
    let(:offset) { 2 }
    let(:message_count) { 5 }
    let(:payload) do
      {
        consumer_class: consumer,
        topic: topic,
        partition: partition,
        message_count: message_count,
        first_offset: offset,
      }
    end

    let(:span) do
      spans.find { |s| s.name == Datadog::Tracing::Contrib::Racecar::Ext::SPAN_BATCH }
    end

    context "that doesn't raise an error" do
      it "is expected to send a span" do
        ActiveSupport::Notifications.instrument("process_batch.racecar", payload)

        span.tap do |span|
          expect(span).to_not be nil
          expect(span.service).to eq("racecar")
          expect(span.name).to eq("racecar.batch")
          expect(span.resource).to eq(consumer)
          expect(span.get_tag("kafka.topic")).to eq(topic)
          expect(span.get_tag("kafka.consumer")).to eq(consumer)
          expect(span.get_tag("kafka.partition")).to eq(partition)
          expect(span.get_tag("kafka.offset")).to be nil
          expect(span.get_tag("kafka.first_offset")).to eq(offset)
          expect(span.get_tag("kafka.message_count")).to eq(message_count)
          expect(span).to_not have_error
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT)).to eq("racecar")
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION)).to eq("batch")
          expect(span.get_tag("span.kind")).to eq("consumer")
          expect(span.get_tag("messaging.system")).to eq("kafka")
        end
      end
    end

    context "that raises an error" do
      let(:error_class) { Class.new(StandardError) }

      it "is expected to send a span" do
        begin
          ActiveSupport::Notifications.instrument("process_batch.racecar", payload) do
            raise error_class
          end
        rescue error_class
          nil
        end

        span.tap do |span|
          expect(span).to_not be nil
          expect(span.service).to eq("racecar")
          expect(span.name).to eq("racecar.batch")
          expect(span.resource).to eq(consumer)
          expect(span.get_tag("kafka.topic")).to eq(topic)
          expect(span.get_tag("kafka.consumer")).to eq(consumer)
          expect(span.get_tag("kafka.partition")).to eq(partition)
          expect(span.get_tag("kafka.offset")).to be nil
          expect(span.get_tag("kafka.first_offset")).to eq(offset)
          expect(span.get_tag("kafka.message_count")).to eq(message_count)
          expect(span).to have_error
          expect(span.get_tag("span.kind")).to eq("consumer")
          expect(span.get_tag("messaging.system")).to eq("kafka")
        end
      end
    end

    it_behaves_like "analytics for integration" do
      before { ActiveSupport::Notifications.instrument("process_batch.racecar", payload) }

      let(:analytics_enabled_var) { Datadog::Tracing::Contrib::Racecar::Ext::ENV_ANALYTICS_ENABLED }
      let(:analytics_sample_rate_var) { Datadog::Tracing::Contrib::Racecar::Ext::ENV_ANALYTICS_SAMPLE_RATE }
    end

    it_behaves_like "measured span for integration", true do
      before { ActiveSupport::Notifications.instrument("process_batch.racecar", payload) }
    end
  end

  describe ".patch_consumer" do
    subject(:patch_consumer) { Datadog::Tracing::Contrib::Racecar::Patcher.patch_consumer }

    context "on a rdkafka-based Racecar (Runner#process available)" do
      # The integration is patched in the outer `before` hook, so the runner is
      # already instrumented by the time this runs.
      it "instruments the runner with the Racecar consumer instrumentation" do
        expect(::Racecar::Runner.ancestors)
          .to include(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::InstanceMethods)
      end

      it "instruments the runner's application consumer" do
        expect(::Racecar::Runner.ancestors)
          .to include(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::RunnerProcessor)
      end

      it "instruments the consumer set" do
        expect(::Racecar::ConsumerSet.ancestors)
          .to include(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::ConsumerSet)
      end
    end

    context "on a ruby-kafka-based Racecar (Runner#consumer exposes the Kafka::Consumer)" do
      before do
        allow(::Racecar::Runner).to receive(:private_method_defined?).with(:process).and_return(false)
        allow(::Racecar::Runner).to receive(:method_defined?).and_call_original
        allow(::Racecar::Runner).to receive(:method_defined?).with(:consumer).and_return(true)
        stub_const("Kafka::Consumer", Class.new)
      end

      context "with ruby-kafka message headers" do
        before do
          stub_const(
            "Kafka::FetchedMessage",
            Class.new do
              def headers
              end
            end,
          )
        end

        it "instruments the runner with the legacy runner and processor instrumentation" do
          expect(::Racecar::Runner).to receive(:prepend)
            .with(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::LegacyRunner)
          expect(::Racecar::Runner).to receive(:prepend)
            .with(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::RunnerProcessor)

          patch_consumer
        end

        it "leaves Kafka::Consumer unpatched" do
          allow(::Racecar::Runner).to receive(:prepend)
          expect(::Kafka::Consumer).not_to receive(:prepend)

          patch_consumer
        end
      end

      context "without ruby-kafka message headers (ruby-kafka < 0.7)" do
        before { stub_const("Kafka::FetchedMessage", Class.new) }

        it "leaves the runner unpatched" do
          expect(::Racecar::Runner).not_to receive(:prepend)

          patch_consumer
        end
      end
    end
  end

  describe ".patch_producer" do
    subject(:patch_producer) { Datadog::Tracing::Contrib::Racecar::Patcher.patch_producer }

    context "when Racecar::Consumer#produce accepts headers" do
      # The integration is patched in the outer `before` hook.
      it "instruments Racecar::Consumer#produce" do
        expect(::Racecar::Consumer.ancestors)
          .to include(Datadog::Tracing::Contrib::Racecar::Instrumentation::Producer::Consumer::InstanceMethods)
      end
    end

    context "when Racecar::Consumer#produce forwards its options to ruby-kafka" do
      before do
        stub_const(
          "Racecar::Consumer",
          Class.new do
            def configure(producer:)
            end

            protected

            def produce(value, **options)
            end
          end,
        )
        stub_const("Kafka::Producer", kafka_producer_class)
      end

      context "with a ruby-kafka producer that accepts headers (ruby-kafka >= 0.7)" do
        let(:kafka_producer_class) do
          Class.new do
            def produce(value, topic:, key: nil, headers: {})
            end
          end
        end

        it "instruments the ruby-kafka producer configured into Racecar::Consumer" do
          expect(::Racecar::Consumer).to receive(:prepend)
            .with(Datadog::Tracing::Contrib::Racecar::Instrumentation::Producer::LegacyConfiguration)

          patch_producer
        end
      end

      context "with a ruby-kafka producer without headers (ruby-kafka < 0.7)" do
        let(:kafka_producer_class) do
          Class.new do
            def produce(value, topic:, key: nil)
            end
          end
        end

        it "leaves Racecar::Consumer#produce uninstrumented" do
          expect(::Racecar::Consumer).not_to receive(:prepend)

          patch_producer
        end
      end
    end
  end
end

# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"
require "datadog/core"
require "datadog/core/ddsketch"

require "spec/support/thread_helpers"

# FFI::Function background native thread
ThreadHelpers.with_leaky_thread_creation(:racecar) do
  require "racecar"
end

require "racecar/cli"
require "active_support"
require "datadog"
require "datadog/tracing/contrib/racecar/instrumentation/consumer"
require "datadog/tracing/contrib/kafka/instrumentation/consumer"

RSpec.describe Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer do
  let(:propagation_key) { Datadog::DataStreams::Processor::PROPAGATION_KEY }

  # Stand-in for a single rdkafka message: only the attributes the
  # instrumentation reads.
  def build_message(topic: "test_topic", partition: 0, offset: 100, headers: {})
    instance_double(
      Rdkafka::Consumer::Message,
      topic: topic,
      partition: partition,
      offset: offset,
      headers: headers,
    )
  end

  before do
    Datadog.configure do |c|
      c.tracing.instrument :racecar
      c.data_streams.enabled = data_streams_enabled
    end
  end

  around do |example|
    # Reset before and after each example; don't allow global state to linger.
    Datadog.registry[:racecar].reset_configuration!
    example.run
    Datadog.registry[:racecar].reset_configuration!
  end

  let(:data_streams_enabled) { true }

  # Drives the prepended Racecar::Runner#process / #process_batch without a live
  # Kafka connection by stubbing the base methods the instrumentation calls super on.
  let(:runner_class) do
    Class.new do
      attr_reader :processed, :pathway_contexts_during_processing

      def initialize
        @processed = []
        @pathway_contexts_during_processing = []
      end

      def process(message)
        @pathway_contexts_during_processing << Datadog::DataStreams.pathway_context
        @processed << message
      end

      def process_batch(messages)
        @pathway_contexts_during_processing << Datadog::DataStreams.pathway_context
        @processed.concat(messages)
      end

      prepend Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer
    end
  end

  let(:runner) { runner_class.new }

  let(:context_before_processing) do
    Datadog::DataStreams::PathwayContext.new(
      hash_value: 12345,
      pathway_start: Time.at(1_700_000_000),
      current_edge_start: Time.at(1_700_000_000),
    )
  end

  describe "consuming a single message" do
    before do
      skip_if_libdatadog_not_supported
    end

    subject(:consume) { runner.process(message) }

    def extract_pathway_context
      extracted = nil
      allow(Datadog::DataStreams).to receive(:set_consume_checkpoint) do |**_kwargs, &block|
        extracted = block.call(propagation_key)
      end
      consume
      extracted
    end

    context "with a pathway context in the message headers" do
      let(:message) do
        build_message(headers: {propagation_key => "upstream-context"})
      end

      it "sets a consume checkpoint for the topic" do
        expect(Datadog::DataStreams).to receive(:set_consume_checkpoint)
          .with(type: "kafka", source: "test_topic", auto_instrumentation: true)

        consume
      end

      it "extracts the upstream pathway context from the message headers" do
        expect(extract_pathway_context).to eq("upstream-context")
      end

      it "still processes the message" do
        consume

        expect(runner.processed).to eq([message])
      end
    end

    context "with symbol-keyed headers (rdkafka <= 0.12)" do
      let(:message) do
        build_message(headers: {propagation_key.to_sym => "upstream-context"})
      end

      it "extracts the upstream pathway context regardless of key type" do
        expect(extract_pathway_context).to eq("upstream-context")
      end
    end

    context "with a repeated pathway context header (rdkafka >= 0.22)" do
      let(:message) do
        build_message(headers: {propagation_key => ["first-context", "last-context"]})
      end

      it "extracts the last value of the repeated header" do
        expect(extract_pathway_context).to eq("last-context")
      end
    end

    context "without a pathway context in the headers" do
      let(:message) { build_message(headers: {}) }

      it "still sets a consume checkpoint without raising" do
        expect(Datadog::DataStreams).to receive(:set_consume_checkpoint)
          .with(type: "kafka", source: "test_topic", auto_instrumentation: true)

        expect { consume }.not_to raise_error
      end
    end

    context "with nil headers" do
      let(:message) { build_message(headers: nil) }

      it "sets a consume checkpoint without raising" do
        expect(Datadog::DataStreams).to receive(:set_consume_checkpoint)
          .with(type: "kafka", source: "test_topic", auto_instrumentation: true)

        expect { consume }.not_to raise_error
      end
    end

    context "with a pathway context active before processing" do
      let(:message) { build_message(headers: {}) }

      before { Datadog::DataStreams.pathway_context = context_before_processing }

      it "processes the message with the consumed pathway context" do
        consume

        expect(runner.pathway_contexts_during_processing.first).not_to be_nil
        expect(runner.pathway_contexts_during_processing.first).not_to be(context_before_processing)
      end

      it "restores that pathway context after processing" do
        consume

        expect(Datadog::DataStreams.pathway_context).to be(context_before_processing)
      end

      context "when processing raises" do
        let(:runner_class) do
          Class.new do
            def process(_message)
              raise "processing failed"
            end

            prepend Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer
          end
        end

        it "restores that pathway context" do
          expect { consume }.to raise_error("processing failed")

          expect(Datadog::DataStreams.pathway_context).to be(context_before_processing)
        end
      end
    end

    context "when setting the checkpoint raises" do
      let(:message) { build_message(headers: {propagation_key => "upstream-context"}) }

      before do
        allow(Datadog::DataStreams).to receive(:set_consume_checkpoint).and_raise("boom")
      end

      it "does not disrupt message processing" do
        expect { consume }.not_to raise_error
        expect(runner.processed).to eq([message])
      end
    end

    context "when Data Streams Monitoring is disabled" do
      let(:data_streams_enabled) { false }
      let(:message) { build_message(headers: {propagation_key => "upstream-context"}) }

      it "does not set a checkpoint but still processes the message" do
        expect(Datadog::DataStreams).not_to receive(:set_consume_checkpoint)

        expect { consume }.not_to raise_error
        expect(runner.processed).to eq([message])
      end
    end
  end

  describe "consuming a batch" do
    before do
      skip_if_libdatadog_not_supported
    end

    subject(:consume_batch) { runner.process_batch(messages) }

    # Two messages from different source topics merging into one step: each must
    # keep its own upstream context (N:1 fan-in).
    let(:messages) do
      [
        build_message(topic: "source_a", partition: 0, offset: 100, headers: {propagation_key => "ctx-a"}),
        build_message(topic: "source_b", partition: 1, offset: 200, headers: {propagation_key => "ctx-b"}),
      ]
    end

    it "sets a consume checkpoint per message, preserving each source" do
      expect(Datadog::DataStreams).to receive(:set_consume_checkpoint)
        .with(type: "kafka", source: "source_a", auto_instrumentation: true).ordered
      expect(Datadog::DataStreams).to receive(:set_consume_checkpoint)
        .with(type: "kafka", source: "source_b", auto_instrumentation: true).ordered

      consume_batch
    end

    it "extracts each message's own upstream pathway context" do
      extracted = []
      allow(Datadog::DataStreams).to receive(:set_consume_checkpoint) do |**_kwargs, &block|
        extracted << block.call(propagation_key)
      end

      consume_batch

      expect(extracted).to eq(["ctx-a", "ctx-b"])
    end

    context "with a pathway context active before processing" do
      before { Datadog::DataStreams.pathway_context = context_before_processing }

      it "restores that pathway context after processing" do
        consume_batch

        expect(Datadog::DataStreams.pathway_context).to be(context_before_processing)
      end
    end

    context "when the batch processing stores the batch's offset" do
      let(:runner_class) do
        Class.new do
          attr_writer :offset_store

          def process_batch(messages)
            @offset_store.call(messages.last)
          end

          prepend Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer
        end
      end

      it "tracks the offset of every message in the batch" do
        allow(Datadog::DataStreams).to receive(:set_consume_checkpoint)
        tracked = []
        allow(Datadog::DataStreams).to receive(:track_kafka_consume) { |*args| tracked << args }
        runner.offset_store = ->(message) { described_class.track_stored_offset(message) }

        consume_batch

        expect(tracked).to eq([["source_a", 0, 100], ["source_b", 1, 200]])
      end
    end

    it "still processes the batch" do
      consume_batch

      expect(runner.processed).to eq(messages)
    end
  end

  describe "storing a processed message's offset" do
    before do
      skip_if_libdatadog_not_supported
    end

    # Stands in for Racecar::ConsumerSet, which stores offsets through its current
    # rdkafka consumer and handles rdkafka's :state error for revoked partitions.
    let(:consumer_set_class) do
      Class.new do
        def initialize(rdkafka_consumer)
          @rdkafka_consumer = rdkafka_consumer
        end

        def current
          @rdkafka_consumer
        end

        def store_offset(message)
          current.store_offset(message)
        rescue Rdkafka::RdkafkaError => e
          raise unless e.code == :state
        end

        prepend Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::ConsumerSet
      end
    end

    let(:rdkafka_consumer_class) do
      Class.new do
        def store_offset(_message, _metadata = nil)
          :stored
        end
      end
    end

    let(:consumer_set) { consumer_set_class.new(rdkafka_consumer_class.new) }
    let(:message) { build_message(topic: "test_topic", partition: 2, offset: 300) }

    subject(:store_offset) { consumer_set.store_offset(message) }

    it "tracks the stored offset for consumer lag" do
      expect(Datadog::DataStreams).to receive(:track_kafka_consume).with("test_topic", 2, 300)

      store_offset
    end

    it "returns the result of storing the offset" do
      expect(store_offset).to eq(:stored)
    end

    it "instruments only the consumer set's rdkafka consumer" do
      consumer_set.current

      expect(rdkafka_consumer_class.new)
        .not_to be_a(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::RdkafkaConsumer)
    end

    context "for the last message of a batch being processed" do
      let(:batch) do
        [
          build_message(topic: "test_topic", partition: 2, offset: 298),
          build_message(topic: "test_topic", partition: 2, offset: 299),
          message,
        ]
      end

      it "tracks the offset of every message in the batch" do
        tracked = []
        allow(Datadog::DataStreams).to receive(:track_kafka_consume) { |*args| tracked << args }

        described_class.tracking_batch_offsets(batch) { store_offset }

        expect(tracked).to eq([["test_topic", 2, 298], ["test_topic", 2, 299], ["test_topic", 2, 300]])
      end
    end

    context "for a message that does not end the batch being processed" do
      let(:batch) { [message, build_message(topic: "test_topic", partition: 2, offset: 301)] }

      it "tracks the offset of that message alone" do
        tracked = []
        allow(Datadog::DataStreams).to receive(:track_kafka_consume) { |*args| tracked << args }

        described_class.tracking_batch_offsets(batch) { store_offset }

        expect(tracked).to eq([["test_topic", 2, 300]])
      end
    end

    context "when rdkafka rejects the offset of a revoked partition" do
      let(:rdkafka_consumer_class) do
        Class.new do
          def store_offset(_message, _metadata = nil)
            raise Rdkafka::RdkafkaError.new(-172)
          end
        end
      end

      it "does not track the offset" do
        expect(Datadog::DataStreams).not_to receive(:track_kafka_consume)

        store_offset
      end
    end

    context "when Data Streams Monitoring is disabled" do
      let(:data_streams_enabled) { false }

      it "does not track the offset" do
        expect(Datadog::DataStreams).not_to receive(:track_kafka_consume)

        store_offset
      end
    end
  end

  describe "consuming through a Racecar 1.x runner" do
    before do
      skip_if_libdatadog_not_supported
    end

    # Stands in for the ruby-kafka consumer of a Racecar 1.x runner.
    let(:kafka_consumer_class) do
      Class.new do
        def initialize(messages)
          @messages = messages
        end

        def each_message(**_kwargs)
          @messages.each { |message| yield message }
        end

        def each_batch(**_kwargs)
          yield Struct.new(:messages).new(@messages)
        end
      end
    end

    let(:legacy_runner_class) do
      Class.new do
        attr_reader :consumer

        def initialize(consumer)
          @consumer = consumer
        end

        prepend Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::LegacyRunner
      end
    end

    let(:messages) do
      [
        build_message(topic: "source_a", partition: 0, offset: 100, headers: {propagation_key => "ctx-a"}),
        build_message(topic: "source_b", partition: 1, offset: 200, headers: {propagation_key => "ctx-b"}),
      ]
    end

    let(:kafka_consumer) { legacy_runner_class.new(kafka_consumer_class.new(messages)).consumer }

    it "instruments the consumer that the runner exposes" do
      expect(kafka_consumer).to be_a(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::LegacyKafkaConsumer)
    end

    it "leaves other consumers of the same class uninstrumented" do
      kafka_consumer

      expect(kafka_consumer_class.new([]))
        .not_to be_a(Datadog::Tracing::Contrib::Racecar::Instrumentation::Consumer::LegacyKafkaConsumer)
    end

    it "sets a consume checkpoint for each message and yields it" do
      expect(Datadog::DataStreams).to receive(:set_consume_checkpoint)
        .with(type: "kafka", source: "source_a", auto_instrumentation: true).ordered
      expect(Datadog::DataStreams).to receive(:set_consume_checkpoint)
        .with(type: "kafka", source: "source_b", auto_instrumentation: true).ordered

      yielded = []
      kafka_consumer.each_message(max_wait_time: 1) { |message| yielded << message }

      expect(yielded).to eq(messages)
    end

    it "sets a consume checkpoint for each message of a batch" do
      extracted = []
      allow(Datadog::DataStreams).to receive(:set_consume_checkpoint) do |**_kwargs, &block|
        extracted << block.call(propagation_key)
      end

      yielded = []
      kafka_consumer.each_batch(max_wait_time: 1) { |batch| yielded.concat(batch.messages) }

      expect(extracted).to eq(["ctx-a", "ctx-b"])
      expect(yielded).to eq(messages)
    end

    context "with a pathway context active before processing" do
      before { Datadog::DataStreams.pathway_context = context_before_processing }

      it "restores that pathway context after processing" do
        kafka_consumer.each_message(max_wait_time: 1) { |_message| }

        expect(Datadog::DataStreams.pathway_context).to be(context_before_processing)
      end
    end

    context "when the Kafka integration instruments the consumer's class" do
      let(:kafka_consumer_class) do
        Class.new(super()) do
          prepend Datadog::Tracing::Contrib::Kafka::Instrumentation::Consumer
        end
      end

      it "sets one consume checkpoint per message" do
        allow(Datadog::DataStreams).to receive(:set_consume_checkpoint)

        kafka_consumer.each_message(max_wait_time: 1) { |_message| }

        expect(Datadog::DataStreams).to have_received(:set_consume_checkpoint).twice
      end

      it "sets a consume checkpoint for each message of a batch" do
        extracted = []
        allow(Datadog::DataStreams).to receive(:set_consume_checkpoint) do |**_kwargs, &block|
          extracted << block&.call(propagation_key)
        end

        kafka_consumer.each_batch(max_wait_time: 1) { |_batch| }

        expect(extracted).to eq(["ctx-a", "ctx-b"])
      end
    end

    context "when the Kafka integration instruments the consumer's class after the runner exposed it" do
      it "sets one consume checkpoint per message" do
        allow(Datadog::DataStreams).to receive(:set_consume_checkpoint)
        instrumented_consumer = kafka_consumer
        kafka_consumer_class.prepend(Datadog::Tracing::Contrib::Kafka::Instrumentation::Consumer)

        instrumented_consumer.each_message(max_wait_time: 1) { |_message| }

        expect(Datadog::DataStreams).to have_received(:set_consume_checkpoint).twice
      end
    end
  end
end

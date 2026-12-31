# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"
require "datadog/core"
require "datadog/core/ddsketch"
require "ostruct"
require "logger"
require "ruby-kafka"
require "datadog/tracing/contrib/kafka/integration"
require "datadog/tracing/contrib/kafka/instrumentation/producer"
require "datadog/tracing/contrib/kafka/instrumentation/consumer"

RSpec.describe "Kafka Data Streams instrumentation" do
  let(:configuration_options) { {} }

  before do
    Datadog.configure do |c|
      c.tracing.instrument :kafka, configuration_options
      c.data_streams.enabled = true
    end
  end

  around do |example|
    # Reset before and after each example; don't allow global state to linger.
    Datadog.registry[:kafka].reset_configuration!
    example.run
    Datadog.registry[:kafka].reset_configuration!
  end

  # Accepts the arguments of Kafka::Producer#produce and records each message.
  let(:test_producer_class) do
    Class.new do
      attr_reader :produced_messages

      def initialize
        @produced_messages = []
      end

      def produce(value, topic:, key: nil, headers: {}, partition: nil, partition_key: nil, create_time: nil)
        @produced_messages << {
          value: value,
          key: key,
          headers: headers,
          topic: topic,
          partition: partition,
          partition_key: partition_key,
          create_time: create_time,
        }
        nil
      end

      prepend Datadog::Tracing::Contrib::Kafka::Instrumentation::Producer
    end
  end

  let(:producer) { test_producer_class.new }

  describe "pathway context" do
    before do
      skip_if_libdatadog_not_supported
    end

    it "automatically injects pathway context when producing messages" do
      producer.produce("test_value", topic: "test_topic")

      encoded_ctx = producer.produced_messages.last[:headers]["dd-pathway-ctx-base64"]
      expect(encoded_ctx).to be_a(String)
      expect(encoded_ctx).not_to be_empty

      # Decode and verify it's a valid pathway context
      decoded_ctx = Datadog::DataStreams::PathwayContext.decode_b64(encoded_ctx)
      expect(decoded_ctx).to be_a(Datadog::DataStreams::PathwayContext)
      expect(decoded_ctx.hash).to be > 0 # Should have a deterministic hash
      expect(decoded_ctx.pathway_start).not_to be_nil
      expect(decoded_ctx.pathway_start).to be_within(5).of(Time.now) # Should be recent
      expect(decoded_ctx.current_edge_start).not_to be_nil
      expect(decoded_ctx.current_edge_start).to be_within(5).of(Time.now) # Should be recent
    end

    context "with frozen caller headers" do
      it "injects pathway context into a copy of the headers" do
        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"}.freeze)

        headers = producer.produced_messages.last[:headers]
        expect(headers).to include("custom" => "value")
        expect(headers["dd-pathway-ctx-base64"]).to be_a(String)
      end
    end

    context "with a consume checkpoint between two produces" do
      let(:upstream_pathway_start) { Time.at(1_700_000_000) }
      let(:upstream_context) do
        Datadog::DataStreams::PathwayContext.new(
          hash_value: 12345,
          pathway_start: upstream_pathway_start,
          current_edge_start: upstream_pathway_start,
        ).encode_b64
      end

      it "injects the pathway context that is current when each message is produced" do
        producer.produce("first", topic: "test_topic")
        Datadog::DataStreams.set_consume_checkpoint(type: "kafka", source: "upstream_topic") { upstream_context }
        producer.produce("second", topic: "test_topic")

        first_context, second_context = producer.produced_messages.map do |message|
          Datadog::DataStreams::PathwayContext.decode_b64(message[:headers]["dd-pathway-ctx-base64"])
        end
        expect(first_context.pathway_start).not_to be_within(0.001).of(upstream_pathway_start)
        expect(second_context.pathway_start).to be_within(0.001).of(upstream_pathway_start)
      end
    end
  end

  describe "checkpointing" do
    before do
      skip_if_libdatadog_not_supported
    end

    let(:test_consumer_class) do
      Class.new do
        attr_accessor :test_message

        def each_message(**kwargs)
          # Yield the test message set by the test
          yield(@test_message) if @test_message && block_given?
        end

        prepend Datadog::Tracing::Contrib::Kafka::Instrumentation::Consumer
      end
    end

    let(:consumer) { test_consumer_class.new }

    it "automatically processes pathway context when consuming messages" do
      # Simulate a complete produce → consume flow to test auto-instrumentation
      processor = Datadog::DataStreams.send(:processor)

      # Step 1: Produce a message (instrumentation automatically adds pathway context)
      producer.produce("test", topic: "test_topic")

      # Capture the producer pathway context
      producer_ctx_b64 = producer.produced_messages.last[:headers]["dd-pathway-ctx-base64"]
      producer_ctx = Datadog::DataStreams::PathwayContext.decode_b64(producer_ctx_b64)

      # Step 2: Consume the message (instrumentation automatically processes pathway context)
      consumer_message = OpenStruct.new(
        topic: "test_topic",
        partition: 0,
        offset: 100,
        headers: {"dd-pathway-ctx-base64" => producer_ctx_b64},
      )

      # Set the message for the consumer to yield
      consumer.test_message = consumer_message

      # Process the message - instrumentation should automatically call set_consume_checkpoint
      consumer.each_message do |msg|
        # By the time this block runs, the instrumentation has already:
        # 1. Extracted the pathway context from message headers
        # 2. Called set_consume_checkpoint
        # 3. Updated the processor's internal pathway context

        # Verify the message still has the producer's pathway context in headers
        expect(msg.headers["dd-pathway-ctx-base64"]).to eq(producer_ctx_b64)
        expect(msg.topic).to eq("test_topic")

        # Verify the processor has updated its context after processing this message
        current_ctx = processor.pathway_context
        expect(current_ctx).to be_a(Datadog::DataStreams::PathwayContext)
        expect(current_ctx.hash).to be > 0
        expect(current_ctx.hash).not_to eq(producer_ctx.hash) # Consumer hash should differ (direction:in vs direction:out)
        expect(current_ctx.pathway_start).to be_within(0.001).of(producer_ctx.pathway_start) # Should preserve pathway start time (within 1ms due to serialization precision loss)
      end
    end
  end

  describe "when DSM is disabled" do
    before do
      Datadog.configure do |c|
        c.tracing.instrument :kafka
        c.data_streams.enabled = false
      end
    end

    let(:test_consumer_class) do
      Class.new do
        attr_accessor :test_message

        def each_message(**kwargs)
          yield(@test_message) if @test_message && block_given?
        end

        prepend Datadog::Tracing::Contrib::Kafka::Instrumentation::Consumer
      end
    end

    it "producer does not inject DSM headers when disabled" do
      producer.produce("test", topic: "test_topic")

      expect(producer.produced_messages.last[:headers]).not_to include("dd-pathway-ctx-base64")
    end

    it "consumer does not process DSM headers when disabled" do
      consumer = test_consumer_class.new
      message = OpenStruct.new(
        topic: "test_topic",
        partition: 0,
        offset: 100,
        headers: {"dd-pathway-ctx-base64" => "some-context"},
      )

      consumer.test_message = message

      # Should not raise error even though DSM is disabled
      expect {
        consumer.each_message { |msg| expect(msg).to eq(message) }
      }.not_to raise_error
    end
  end

  describe "consumer loop when DSM is toggled at runtime" do
    let(:test_consumer_class) do
      Class.new do
        attr_accessor :test_messages

        def each_message(**_kwargs)
          @test_messages.each { |message| yield(message) }
        end

        def each_batch(**_kwargs)
          @test_messages.each { |batch| yield(batch) }
        end

        prepend Datadog::Tracing::Contrib::Kafka::Instrumentation::Consumer
      end
    end

    let(:consumer) { test_consumer_class.new }
    let(:first) { OpenStruct.new(topic: "first_topic", headers: {}) }
    let(:second) { OpenStruct.new(topic: "second_topic", headers: {}) }

    before { consumer.test_messages = [first, second] }

    it "sets a checkpoint once DSM is enabled after each_message started" do
      allow(Datadog::DataStreams).to receive(:enabled?).and_return(false, true)
      allow(Datadog::DataStreams).to receive(:set_consume_checkpoint)

      yielded = []
      consumer.each_message { |msg| yielded << msg }

      expect(yielded).to eq([first, second])
      expect(Datadog::DataStreams).to have_received(:set_consume_checkpoint).once
      expect(Datadog::DataStreams).to have_received(:set_consume_checkpoint)
        .with(type: "kafka", source: "second_topic", auto_instrumentation: true)
    end

    it "sets a checkpoint once DSM is enabled after each_batch started" do
      allow(Datadog::DataStreams).to receive(:enabled?).and_return(false, true)
      allow(Datadog::DataStreams).to receive(:set_consume_checkpoint)

      consumer.each_batch { |_batch| }

      expect(Datadog::DataStreams).to have_received(:set_consume_checkpoint)
        .once.with(type: "kafka", source: "second_topic", auto_instrumentation: true)
    end

    it "sets no checkpoint while DSM stays disabled" do
      allow(Datadog::DataStreams).to receive(:enabled?).and_return(false)
      allow(Datadog::DataStreams).to receive(:set_consume_checkpoint)

      yielded = []
      consumer.each_message { |msg| yielded << msg }
      consumer.each_batch { |batch| yielded << batch }

      expect(yielded).to eq([first, second, first, second])
      expect(Datadog::DataStreams).not_to have_received(:set_consume_checkpoint)
    end
  end

  describe "producer whose checkpoints another integration sets" do
    before do
      skip_if_libdatadog_not_supported
    end

    let(:producer) do
      test_producer_class.new.extend(Datadog::Tracing::Contrib::Kafka::Instrumentation::Producer::ExternallyCheckpointed)
    end

    it "produces messages without setting checkpoints" do
      allow(Datadog::DataStreams).to receive(:set_produce_checkpoint)

      producer.produce("test", topic: "test_topic")

      expect(producer.produced_messages.length).to eq(1)
      expect(Datadog::DataStreams).not_to have_received(:set_produce_checkpoint)
    end
  end

  describe "consumer whose checkpoints another integration sets" do
    before do
      skip_if_libdatadog_not_supported
    end

    let(:test_consumer_class) do
      Class.new do
        attr_accessor :test_messages

        def each_message(**_kwargs)
          @test_messages.each { |message| yield(message) }
        end

        def each_batch(**_kwargs)
          @test_messages.each { |batch| yield(batch) }
        end

        prepend Datadog::Tracing::Contrib::Kafka::Instrumentation::Consumer
      end
    end

    let(:message) { OpenStruct.new(topic: "test_topic", headers: {}) }

    let(:consumer) do
      consumer = test_consumer_class.new
      consumer.test_messages = [message]
      consumer.extend(Datadog::Tracing::Contrib::Kafka::Instrumentation::Consumer::ExternallyCheckpointed)
    end

    it "yields messages and batches without setting checkpoints" do
      allow(Datadog::DataStreams).to receive(:set_consume_checkpoint)

      yielded = []
      consumer.each_message { |msg| yielded << msg }
      consumer.each_batch { |batch| yielded << batch }

      expect(yielded).to eq([message, message])
      expect(Datadog::DataStreams).not_to have_received(:set_consume_checkpoint)
    end
  end

  # Regression: on Ruby 2.5 and Ruby 2.6 an empty `**kwargs` forwarded through `super`
  # becomes a positional hash and raises ArgumentError; the produce wrapper always forwards `topic:`.
  describe "argument forwarding to wrapped ruby-kafka methods" do
    before do
      Datadog.configure do |c|
        c.tracing.instrument :kafka
        c.data_streams.enabled = false
      end
    end

    describe "Kafka::AsyncProducer" do
      let(:worker_events) { Queue.new }
      let(:sync_producer_class) do
        Class.new do
          attr_writer :worker_events

          def produce(_value, **_options)
          end

          def buffer_size
            0
          end

          def deliver_messages
            @worker_events << :delivered
          end

          def shutdown
          end

          prepend Datadog::Tracing::Contrib::Kafka::Instrumentation::Producer
        end
      end
      let(:sync_producer) do
        producer = sync_producer_class.new
        producer.worker_events = worker_events
        producer
      end
      let(:kafka_logger) { Logger.new(File::NULL) }
      let(:async_producer) do
        Kafka::AsyncProducer.new(
          sync_producer: sync_producer,
          max_queue_size: 2,
          delivery_threshold: 1,
          instrumenter: Kafka::Instrumenter.new(client_id: "buffer-overflow-reproducer"),
          logger: kafka_logger,
        )
      end

      before do
        buffer_size = 0
        allow(sync_producer).to receive(:produce) { buffer_size += 1 }
        allow(sync_producer).to receive(:buffer_size) { buffer_size }
        allow(sync_producer).to receive(:shutdown) do
          # Simulate producers continuing to enqueue after the delivery worker crashes.

          3.times { |index| async_producer.produce("queued-#{index}", topic: "reproducer") }
        rescue Kafka::BufferOverflow => e
          worker_events << e
        end
      end

      after do
        allow(sync_producer).to receive(:shutdown)
        begin
          async_producer.shutdown
        ensure
          kafka_logger.close
        end
      end

      it "keeps the queue draining" do
        async_producer.produce("first", topic: "reproducer")
        worker_event = worker_events.pop
        raise worker_event if worker_event.is_a?(Kafka::BufferOverflow)

        expect(worker_event).to eq(:delivered)
      end
    end

    it "passes every produce argument through" do
      create_time = Time.at(0)
      producer.produce(
        "value",
        key: "key",
        topic: "topic",
        partition: 1,
        partition_key: "partition-key",
        create_time: create_time,
      )

      expect(producer.produced_messages).to eq(
        [
          {
            value: "value",
            key: "key",
            headers: {},
            topic: "topic",
            partition: 1,
            partition_key: "partition-key",
            create_time: create_time,
          },
        ],
      )
    end
  end
end

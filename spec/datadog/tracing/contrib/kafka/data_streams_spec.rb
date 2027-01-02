# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"
require "datadog/core"
require "datadog/core/ddsketch"
require "ostruct"
require "logger"
require "ruby-kafka"
require "active_support"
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

  # Builds a ruby-kafka producer, which buffers produced messages without
  # connecting to a broker, and exposes the messages it buffers. Deliveries
  # make a single attempt, since no broker accepts them.
  shared_context "with a ruby-kafka producer" do
    let(:kafka_logger) { Logger.new(File::NULL) }
    let(:producer_interceptors) { [] }
    let(:max_buffer_size) { 1000 }
    let(:pending_message_queues) { [] }
    let(:producer) do
      Kafka.new(["localhost:9092"], client_id: "data-streams-spec", logger: kafka_logger)
        .producer(max_buffer_size: max_buffer_size, max_retries: 0, interceptors: producer_interceptors)
    end

    def buffered_messages
      pending_message_queues.flat_map { |queue| queue.each.to_a }
    end

    before do
      allow(Kafka::PendingMessageQueue).to receive(:new).and_wrap_original do |original|
        original.call.tap { |queue| pending_message_queues << queue }
      end
    end

    after do
      producer.shutdown
      kafka_logger.close
    end
  end

  describe "producing a message" do
    include_context "with a ruby-kafka producer"

    def intercepted_message(message, message_class: Kafka::PendingMessage, **replaced_attributes)
      attributes = {
        value: message.value,
        key: message.key,
        headers: message.headers,
        topic: message.topic,
        partition: message.partition,
        partition_key: message.partition_key,
        create_time: message.create_time,
      }
      message_class.new(**attributes.merge(replaced_attributes))
    end

    before do
      skip_if_libdatadog_not_supported
    end

    it "buffers the message with pathway context in its headers" do
      producer.produce("test_value", topic: "test_topic")

      encoded_ctx = buffered_messages.last.headers["dd-pathway-ctx-base64"]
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

    it "buffers a copy that Marshal serializes with its pathway context" do
      producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

      buffered_message = buffered_messages.last
      restored_message = Marshal.load(Marshal.dump(buffered_message))
      expect(restored_message).to eq(buffered_message)
      expect(restored_message.headers)
        .to include("custom" => "value", "dd-pathway-ctx-base64" => a_kind_of(String))
    end

    context "with frozen caller headers" do
      it "buffers a copy of the headers with pathway context" do
        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"}.freeze)

        headers = buffered_messages.last.headers
        expect(headers).to include("custom" => "value")
        expect(headers["dd-pathway-ctx-base64"]).to be_a(String)
      end
    end

    context "with caller headers that cannot be copied" do
      let(:caller_headers) do
        Class.new(Hash) do
          def dup
            raise TypeError, "can't dup"
          end
        end.new
      end

      it "buffers the message with the caller's headers" do
        producer.produce("test_value", topic: "test_topic", headers: caller_headers)

        expect(buffered_messages.last.headers).to be(caller_headers)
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

      it "buffers each message with the pathway context that is current when it is produced" do
        producer.produce("first", topic: "test_topic")
        Datadog::DataStreams.set_consume_checkpoint(type: "kafka", source: "upstream_topic") { upstream_context }
        producer.produce("second", topic: "test_topic")

        first_context, second_context = buffered_messages.map do |message|
          Datadog::DataStreams::PathwayContext.decode_b64(message.headers["dd-pathway-ctx-base64"])
        end
        expect(first_context.pathway_start).not_to be_within(0.001).of(upstream_pathway_start)
        expect(second_context.pathway_start).to be_within(0.001).of(upstream_pathway_start)
      end
    end

    [
      Datadog::Tracing::Contrib::Kafka::Ext::SPAN_PROCESS_MESSAGE,
      Datadog::Tracing::Contrib::Kafka::Ext::SPAN_PROCESS_BATCH,
    ].each do |processing_span_name|
      context "inside a #{processing_span_name} span tagged by a consume checkpoint" do
        it "keeps the span's consume pathway tag" do
          Datadog::Tracing.trace(processing_span_name) do |span|
            Datadog::DataStreams.set_consume_checkpoint(type: "kafka", source: "upstream_topic")
            consume_pathway_tag = span.get_tag("pathway.hash")

            producer.produce("test_value", topic: "test_topic")

            expect(span.get_tag("pathway.hash")).to eq(consume_pathway_tag)
          end
        end
      end
    end

    context "inside a span other than the ruby-kafka processing spans" do
      it "tags the span with the pathway of the produce checkpoint" do
        Datadog::Tracing.trace("web.request") do |span|
          Datadog::DataStreams.set_consume_checkpoint(type: "kafka", source: "upstream_topic")
          consume_pathway_tag = span.get_tag("pathway.hash")

          producer.produce("test_value", topic: "test_topic")

          expect(span.get_tag("pathway.hash")).not_to eq(consume_pathway_tag)
        end
      end
    end

    context "when the producer buffer is full" do
      let(:max_buffer_size) { 1 }

      it "sets a checkpoint only for the buffered message" do
        allow(Datadog::DataStreams).to receive(:set_produce_checkpoint).and_call_original

        producer.produce("first", topic: "test_topic")
        expect { producer.produce("second", topic: "test_topic") }.to raise_error(Kafka::BufferOverflow)

        expect(Datadog::DataStreams).to have_received(:set_produce_checkpoint).once
      end
    end

    context "with a producer interceptor that replaces the topic and the headers" do
      let(:producer_interceptors) do
        [->(message) { intercepted_message(message, headers: {"intercepted" => "true"}, topic: "intercepted_topic") }]
      end

      it "checkpoints the intercepted topic and buffers pathway context in the intercepted headers" do
        allow(Datadog::DataStreams).to receive(:set_produce_checkpoint).and_call_original

        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

        expect(Datadog::DataStreams).to have_received(:set_produce_checkpoint)
          .with(type: "kafka", destination: "intercepted_topic", auto_instrumentation: true)
        expect(buffered_messages.last.headers)
          .to include("intercepted" => "true", "dd-pathway-ctx-base64" => a_kind_of(String))
      end
    end

    context "with a producer interceptor that returns a Kafka::PendingMessage subclass instance" do
      let(:routed_message_class) do
        Class.new(Kafka::PendingMessage) do
          attr_accessor :routing_key
        end
      end
      let(:producer_interceptors) do
        [
          lambda do |message|
            intercepted_message(message, message_class: routed_message_class).tap do |routed_message|
              routed_message.routing_key = "routing-key"
            end
          end,
        ]
      end

      it "buffers a copy that keeps the class and state of the intercepted message" do
        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

        buffered_message = buffered_messages.last
        expect(buffered_message).to be_an_instance_of(routed_message_class)
        expect(buffered_message.routing_key).to eq("routing-key")
        expect(buffered_message.headers)
          .to include("custom" => "value", "dd-pathway-ctx-base64" => a_kind_of(String))
      end
    end

    context "with a producer interceptor that extends the intercepted message with a routing module" do
      let(:routing_module) do
        Module.new do
          def partition_key
            "module-partition-key"
          end

          def routing_key
            "routing-key"
          end
        end
      end
      let(:producer_interceptors) do
        [->(message) { intercepted_message(message, message_class: intercepted_message_class).extend(routing_module) }]
      end

      {
        "a Kafka::PendingMessage" => -> { Kafka::PendingMessage },
        "a Kafka::PendingMessage subclass instance" => -> { Class.new(Kafka::PendingMessage) },
      }.each do |message_description, build_message_class|
        context "when the intercepted message is #{message_description}" do
          let(:intercepted_message_class) { build_message_class.call }

          it "buffers a copy that keeps the class and the routing module methods of the intercepted message" do
            producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

            buffered_message = buffered_messages.last
            expect(buffered_message).to be_an_instance_of(intercepted_message_class)
            expect(buffered_message.partition_key).to eq("module-partition-key")
            expect(buffered_message.routing_key).to eq("routing-key")
            expect(buffered_message.headers)
              .to include("custom" => "value", "dd-pathway-ctx-base64" => a_kind_of(String))
          end
        end
      end
    end

    context "with a producer interceptor that returns a frozen message" do
      let(:producer_interceptors) { [->(message) { intercepted_message(message).freeze }] }

      it "buffers a clone with pathway context in its headers" do
        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

        expect(buffered_messages.last.headers)
          .to include("custom" => "value", "dd-pathway-ctx-base64" => a_kind_of(String))
      end
    end

    context "with a producer interceptor that returns a Kafka::PendingMessage subclass instance with a one-argument initialize_clone" do
      let(:cloneable_message_class) do
        Class.new(Kafka::PendingMessage) do
          attr_reader :cloned

          def initialize_clone(original)
            super
            @cloned = true
          end
        end
      end
      let(:producer_interceptors) do
        [->(message) { intercepted_message(message, message_class: cloneable_message_class) }]
      end

      it "buffers a clone with pathway context in its headers" do
        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

        buffered_message = buffered_messages.last
        expect(buffered_message.cloned).to be(true)
        expect(buffered_message.headers)
          .to include("custom" => "value", "dd-pathway-ctx-base64" => a_kind_of(String))
      end
    end

    context "with a producer interceptor that returns a message that cannot be cloned" do
      let(:uncloneable_message_class) do
        Class.new(Kafka::PendingMessage) do
          def initialize_clone(*)
            raise TypeError, "can't clone"
          end
        end
      end
      let(:producer_interceptors) do
        [->(message) { intercepted_message(message, message_class: uncloneable_message_class) }]
      end

      it "buffers the intercepted message without setting a checkpoint" do
        allow(Datadog::DataStreams).to receive(:set_produce_checkpoint).and_call_original
        allow(Datadog.logger).to receive(:debug)

        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

        buffered_message = buffered_messages.last
        expect(buffered_message).to be_an_instance_of(uncloneable_message_class)
        expect(buffered_message.headers).to eq("custom" => "value")
        expect(Datadog::DataStreams).not_to have_received(:set_produce_checkpoint)
        expect(Datadog.logger).to have_received(:debug).with("Error setting DSM checkpoint: TypeError: can't clone")
      end
    end

    context "with a producer interceptor that delivers the buffered messages when partition assignment fails" do
      let(:delivery_failures) { [] }
      let(:producer_interceptors) do
        [
          lambda do |message|
            if message.value == "second"
              begin
                producer.deliver_messages
              rescue Kafka::DeliveryFailed => e
                delivery_failures << e
              end
            end
            message
          end,
        ]
      end

      before do
        allow(Kafka::Cluster).to receive(:new).and_wrap_original do |original, **options|
          original.call(**options).tap do |cluster|
            allow(cluster).to receive(:add_target_topics)
            allow(cluster).to receive(:refresh_metadata_if_necessary!)
            allow(cluster).to receive(:partitions_for).and_raise(Kafka::LeaderNotAvailable)
          end
        end
      end

      it "keeps the requeued message and sets a checkpoint for the produced message" do
        producer.produce("first", topic: "test_topic")
        first_buffered_message = buffered_messages.last
        producer.produce("second", topic: "test_topic")

        expect(delivery_failures).to contain_exactly(a_kind_of(Kafka::DeliveryFailed))
        expect(buffered_messages.first).to be(first_buffered_message)
        expect(buffered_messages.last.value).to eq("second")
        expect(buffered_messages.last.headers["dd-pathway-ctx-base64"]).to be_a(String)
      end
    end

    context "with a producer interceptor that returns a message of a class with its own headers reader" do
      let(:struct_message_class) do
        Struct.new(:value, :key, :headers, :topic, :partition, :partition_key, :create_time, :bytesize, keyword_init: true)
      end
      let(:producer_interceptors) do
        [->(message) { intercepted_message(message, message_class: struct_message_class, bytesize: message.bytesize) }]
      end

      it "buffers a copy whose headers reader returns pathway context" do
        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

        buffered_message = buffered_messages.last
        expect(buffered_message).to be_an_instance_of(struct_message_class)
        expect(buffered_message.headers)
          .to include("custom" => "value", "dd-pathway-ctx-base64" => a_kind_of(String))
      end
    end

    context "with a producer interceptor that sets an attribute that the application added to Kafka::PendingMessage" do
      before do
        Kafka::PendingMessage.attr_accessor(:datadog_spec_routing_key)
      end

      after do
        Kafka::PendingMessage.remove_method(:datadog_spec_routing_key, :datadog_spec_routing_key=)
      end

      let(:producer_interceptors) do
        [->(message) { message.tap { |intercepted| intercepted.datadog_spec_routing_key = "routing-key" } }]
      end

      it "buffers a copy that keeps the attribute of the intercepted message" do
        producer.produce("test_value", topic: "test_topic", headers: {"custom" => "value"})

        buffered_message = buffered_messages.last
        expect(buffered_message.datadog_spec_routing_key).to eq("routing-key")
        expect(buffered_message.headers)
          .to include("custom" => "value", "dd-pathway-ctx-base64" => a_kind_of(String))
      end
    end
  end

  describe "writing to a pending message queue outside of a produce call" do
    let(:pending_message_queue) { Kafka::PendingMessageQueue.new }
    let(:message) do
      Kafka::PendingMessage.new(
        value: "test_value",
        key: nil,
        headers: {},
        topic: "test_topic",
        partition: nil,
        partition_key: nil,
        create_time: Time.at(0),
      )
    end

    it "writes the message without setting a checkpoint" do
      allow(Datadog::DataStreams).to receive(:set_produce_checkpoint)

      pending_message_queue.write(message)

      expect(pending_message_queue.each.to_a.first).to be(message)
      expect(Datadog::DataStreams).not_to have_received(:set_produce_checkpoint)
    end
  end

  describe "checkpointing" do
    include_context "with a ruby-kafka producer"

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
      producer_ctx_b64 = buffered_messages.last.headers["dd-pathway-ctx-base64"]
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

    context "with a ruby-kafka producer" do
      include_context "with a ruby-kafka producer"

      it "producer does not inject DSM headers when disabled" do
        producer.produce("test", topic: "test_topic")

        expect(buffered_messages.last.headers).not_to include("dd-pathway-ctx-base64")
      end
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
    include_context "with a ruby-kafka producer"

    before do
      skip_if_libdatadog_not_supported
      producer.extend(Datadog::Tracing::Contrib::Kafka::Instrumentation::Producer::ExternallyCheckpointed)
    end

    it "buffers messages without setting checkpoints" do
      allow(Datadog::DataStreams).to receive(:set_produce_checkpoint)

      producer.produce("test", topic: "test_topic")

      expect(buffered_messages.length).to eq(1)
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

    context "with a ruby-kafka producer" do
      include_context "with a ruby-kafka producer"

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

        buffered_attributes = buffered_messages.map do |message|
          [message.value, message.key, message.headers, message.topic, message.partition, message.partition_key, message.create_time]
        end
        expect(buffered_attributes).to eq([["value", "key", {}, "topic", 1, "partition-key", create_time]])
      end
    end
  end
end

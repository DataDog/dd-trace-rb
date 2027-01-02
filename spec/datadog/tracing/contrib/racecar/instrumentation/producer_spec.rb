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
require "datadog/tracing/contrib/racecar/instrumentation/producer"
require "datadog/tracing/contrib/kafka/instrumentation/producer"

RSpec.describe Datadog::Tracing::Contrib::Racecar::Instrumentation::Producer do
  let(:propagation_key) { Datadog::DataStreams::Processor::PROPAGATION_KEY }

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

  describe "producing a message from a consumer" do
    before do
      skip_if_libdatadog_not_supported
    end

    let(:consumer_class) do
      Class.new(::Racecar::Consumer) do
        def produce_test(headers: nil)
          captured = nil
          # Stub the internal producer so we capture what would be sent.
          producer = Object.new
          producer.define_singleton_method(:produce) do |**kwargs|
            captured = kwargs
            :handle
          end
          define_singleton_method(:captured) { captured }
          @producer = producer
          @delivery_handles = []
          @instrumenter = ::Racecar::NullInstrumenter

          send(:produce, "payload", topic: "out_topic", headers: headers)
        end
      end
    end

    it "injects pathway context into the message headers" do
      consumer = consumer_class.new
      consumer.produce_test

      headers = consumer.captured[:headers]
      expect(headers).to be_a(Hash)

      encoded_ctx = headers[propagation_key]
      expect(encoded_ctx).to be_a(String)
      expect(encoded_ctx).not_to be_empty

      decoded_ctx = Datadog::DataStreams::PathwayContext.decode_b64(encoded_ctx)
      expect(decoded_ctx).to be_a(Datadog::DataStreams::PathwayContext)
      expect(decoded_ctx.hash).to be > 0
    end

    it "preserves caller-provided headers" do
      consumer = consumer_class.new
      consumer.produce_test(headers: {"custom" => "value"})

      headers = consumer.captured[:headers]
      expect(headers["custom"]).to eq("value")
      expect(headers[propagation_key]).to be_a(String)
    end

    context "inside a span tagged by a consume checkpoint" do
      it "keeps the span's consume pathway tag" do
        Datadog::Tracing.trace("racecar.message") do |span|
          Datadog::DataStreams.set_consume_checkpoint(type: "kafka", source: "in_topic")
          consume_pathway_tag = span.get_tag("pathway.hash")

          consumer_class.new.produce_test

          expect(span.get_tag("pathway.hash")).to eq(consume_pathway_tag)
        end
      end
    end

    context "inside a span other than Racecar's processing spans" do
      it "tags the span with the latest produce checkpoint's pathway" do
        Datadog::Tracing.trace("web.request") do |span|
          described_class.inject_pathway_context("first_topic", nil)
          first_pathway_tag = span.get_tag("pathway.hash")

          described_class.inject_pathway_context("second_topic", nil)

          expect(span.get_tag("pathway.hash")).not_to eq(first_pathway_tag)
        end
      end
    end

    context "with caller-provided headers that cannot be copied" do
      let(:caller_headers) do
        Class.new(Hash) do
          def dup
            raise TypeError, "can't dup"
          end
        end.new
      end

      it "produces the message with the caller's headers" do
        consumer = consumer_class.new
        consumer.produce_test(headers: caller_headers)

        expect(consumer.captured[:headers]).to be(caller_headers)
      end
    end

    context "with frozen caller-provided headers" do
      it "injects pathway context into a copy of the headers" do
        consumer = consumer_class.new
        consumer.produce_test(headers: {"custom" => "value"}.freeze)

        headers = consumer.captured[:headers]
        expect(headers).to include("custom" => "value")
        expect(headers[propagation_key]).to be_a(String)
      end
    end

    context "when Data Streams Monitoring is disabled" do
      let(:data_streams_enabled) { false }

      context "without caller-provided headers" do
        it "produces the message with an empty headers hash" do
          consumer = consumer_class.new
          consumer.produce_test

          expect(consumer.captured[:headers]).to eq({})
        end
      end
    end
  end

  describe "producing a message from the standalone producer" do
    before do
      skip_if_libdatadog_not_supported
      # The standalone Racecar::Producer was introduced after the minimum
      # supported version, so it is not present in every tested version.
      skip("Racecar::Producer is not available in this version") unless defined?(::Racecar::Producer)
    end

    let(:producer_class) do
      Class.new(::Racecar::Producer) do
        def initialize
          @internal_producer = Object.new
          @delivery_handles = []
          @batching = false
          @instrumenter = ::Racecar::NullInstrumenter
          define_captured
        end

        def define_captured
          captured = nil
          @internal_producer.define_singleton_method(:produce) do |**kwargs|
            captured = kwargs
            :handle
          end
          define_singleton_method(:captured) { captured }
        end
      end
    end

    it "injects pathway context when producing asynchronously" do
      producer = producer_class.new
      producer.produce_async(value: "payload", topic: "out_topic")

      headers = producer.captured[:headers]
      expect(headers).to be_a(Hash)
      expect(headers[propagation_key]).to be_a(String)
    end
  end

  describe "producing from a Racecar 1.x consumer" do
    before do
      skip_if_libdatadog_not_supported
      allow(Datadog::DataStreams).to receive(:set_produce_checkpoint).and_call_original
    end

    # Stands in for the ruby-kafka producer, which queues produced messages until delivery.
    let(:kafka_producer_class) do
      Class.new do
        attr_reader :delivered

        def initialize
          @pending_message_queue = []
          @delivered = []
        end

        def produce(value, topic:, headers: {})
          @pending_message_queue << Struct.new(:value, :topic, :headers).new(value, topic, headers)
          nil
        end

        def deliver_messages
          @delivered.concat(@pending_message_queue)
          @pending_message_queue.clear
        end
      end
    end

    # Stands in for a Racecar 1.x consumer, which produces through the configured ruby-kafka producer.
    let(:legacy_consumer_class) do
      Class.new do
        def configure(producer:)
          @producer = producer
        end

        def produce_test(headers: {})
          produce("payload", topic: "out_topic", headers: headers)
        end

        protected

        def produce(value, **options)
          @producer.produce(value, **options)
        end

        prepend Datadog::Tracing::Contrib::Racecar::Instrumentation::Producer::LegacyConfiguration
      end
    end

    let(:kafka_producer) { kafka_producer_class.new }

    def produce_and_deliver(headers: {})
      consumer = legacy_consumer_class.new
      consumer.configure(producer: kafka_producer)
      consumer.produce_test(headers: headers)
      kafka_producer.deliver_messages
      kafka_producer.delivered.last.headers
    end

    it "injects pathway context into a copy of the message headers" do
      headers = produce_and_deliver(headers: {"custom" => "value"}.freeze)

      expect(headers).to include("custom" => "value")
      expect(headers[propagation_key]).to be_a(String)
    end

    it "sets one produce checkpoint per message" do
      produce_and_deliver

      expect(Datadog::DataStreams).to have_received(:set_produce_checkpoint).once
    end

    context "when the Kafka integration instruments the producer's class" do
      before { kafka_producer_class.prepend(Datadog::Tracing::Contrib::Kafka::Instrumentation::Producer) }

      it "sets one produce checkpoint per message" do
        produce_and_deliver

        expect(Datadog::DataStreams).to have_received(:set_produce_checkpoint).once
      end
    end

    context "when the Kafka integration instruments the producer's class after Racecar configured it" do
      it "sets one produce checkpoint per message" do
        consumer = legacy_consumer_class.new
        consumer.configure(producer: kafka_producer)
        kafka_producer_class.prepend(Datadog::Tracing::Contrib::Kafka::Instrumentation::Producer)
        consumer.produce_test
        kafka_producer.deliver_messages

        expect(Datadog::DataStreams).to have_received(:set_produce_checkpoint).once
      end
    end
  end
end

# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"
require "waterdrop"
require "datadog"

RSpec.describe "Waterdrop monitor" do
  before do
    Datadog.configure do |c|
      c.tracing.instrument :waterdrop, tracing_options
    end
  end

  around do |example|
    # Reset before and after each example; don't allow global state to linger.
    Datadog.registry[:waterdrop].reset_configuration!
    example.run
    Datadog.registry[:waterdrop].reset_configuration!
  end

  let(:producer) do
    WaterDrop::Producer.new do |config|
      # Dummy - doesn't try to connect to Kafka
      config.client_class = WaterDrop::Clients::Buffered
    end
  end

  let(:tracing_options) { {distributed_tracing: false} }

  describe "#produce_sync" do
    it "traces a producer job" do
      producer.produce_sync(topic: "some_topic", payload: "hello", partition: 1)

      expect(span.name).to eq("karafka.produce")
      expect(span.resource).to eq("waterdrop.produce_sync")
      expect(span.tags).to include(
        Datadog::Tracing::Contrib::WaterDrop::Ext::TAG_PRODUCER => producer.id,
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_MESSAGE_COUNT => 1,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_SYSTEM => Datadog::Tracing::Contrib::Karafka::Ext::TAG_SYSTEM,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_DESTINATION => "some_topic",
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_PARTITION => "1",
      )
    end
  end

  describe "#produce_async" do
    it "traces a producer job" do
      producer.produce_async(topic: "some_topic", payload: "hello", partition: 1)

      expect(span.name).to eq("karafka.produce")
      expect(span.resource).to eq("waterdrop.produce_async")
      expect(span.tags).to include(
        Datadog::Tracing::Contrib::WaterDrop::Ext::TAG_PRODUCER => producer.id,
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_MESSAGE_COUNT => 1,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_SYSTEM => Datadog::Tracing::Contrib::Karafka::Ext::TAG_SYSTEM,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_DESTINATION => "some_topic",
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_PARTITION => "1",
      )
    end
  end

  describe "#produce_many_sync" do
    it "traces a producer job" do
      messages = [
        {topic: "topic_name", payload: "foo", partition: 1},
        {topic: "topic_name", payload: "bar"},
        {topic: "other_topic", payload: "baz", partition: 0},
      ].shuffle
      producer.produce_many_sync(messages)

      expect(span.name).to eq("karafka.produce")
      expect(span.resource).to eq("waterdrop.produce_many_sync")
      expect(span.tags).to include(
        Datadog::Tracing::Contrib::WaterDrop::Ext::TAG_PRODUCER => producer.id,
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_MESSAGE_COUNT => 3,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_SYSTEM => Datadog::Tracing::Contrib::Karafka::Ext::TAG_SYSTEM,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_DESTINATION => "other_topic,topic_name",
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_PARTITION => "0,1",
      )
    end
  end

  describe "#produce_many_async" do
    it "traces a producer job" do
      messages = [
        {topic: "topic_name", payload: "foo", partition: 1},
        {topic: "topic_name", payload: "bar"},
        {topic: "other_topic", payload: "baz", partition: 0},
      ].shuffle
      producer.produce_many_async(messages)

      expect(span.name).to eq("karafka.produce")
      expect(span.resource).to eq("waterdrop.produce_many_async")
      expect(span.tags).to include(
        Datadog::Tracing::Contrib::WaterDrop::Ext::TAG_PRODUCER => producer.id,
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_MESSAGE_COUNT => 3,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_SYSTEM => Datadog::Tracing::Contrib::Karafka::Ext::TAG_SYSTEM,
        Datadog::Tracing::Contrib::Ext::Messaging::TAG_DESTINATION => "other_topic,topic_name",
        Datadog::Tracing::Contrib::Karafka::Ext::TAG_PARTITION => "0,1",
      )
    end
  end

  describe "span kind and bootstrap servers" do
    it "sets span.kind to producer" do
      producer.produce_sync(topic: "some_topic", payload: "hello")

      expect(span.get_tag("span.kind")).to eq("producer")
    end

    context "when the producer has no bootstrap.servers configured" do
      it "does not set the bootstrap servers tag" do
        producer.produce_sync(topic: "some_topic", payload: "hello")

        expect(span.get_tag("messaging.kafka.bootstrap.servers")).to be_nil
      end
    end

    context "when the producer has bootstrap.servers configured" do
      let(:producer) do
        WaterDrop::Producer.new do |config|
          config.client_class = WaterDrop::Clients::Buffered
          config.kafka = {"bootstrap.servers": "kafka-1:9092,kafka-2:9092"}
        end
      end

      it "sets the bootstrap servers tag" do
        producer.produce_sync(topic: "some_topic", payload: "hello")

        expect(span.get_tag("messaging.kafka.bootstrap.servers")).to eq("kafka-1:9092,kafka-2:9092")
      end
    end
  end

  context "when tracing is disabled for the integration" do
    let(:tracing_options) { {enabled: false} }

    it "produces the message without creating spans" do
      producer.produce_sync(topic: "some_topic", payload: "hello")

      expect(producer.client.messages).to contain_exactly(include(topic: "some_topic", payload: "hello"))
      expect(spans).to be_empty
    end
  end

  context "when tracing is disabled for a topic" do
    before do
      Datadog.configure do |c|
        c.tracing.instrument :waterdrop, describes: /special_/, enabled: false
      end
    end

    context "when producing a message to that topic" do
      it "produces the message without creating spans" do
        producer.produce_sync(topic: "special_topic", payload: "hello")

        expect(producer.client.messages).to contain_exactly(include(topic: "special_topic", payload: "hello"))
        expect(spans).to be_empty
      end
    end

    context "when producing messages only to topics with tracing disabled" do
      it "produces the messages without creating spans" do
        producer.produce_many_sync([
          {topic: "special_topic", payload: "foo"},
          {topic: "special_other_topic", payload: "bar"},
        ])

        expect(producer.client.messages.size).to eq(2)
        expect(spans).to be_empty
      end
    end

    context "when tracing is disabled for the topic named default" do
      before do
        Datadog.configure do |c|
          c.tracing.instrument :waterdrop, describes: "default", enabled: false
        end
      end

      it "produces a message to the symbol topic :default without creating spans" do
        producer.produce_sync(topic: :default, payload: "hello")

        expect(producer.client.messages).to contain_exactly(include(topic: "default", payload: "hello"))
        expect(spans).to be_empty
      end
    end

    context "when producing messages to that topic and to a topic with tracing enabled" do
      it "traces the producer job for all messages" do
        producer.produce_many_sync([
          {topic: "special_topic", payload: "foo"},
          {topic: "other_topic", payload: "bar"},
        ])

        expect(span.tags).to include(
          Datadog::Tracing::Contrib::Karafka::Ext::TAG_MESSAGE_COUNT => 2,
          Datadog::Tracing::Contrib::Ext::Messaging::TAG_DESTINATION => "other_topic,special_topic",
        )
      end
    end
  end

  context "when tracing is disabled for a topic by a Proc matcher" do
    before do
      Datadog.configure do |c|
        c.tracing.instrument :waterdrop, describes: ->(topic) { topic == "orders" }, enabled: false
      end
    end

    it "produces a message to the symbol topic with that name without creating spans" do
      producer.produce_sync(topic: :orders, payload: "hello")

      expect(producer.client.messages).to contain_exactly(include(topic: "orders", payload: "hello"))
      expect(spans).to be_empty
    end
  end
end

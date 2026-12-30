# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"
require "waterdrop"
require "datadog"

RSpec.describe "Waterdrop patcher" do
  before do
    Datadog.configure do |c|
      c.tracing.instrument :waterdrop
    end
  end

  around do |example|
    # Reset before and after each example; don't allow global state to linger.
    Datadog.registry[:waterdrop].reset_configuration!
    example.run
    Datadog.registry[:waterdrop].reset_configuration!
  end

  describe "patch" do
    it "patches the producer class and adds our middleware to the instance" do
      producer = WaterDrop::Producer.new do |config|
        config.client_class = WaterDrop::Clients::Buffered # Dummy - doesn't try to connect to Kafka
      end

      expect(producer.class).to be < Datadog::Tracing::Contrib::WaterDrop::Producer

      expect(producer.middleware.instance_variable_get(:@steps)).to eq(
        [
          Datadog::Tracing::Contrib::WaterDrop::Middleware,
        ],
      )
    end

    context "when other middleware is present on the producer" do
      let(:dummy_middleware) { ->(message) { message } }
      let(:producer) do
        WaterDrop::Producer.new do |config|
          config.client_class = WaterDrop::Clients::Buffered # Dummy - doesn't try to connect to Kafka
          config.middleware.append(dummy_middleware)
        end
      end

      it "appends our middleware after existing ones" do
        expect(producer.middleware.instance_variable_get(:@steps)).to eq(
          [
            dummy_middleware,
            Datadog::Tracing::Contrib::WaterDrop::Middleware,
          ],
        )
      end
    end

    context "when our middleware is already present" do
      let(:producer) do
        WaterDrop::Producer.new do |config|
          config.client_class = WaterDrop::Clients::Buffered # Dummy - doesn't try to connect to Kafka
          config.middleware.append(Datadog::Tracing::Contrib::WaterDrop::Middleware)
        end
      end

      it "does not append it again" do
        expect(producer.middleware.instance_variable_get(:@steps)).to eq(
          [
            Datadog::Tracing::Contrib::WaterDrop::Middleware,
          ],
        )
      end
    end

    context "when DataStreams is enabled" do
      before do
        allow(Datadog::DataStreams).to receive(:enabled?).and_return(true)
      end

      it "patches without errors" do
        expect do
          WaterDrop::Producer.new do |config|
            config.client_class = WaterDrop::Clients::Buffered
          end
        end.not_to raise_error
      end
    end

    context "when DataStreams is disabled" do
      it "does not track acknowledged messages" do
        allow(Datadog::DataStreams).to receive(:enabled?).and_return(false)
        producer = WaterDrop::Producer.new do |config|
          config.client_class = WaterDrop::Clients::Buffered
        end
        expect(Datadog::DataStreams).not_to receive(:track_kafka_produce)

        producer.monitor.instrument(
          "message.acknowledged",
          producer_id: producer.id, topic: "orders", partition: 1, offset: 7,
        )
      end
    end

    context "when DataStreams is enabled after the producer was configured" do
      let(:producer) do
        WaterDrop::Producer.new do |config|
          config.client_class = WaterDrop::Clients::Buffered
        end
      end

      it "tracks acknowledged messages" do
        allow(Datadog::DataStreams).to receive(:enabled?).and_return(false)
        producer

        allow(Datadog::DataStreams).to receive(:enabled?).and_return(true)
        expect(Datadog::DataStreams).to receive(:track_kafka_produce).with("orders", 1, 7)

        producer.monitor.instrument(
          "message.acknowledged",
          producer_id: producer.id, topic: "orders", partition: 1, offset: 7,
        )
      end
    end

    context "when DataStreams is enabled and tracing is disabled for the acknowledged message's topic" do
      before do
        Datadog.configure do |c|
          c.tracing.instrument :waterdrop, describes: /disabled_/, enabled: false
        end
      end

      it "does not track the acknowledged message" do
        allow(Datadog::DataStreams).to receive(:enabled?).and_return(true)
        allow(Datadog::DataStreams).to receive(:track_kafka_produce)
        producer = WaterDrop::Producer.new do |config|
          config.client_class = WaterDrop::Clients::Buffered
        end

        producer.monitor.instrument(
          "message.acknowledged",
          producer_id: producer.id, topic: "disabled_topic", partition: 1, offset: 7,
        )

        expect(Datadog::DataStreams).not_to have_received(:track_kafka_produce)
      end
    end

    context "when tracking an acknowledged message raises" do
      it "does not propagate the error" do
        allow(Datadog::DataStreams).to receive(:enabled?).and_return(true)
        allow(Datadog::DataStreams).to receive(:track_kafka_produce).and_raise("boom")
        producer = WaterDrop::Producer.new do |config|
          config.client_class = WaterDrop::Clients::Buffered
        end

        expect do
          producer.monitor.instrument(
            "message.acknowledged",
            producer_id: producer.id, topic: "orders", partition: 1, offset: 7,
          )
        end.not_to raise_error
        expect(Datadog::DataStreams).to have_received(:track_kafka_produce)
      end
    end
  end
end

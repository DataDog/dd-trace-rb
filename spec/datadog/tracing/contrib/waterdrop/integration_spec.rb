require "datadog/tracing/contrib/support/spec_helper"

require "datadog/tracing/contrib/waterdrop/integration"
require "datadog/tracing/contrib/karafka/integration"

RSpec.describe Datadog::Tracing::Contrib::WaterDrop::Integration do
  subject(:integration) { described_class.new(:waterdrop) }

  let(:karafka_integration) { Datadog::Tracing::Contrib::Karafka::Integration.new(:karafka) }

  before do
    integration.configure(/^orders-/, service_name: "waterdrop-orders")
    karafka_integration.configure("orders-priority", service_name: "karafka-orders-priority")
    karafka_integration.configure("payments", service_name: "karafka-payments")
  end

  def disable_waterdrop_tracing_with_default_precedence
    integration.default_configuration.set_option(
      :enabled,
      false,
      precedence: Datadog::Core::Configuration::Option::Precedence::DEFAULT,
    )
  end

  describe "#topic_configuration" do
    context "with a WaterDrop topic configuration for the topic named default" do
      before { integration.configure("default", service_name: "waterdrop-default-topic") }

      it "resolves the symbol topic :default to that topic configuration" do
        expect(integration.topic_configuration(:default).service_name).to eq("waterdrop-default-topic")
      end
    end

    context "with a WaterDrop topic configuration whose Proc matcher matches a topic name" do
      before { integration.configure(->(topic) { topic == "payments" }, service_name: "waterdrop-payments") }

      it "resolves the symbol topic with that name to that topic configuration" do
        expect(integration.topic_configuration(:payments).service_name).to eq("waterdrop-payments")
      end
    end
  end

  describe "#resolve" do
    context "without inherited topic configurations" do
      it "resolves a topic that a WaterDrop topic configuration matches to that configuration" do
        expect(integration.resolve("orders-priority").service_name).to eq("waterdrop-orders")
      end

      it "resolves a topic that no WaterDrop topic configuration matches to the default configuration" do
        expect(integration.resolve("payments")).to be(integration.default_configuration)
      end

      context "with a WaterDrop topic configuration whose Proc matcher matches a topic name" do
        before { integration.configure(->(topic) { topic == "payments" }, service_name: "waterdrop-payments") }

        it "resolves the symbol topic with that name to that topic configuration" do
          expect(integration.resolve(:payments).service_name).to eq("waterdrop-payments")
        end
      end
    end

    context "with topic configurations inherited from another integration" do
      before { integration.inherit_topic_configurations(karafka_integration) }

      it "resolves a topic that both integrations match to the WaterDrop topic configuration" do
        expect(integration.resolve("orders-priority").service_name).to eq("waterdrop-orders")
      end

      it "resolves a topic that only the other integration matches to the inherited topic configuration" do
        expect(integration.resolve("payments").service_name).to eq("karafka-payments")
      end

      it "resolves a topic that neither integration matches to the WaterDrop default configuration" do
        expect(integration.resolve("shipments")).to be(integration.default_configuration)
      end

      context "when the inherited topic configuration changes afterwards" do
        it "resolves the topic to the changed inherited configuration" do
          karafka_integration.configure("payments", service_name: "karafka-payments-changed")

          expect(integration.resolve("payments").service_name).to eq("karafka-payments-changed")
        end
      end

      context "when an option is set on the configuration that a topic resolves to through inheritance" do
        before { integration.resolve("payments").service_name = "waterdrop-payments" }

        it "resolves the topic to the set value" do
          expect(integration.resolve("payments").service_name).to eq("waterdrop-payments")
        end

        it "leaves the inherited topic configuration unchanged" do
          expect(karafka_integration.resolve("payments").service_name).to eq("karafka-payments")
        end
      end

      context "when WaterDrop tracing is disabled programmatically" do
        before { integration.configure(:default, enabled: false) }

        it "resolves a topic that only the other integration matches to the default configuration" do
          expect(integration.resolve("payments")).to be(integration.default_configuration)
        end
      end

      context "when WaterDrop tracing is disabled with the default precedence" do
        before { disable_waterdrop_tracing_with_default_precedence }

        it "resolves a topic that only the other integration matches to the inherited topic configuration" do
          expect(integration.resolve("payments").service_name).to eq("karafka-payments")
        end
      end

      context "when the WaterDrop configuration is reset" do
        it "resolves a topic that only the other integration matches to the default configuration" do
          integration.reset_configuration!

          expect(integration.resolve("payments")).to be(integration.default_configuration)
        end
      end
    end
  end

  describe "#disabled?" do
    subject(:disabled?) { integration.disabled? }

    context "when WaterDrop tracing is enabled" do
      it { is_expected.to be false }
    end

    context "when WaterDrop tracing is disabled programmatically" do
      before { integration.configure(:default, enabled: false) }

      it { is_expected.to be true }
    end

    context "when WaterDrop tracing is disabled with the default precedence" do
      before { disable_waterdrop_tracing_with_default_precedence }

      it { is_expected.to be false }
    end
  end
end

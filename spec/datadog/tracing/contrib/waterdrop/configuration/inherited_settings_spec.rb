require "datadog/tracing/contrib/waterdrop/configuration/inherited_settings"
require "datadog/tracing/contrib/karafka/configuration/settings"

RSpec.describe Datadog::Tracing::Contrib::WaterDrop::Configuration::InheritedSettings do
  subject(:settings) { described_class.new(inherited_settings) }

  let(:inherited_settings) { Datadog::Tracing::Contrib::Karafka::Configuration::Settings.new }

  describe "#get_option" do
    context "when only the inherited configuration sets the option" do
      before { inherited_settings.service_name = "karafka-orders" }

      it "returns the inherited value" do
        expect(settings[:service_name]).to eq("karafka-orders")
      end
    end

    context "when the inherited configuration sets the option with a higher precedence" do
      before do
        settings.set_option(
          :distributed_tracing,
          false,
          precedence: Datadog::Core::Configuration::Option::Precedence::ENVIRONMENT,
        )
        inherited_settings.distributed_tracing = true
      end

      it "returns the inherited value" do
        expect(settings[:distributed_tracing]).to be true
      end
    end

    context "when both settings set the option with the same precedence" do
      before do
        inherited_settings.service_name = "karafka-orders"
        settings.service_name = "waterdrop-orders"
      end

      it "returns the value set on these settings" do
        expect(settings[:service_name]).to eq("waterdrop-orders")
      end

      it "leaves the inherited value unchanged" do
        expect(inherited_settings[:service_name]).to eq("karafka-orders")
      end
    end

    context "when the inherited configuration does not define the option" do
      let(:inherited_settings) { Datadog::Tracing::Contrib::Configuration::Settings.new }

      it "returns the value of these settings" do
        expect(settings[:distributed_tracing]).to be false
      end
    end
  end
end

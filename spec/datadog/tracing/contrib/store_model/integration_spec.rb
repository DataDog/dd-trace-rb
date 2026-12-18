require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/store_model/integration"

RSpec.describe Datadog::Tracing::Contrib::StoreModel::Integration do
  let(:integration) { described_class.new(:store_model) }

  describe ".version" do
    subject(:version) { described_class.version }

    context 'when the "store_model" gem is loaded' do
      include_context "loaded gems", store_model: described_class::MINIMUM_VERSION
      it { is_expected.to be_a_kind_of(Gem::Version) }
    end

    context 'when "store_model" gem is not loaded' do
      include_context "loaded gems", store_model: nil
      it { is_expected.to be nil }
    end
  end

  describe ".loaded?" do
    subject(:loaded?) { described_class.loaded? }

    context "when StoreModel::Types::One is defined" do
      before { stub_const("StoreModel::Types::One", Class.new) }

      it { is_expected.to be true }
    end

    context "when StoreModel::Types::One is not defined" do
      before { hide_const("StoreModel::Types::One") }

      it { is_expected.to be false }
    end
  end

  describe ".compatible?" do
    subject(:compatible?) { described_class.compatible? }

    context 'when "store_model" gem is loaded with a version' do
      context "that is less than the minimum" do
        include_context "loaded gems", store_model: decrement_gem_version(described_class::MINIMUM_VERSION)
        it { is_expected.to be false }
      end

      context "that meets the minimum version" do
        include_context "loaded gems", store_model: described_class::MINIMUM_VERSION
        it { is_expected.to be true }
      end
    end

    context "when gem is not loaded" do
      include_context "loaded gems", store_model: nil
      it { is_expected.to be false }
    end
  end

  describe "#auto_instrument?" do
    subject(:auto_instrument?) { integration.auto_instrument? }

    it { is_expected.to be false }
  end

  describe "#default_configuration" do
    subject(:default_configuration) { integration.default_configuration }

    it { is_expected.to be_a_kind_of(Datadog::Tracing::Contrib::StoreModel::Configuration::Settings) }
  end

  describe "#patcher" do
    subject(:patcher) { integration.patcher }

    it { is_expected.to be Datadog::Tracing::Contrib::StoreModel::Patcher }
  end
end

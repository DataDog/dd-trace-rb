require "datadog/tracing/contrib/support/spec_helper"

require "datadog/tracing/contrib/karafka/integration"

RSpec.describe Datadog::Tracing::Contrib::Karafka::TopicNameMatching do
  subject(:integration) { Datadog::Tracing::Contrib::Karafka::Integration.new(:karafka) }

  describe "#described_configuration" do
    subject(:described_configuration) { integration.described_configuration(matcher) }

    before { integration.configure(/^orders-/, service_name: "orders") }

    context "with a String matcher of a topic that a broader matcher matches" do
      let(:matcher) { "orders-priority" }

      it { is_expected.to be(integration.configuration(/^orders-/)) }
    end

    context "with a Symbol matcher of a topic whose name a Proc matcher matches" do
      let(:matcher) { :payments }
      let(:payments_matcher) { ->(topic) { topic == "payments" } }

      before { integration.configure(payments_matcher, service_name: "payments") }

      it { is_expected.to be(integration.configuration(payments_matcher)) }
    end

    context "with a String matcher of a topic that no matcher matches" do
      let(:matcher) { "shipments" }

      it { is_expected.to be nil }
    end

    context "with a Regexp matcher that overlaps a broader matcher" do
      let(:matcher) { /^orders-priority/ }

      it { is_expected.to be nil }
    end

    context "with a Regexp matcher that has its own configuration" do
      let(:matcher) { /^orders-/ }

      it { is_expected.to be(integration.configuration(/^orders-/)) }
    end
  end
end

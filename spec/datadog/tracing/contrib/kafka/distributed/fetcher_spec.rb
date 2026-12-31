# frozen_string_literal: true

require "spec_helper"

require "datadog/tracing/contrib/kafka/distributed/fetcher"

RSpec.describe Datadog::Tracing::Contrib::Kafka::Distributed::Fetcher do
  subject(:fetcher) { described_class.new(headers) }

  let(:headers) { {} }

  describe "#[]" do
    subject(:get) { fetcher["header-name"] }

    context "without the header" do
      it { is_expected.to be_nil }
    end

    context "with a single header value" do
      let(:headers) { {"header-name" => "value"} }

      it { is_expected.to eq("value") }
    end

    context "with a repeated header" do
      let(:headers) { {"header-name" => %w[first last]} }

      it "returns the last value" do
        is_expected.to eq("last")
      end
    end
  end
end

# frozen_string_literal: true

RSpec.shared_examples "trace extraction from Kafka message headers" do
  describe "#extract" do
    context "with repeated Datadog trace headers" do
      let(:headers) do
        {
          "x-datadog-trace-id" => ["111", "222"],
          "x-datadog-parent-id" => ["333", "444"],
        }
      end

      it "continues the trace from the last value of each header" do
        digest = propagation.extract(headers)

        expect(digest.trace_id).to eq(222)
        expect(digest.span_id).to eq(444)
      end
    end
  end
end

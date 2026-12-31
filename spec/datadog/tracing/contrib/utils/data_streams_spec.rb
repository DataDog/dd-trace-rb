# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/utils/data_streams"

RSpec.describe Datadog::Tracing::Contrib::Utils::DataStreams do
  describe ".preserving_span_pathway_tag" do
    let(:pathway_tag_name) { Datadog::DataStreams::Processor::PATHWAY_HASH_TAG }
    let(:processing_span_names) { ["test.processing"] }

    context "when the active span is a processing span with a pathway tag" do
      it "restores the pathway tag that the block replaces" do
        Datadog::Tracing.trace("test.processing") do |span|
          span.set_tag(pathway_tag_name, "consume")

          described_class.preserving_span_pathway_tag(processing_span_names) do
            span.set_tag(pathway_tag_name, "produce")
          end

          expect(span.get_tag(pathway_tag_name)).to eq("consume")
        end
      end

      it "returns the value of the block" do
        Datadog::Tracing.trace("test.processing") do |span|
          span.set_tag(pathway_tag_name, "consume")

          expect(described_class.preserving_span_pathway_tag(processing_span_names) { :block_value })
            .to eq(:block_value)
        end
      end

      context "when the block raises" do
        it "restores the pathway tag and propagates the error" do
          Datadog::Tracing.trace("test.processing") do |span|
            span.set_tag(pathway_tag_name, "consume")

            expect do
              described_class.preserving_span_pathway_tag(processing_span_names) do
                span.set_tag(pathway_tag_name, "produce")
                raise ArgumentError, "block failed"
              end
            end.to raise_error(ArgumentError, "block failed")

            expect(span.get_tag(pathway_tag_name)).to eq("consume")
          end
        end
      end
    end

    context "when the active span is a processing span without a pathway tag" do
      it "keeps the pathway tag that the block sets" do
        Datadog::Tracing.trace("test.processing") do |span|
          described_class.preserving_span_pathway_tag(processing_span_names) do
            span.set_tag(pathway_tag_name, "produce")
          end

          expect(span.get_tag(pathway_tag_name)).to eq("produce")
        end
      end
    end

    context "when the active span is not a processing span" do
      it "keeps the pathway tag that the block sets" do
        Datadog::Tracing.trace("test.request") do |span|
          span.set_tag(pathway_tag_name, "consume")

          described_class.preserving_span_pathway_tag(processing_span_names) do
            span.set_tag(pathway_tag_name, "produce")
          end

          expect(span.get_tag(pathway_tag_name)).to eq("produce")
        end
      end
    end

    context "without an active span" do
      it "returns the value of the block" do
        expect(described_class.preserving_span_pathway_tag(processing_span_names) { :block_value })
          .to eq(:block_value)
      end
    end
  end
end

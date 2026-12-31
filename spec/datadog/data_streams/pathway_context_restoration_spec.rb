# frozen_string_literal: true

require "spec_helper"
require "datadog/data_streams"

RSpec.describe "Datadog::DataStreams pathway context restoration" do
  before do
    skip_if_libdatadog_not_supported
    Datadog.configure { |c| c.data_streams.enabled = true }
    Datadog::DataStreams.pathway_context = context_before_block
  end

  after { Datadog.shutdown! }

  let(:context_before_block) do
    Datadog::DataStreams::PathwayContext.new(
      hash_value: 12345,
      pathway_start: Time.at(1_700_000_000),
      current_edge_start: Time.at(1_700_000_000),
    )
  end

  def set_consume_checkpoint
    Datadog::DataStreams.set_consume_checkpoint(type: "kafka", source: "topic")
  end

  describe ".capture_pathway_context and .restore_pathway_context" do
    it "restores the captured pathway context" do
      captured = Datadog::DataStreams.capture_pathway_context
      set_consume_checkpoint

      expect(Datadog::DataStreams.restore_pathway_context(captured)).to be(true)
      expect(Datadog::DataStreams.pathway_context).to be(context_before_block)
    end

    context "with Data Streams Monitoring disabled" do
      it "captures nothing" do
        Datadog.configure { |c| c.data_streams.enabled = false }

        expect(Datadog::DataStreams.capture_pathway_context).to be_nil
      end
    end

    context "when the processor is replaced after the capture" do
      it "leaves the replacement processor's pathway context in place" do
        captured = Datadog::DataStreams.capture_pathway_context
        Datadog.configure { |c| c.data_streams.enabled = true }
        set_consume_checkpoint

        expect(Datadog::DataStreams.restore_pathway_context(captured)).to be(false)
        expect(Datadog::DataStreams.pathway_context).not_to be(context_before_block)
      end
    end
  end

  describe ".preserving_pathway_context" do
    context "with Data Streams Monitoring disabled" do
      it "returns the block's result" do
        Datadog.configure { |c| c.data_streams.enabled = false }

        expect(Datadog::DataStreams.preserving_pathway_context { :result }).to eq(:result)
      end
    end

    it "returns the block's result" do
      expect(Datadog::DataStreams.preserving_pathway_context { :result }).to eq(:result)
    end

    it "restores the pathway context active before the block" do
      Datadog::DataStreams.preserving_pathway_context { set_consume_checkpoint }

      expect(Datadog::DataStreams.pathway_context).to be(context_before_block)
    end

    context "when the block raises" do
      it "restores the pathway context active before the block" do
        expect do
          Datadog::DataStreams.preserving_pathway_context do
            set_consume_checkpoint
            raise "block failed"
          end
        end.to raise_error("block failed")

        expect(Datadog::DataStreams.pathway_context).to be(context_before_block)
      end
    end

    context "when the processor is replaced while the block runs" do
      it "leaves the replacement processor's pathway context in place" do
        Datadog::DataStreams.preserving_pathway_context do
          Datadog.configure { |c| c.data_streams.enabled = true }
          set_consume_checkpoint
        end

        expect(Datadog::DataStreams.pathway_context).not_to be(context_before_block)
      end
    end
  end
end

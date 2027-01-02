require "spec_helper"
require "datadog/core/buffer/shared_examples"

require "datadog/core/buffer/cruby"

RSpec.describe Datadog::Core::Buffer::CRuby do
  before { skip unless PlatformHelpers.mri? }

  describe "#replace!" do
    subject(:buffer) { described_class.new(1) }

    let(:stored_item) { Object.new }
    let(:incoming_item) { Object.new }

    it "returns the displaced item and retains the incoming item" do
      buffer.push(stored_item)

      expect(buffer.replace!(incoming_item)).to be(stored_item)
      expect(buffer.pop).to eq([incoming_item])
    end

    it "returns nil when the selected slot was drained" do
      buffer.push(stored_item)
      allow(buffer).to receive(:rand).with(1) do
        expect(buffer.pop).to eq([stored_item])
        0
      end

      expect(buffer.replace!(incoming_item)).to be_nil
      expect(buffer.pop).to eq([incoming_item])
    end
  end

  it_behaves_like "thread-safe buffer"
  it_behaves_like "performance"
end

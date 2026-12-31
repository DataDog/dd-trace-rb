require "datadog/di/spec_helper"
require "datadog/di"
require "datadog/di/reentrancy_guard"

RSpec.describe Datadog::DI do
  di_test

  describe ".with_reentrancy_guard" do
    subject(:with_reentrancy_guard) { described_class.with_reentrancy_guard(&block) }

    let(:guard_states_in_block) { [] }

    let(:block) do
      lambda do
        guard_states_in_block << described_class.in_probe?
        :block_value
      end
    end

    after { described_class.leave_probe }

    context "when the caller is outside the guard" do
      it "runs the block inside the guard" do
        with_reentrancy_guard

        expect(guard_states_in_block).to eq [true]
      end

      it "returns the value of the block" do
        is_expected.to eq :block_value
      end

      it "leaves the guard after the block" do
        expect { with_reentrancy_guard }.to_not change { described_class.in_probe? }.from(false)
      end

      context "when the block raises" do
        let(:block) { -> { raise "block failure" } }

        it "leaves the guard and propagates the exception" do
          expect { with_reentrancy_guard }.to raise_error(RuntimeError, "block failure")

          expect(described_class.in_probe?).to be false
        end
      end
    end

    context "when the caller is inside the guard" do
      before { described_class.enter_probe }

      it "keeps the guard entered after the block" do
        expect { with_reentrancy_guard }.to_not change { described_class.in_probe? }.from(true)
      end
    end

    context "when the libdatadog_api extension does not define DI.enter_probe" do
      before do
        described_class.singleton_class.alias_method(:enter_probe_defined_by_extension, :enter_probe)
        described_class.singleton_class.remove_method(:enter_probe)
      end

      after do
        described_class.singleton_class.alias_method(:enter_probe, :enter_probe_defined_by_extension)
        described_class.singleton_class.remove_method(:enter_probe_defined_by_extension)
      end

      it "runs the block outside the guard" do
        with_reentrancy_guard

        expect(guard_states_in_block).to eq [false]
      end

      it "returns the value of the block" do
        is_expected.to eq :block_value
      end
    end
  end
end

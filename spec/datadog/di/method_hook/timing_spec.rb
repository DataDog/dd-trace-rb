# frozen_string_literal: true

require "datadog/di/spec_helper"
require "datadog/di/method_hook"

RSpec.describe Datadog::DI::MethodHook::Timing do
  subject(:timing) { described_class.new }

  describe "#duration" do
    context "before the original method runs" do
      it "returns nil" do
        expect(timing.duration).to be nil
      end
    end

    context "after the original method returned" do
      it "returns the monotonic time between the start and the end of the method" do
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(10.0, 10.25)

        expect(timing.measure { :returned }).to eq :returned

        expect(timing.duration).to eq 0.25
      end
    end

    context "after the original method raised" do
      it "returns the monotonic time between the start and the raise" do
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(10.0, 10.5)

        expect do
          timing.measure { raise ArgumentError, "original method failure" }
        end.to raise_error(ArgumentError, "original method failure")

        expect(timing.duration).to eq 0.5
      end
    end
  end
end

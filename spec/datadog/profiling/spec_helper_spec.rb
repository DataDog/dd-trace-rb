require "datadog/profiling/spec_helper"

RSpec.describe ProfileHelpers do
  let(:helper) { Object.new.extend(described_class) }

  describe "#retry_until_garbage_collected" do
    context "when Ruby collects the objects that the block registers as garbage" do
      it "returns the result of the block" do
        result = helper.retry_until_garbage_collected do |register_garbage|
          register_garbage.call(Object.new)
          :block_result
        end

        expect(result).to be :block_result
      end
    end

    context "when the first attempt keeps a reference to the object that it registers as garbage" do
      it "calls the block again and returns the result of the attempt whose objects Ruby collected" do
        survivors = []
        attempts = 0

        result = helper.retry_until_garbage_collected do |register_garbage|
          attempts += 1
          object = Object.new
          survivors << object if attempts == 1
          register_garbage.call(object)
          attempts
        end

        expect(attempts).to be >= 2
        expect(result).to be attempts
      end
    end

    context "when every attempt keeps a reference to the object that it registers as garbage" do
      it "raises after 10 attempts" do
        survivors = []

        expect do
          helper.retry_until_garbage_collected do |register_garbage|
            object = Object.new
            survivors << object
            register_garbage.call(object)
            nil
          end
        end.to raise_error(RuntimeError, "Ruby's conservative GC kept an object alive in all 10 attempts")

        expect(survivors.size).to be 10
      end
    end
  end
end

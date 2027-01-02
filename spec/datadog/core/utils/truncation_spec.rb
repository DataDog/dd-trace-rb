# frozen_string_literal: true

require "datadog/core/utils/truncation"

RSpec.describe Datadog::Core::Utils::Truncation do
  describe ".truncate_in_middle" do
    subject(:truncated) do
      described_class.truncate_in_middle(string, 5, 5)
    end

    context "short string" do
      let(:string) { "hello" }

      it "returns the original string" do
        expect(truncated).to eq(string)
      end
    end

    context "long string" do
      let(:string) { "hello" * 3 }

      it "returns the truncated string" do
        expect(truncated).to eq("hello...hello")
      end
    end

    context "string of maximum untruncated length" do
      let(:string) { "helloXXXhello" }

      it "returns the original string" do
        expect(truncated).to eq("helloXXXhello")
      end
    end

    context "string of maximum untruncated length + 1 character" do
      let(:string) { "helloXXXYhello" }

      it "returns the truncated string" do
        expect(truncated).to eq("hello...hello")
      end
    end
  end

  describe ".truncate_error_value" do
    subject(:truncated) { described_class.truncate_error_value(string) }

    context "with a string of 2003 characters" do
      let(:string) { "a" * 1000 + "XXX" + "b" * 1000 }

      it "returns the original string" do
        expect(truncated).to eq(string)
      end
    end

    context "with a string of 2004 characters" do
      let(:string) { "a" * 1000 + "XXXY" + "b" * 1000 }

      it "returns the first and last 1000 characters joined by an ellipsis" do
        expect(truncated).to eq("a" * 1000 + "..." + "b" * 1000)
      end
    end
  end

  describe ".describe_exception" do
    subject(:description) { described_class.describe_exception(exception) }

    context "with a short message" do
      let(:exception) { ArgumentError.new("bad value") }

      it "returns the class and the message" do
        expect(description).to eq("ArgumentError: bad value")
      end
    end

    context "with a message longer than 2003 characters" do
      let(:exception) { ArgumentError.new("a" * 1000 + "x" * 5000 + "b" * 1000) }

      it "returns the class and the message truncated to its first and last 1000 characters" do
        expect(description).to eq("ArgumentError: " + "a" * 1000 + "..." + "b" * 1000)
      end
    end
  end

  describe ".describe_exception_with_backtrace" do
    subject(:description) { described_class.describe_exception_with_backtrace(exception) }

    let(:exception) do
      ArgumentError.new("bad value").tap { |error| error.set_backtrace(backtrace) }
    end

    context "with a short backtrace" do
      let(:backtrace) { ["first.rb:1", "second.rb:2"] }

      it "returns the class, the message and the backtrace lines" do
        expect(description).to eq("ArgumentError: bad value: first.rb:1\nsecond.rb:2")
      end
    end

    context "with a backtrace longer than 2003 characters" do
      let(:backtrace) { ["a" * 1000, "x" * 5000, "b" * 1000] }

      it "returns the backtrace truncated to its first and last 1000 characters" do
        expect(description).to eq("ArgumentError: bad value: " + "a" * 1000 + "..." + "b" * 1000)
      end
    end

    context "without a backtrace" do
      let(:exception) { ArgumentError.new("bad value") }

      it "returns the class and the message followed by an empty backtrace" do
        expect(description).to eq("ArgumentError: bad value: ")
      end
    end
  end
end

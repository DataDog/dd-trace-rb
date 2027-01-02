# frozen_string_literal: true

require "spec_helper"
require "datadog/core/utils/coercion"

RSpec.describe Datadog::Core::Utils::Coercion do
  describe ".integer" do
    context "with an Integer" do
      it { expect(described_class.integer(645)).to eq(645) }
    end

    context "with a base-10 integer String" do
      it { expect(described_class.integer("645")).to eq(645) }
    end

    context "with a negative integer String" do
      it { expect(described_class.integer("-5")).to eq(-5) }
    end

    context "with a non-numeric String" do
      it { expect(described_class.integer("abc")).to be_nil }
    end

    context "with a decimal String" do
      it { expect(described_class.integer("4.5")).to be_nil }
    end

    context "with a Float" do
      it { expect(described_class.integer(45.0)).to be_nil }
    end

    context "with a Symbol of base-10 digits" do
      it { expect(described_class.integer(:"645")).to be_nil }
    end

    context "with nil" do
      it { expect(described_class.integer(nil)).to be_nil }
    end

    context "with a Hash" do
      it { expect(described_class.integer({})).to be_nil }
    end

    context "with a boolean" do
      it { expect(described_class.integer(true)).to be_nil }
    end
  end
end

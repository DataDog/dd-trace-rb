# frozen_string_literal: true

require "spec_helper"
require "datadog/core/remote/configuration/json_coercion"

RSpec.describe Datadog::Core::Remote::Configuration::JSONCoercion do
  describe ".coerce_integer" do
    context "with an Integer" do
      it { expect(described_class.coerce_integer(645)).to eq(645) }
    end

    context "with a base-10 integer String" do
      it { expect(described_class.coerce_integer("645")).to eq(645) }
    end

    context "with a negative integer String" do
      it { expect(described_class.coerce_integer("-5")).to eq(-5) }
    end

    context "with a non-numeric String" do
      it { expect(described_class.coerce_integer("abc")).to be_nil }
    end

    context "with a decimal String" do
      it { expect(described_class.coerce_integer("4.5")).to be_nil }
    end

    context "with a Float" do
      it { expect(described_class.coerce_integer(45.0)).to be_nil }
    end

    context "with nil" do
      it { expect(described_class.coerce_integer(nil)).to be_nil }
    end

    context "with a Hash" do
      it { expect(described_class.coerce_integer({})).to be_nil }
    end

    context "with a boolean" do
      it { expect(described_class.coerce_integer(true)).to be_nil }
    end
  end
end

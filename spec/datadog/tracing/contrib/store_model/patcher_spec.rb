require "datadog/tracing/contrib/support/spec_helper"
require "datadog"
require "store_model"
require "datadog/tracing/contrib/store_model/patcher"

RSpec.describe Datadog::Tracing::Contrib::StoreModel::Patcher do
  describe ".patch" do
    before { described_class.patch }

    it "instruments every StoreModel attribute type" do
      described_class::TYPE_CLASS_NAMES.each do |name|
        next unless StoreModel::Types.const_defined?(name, false)

        expect(StoreModel::Types.const_get(name, false).ancestors)
          .to include(Datadog::Tracing::Contrib::StoreModel::Instrumentation)
      end
    end
  end
end

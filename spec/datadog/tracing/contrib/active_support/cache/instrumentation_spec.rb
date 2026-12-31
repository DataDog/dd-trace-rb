require "spec_helper"
require "datadog/tracing/contrib/active_support/cache/instrumentation"

RSpec.describe Datadog::Tracing::Contrib::ActiveSupport::Cache::Instrumentation do
  describe Datadog::Tracing::Contrib::ActiveSupport::Cache::Instrumentation::PreserveOriginalKey do
    subject(:store) { store_class.new }

    let(:store_class) do
      Class.new do
        def normalize_key(key, options)
          "normalized:#{key}"
        end
      end.tap { |klass| klass.prepend(Datadog::Tracing::Contrib::ActiveSupport::Cache::Instrumentation::PreserveOriginalKey) }
    end

    let(:options) { {} }

    describe "#normalize_key" do
      subject(:normalize_key) { store.normalize_key(key, options) }

      let(:key) { "custom-key" }

      it "stores the original key in the options hash" do
        expect { normalize_key }.to change { options[:dd_original_keys] }.from(nil).to(["custom-key"])
      end

      it "stores the normalized key in the options hash" do
        expect { normalize_key }.to change { options[:dd_normalized_keys] }.from(nil).to(["normalized:custom-key"])
      end

      it "returns the normalized key" do
        is_expected.to eq("normalized:custom-key")
      end

      context "when other keys and the same key were normalized earlier with the same options" do
        before do
          store.normalize_key("custom-key-1", options)
          store.normalize_key(key, options)
        end

        it "appends the key again after the stored keys" do
          expect { normalize_key }.to change { options[:dd_original_keys] }
            .from(["custom-key-1", "custom-key"]).to(["custom-key-1", "custom-key", "custom-key"])
        end

        it "appends the normalized key again after the stored normalized keys" do
          expect { normalize_key }.to change { options[:dd_normalized_keys] }
            .from(["normalized:custom-key-1", "normalized:custom-key"])
            .to(["normalized:custom-key-1", "normalized:custom-key", "normalized:custom-key"])
        end
      end

      context "with a key that implements neither #hash nor #==, normalized earlier with the same options" do
        let(:key) { Class.new { undef_method :hash, :== }.new }

        before { store.normalize_key(key, options) }

        it "appends the key again" do
          normalize_key

          expect(options[:dd_original_keys]).to eq([key, key])
        end
      end
    end
  end
end

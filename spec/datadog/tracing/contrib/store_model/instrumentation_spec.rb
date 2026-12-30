require "datadog/tracing/contrib/support/spec_helper"
require "datadog"
# store_model calls Hash#with_indifferent_access without requiring it.
require "active_support/core_ext/hash/indifferent_access"
require "store_model"

RSpec.describe Datadog::Tracing::Contrib::StoreModel::Instrumentation do
  let(:configuration_options) { {} }

  let(:address_class) do
    stub_const(
      "Address",
      Class.new do
        include StoreModel::Model

        attribute :street, :string
      end,
    )
  end

  let(:customer_class) do
    address_type = address_class.to_type
    stub_const(
      "Customer",
      Class.new do
        include StoreModel::Model

        attribute :name, :string
        attribute :address, address_type
      end,
    )
  end

  let(:payload) { '{"name":"Ana","address":{"street":"Main St"}}' }

  before do
    Datadog.configure do |c|
      c.tracing.instrument :store_model, configuration_options
    end
  end

  around do |example|
    Datadog.registry[:store_model].reset_configuration!
    example.run
    Datadog.registry[:store_model].reset_configuration!
  end

  def store_model_spans
    spans.select { |s| s.name.start_with?("store_model.") }
  end

  def within_trace(&block)
    Datadog::Tracing.trace("parent", &block)
  end

  describe "#cast_value" do
    it "traces casting a JSON string into a model" do
      model = within_trace { customer_class.to_type.cast_value(payload) }

      expect(model.address.street).to eq("Main St")
      expect(store_model_spans).to have(1).item

      span = store_model_spans.first
      expect(span.name).to eq("store_model.cast")
      expect(span.resource).to eq("Customer")
      expect(span.get_tag("component")).to eq("store_model")
      expect(span.get_tag("operation")).to eq("cast")
      expect(span.get_tag("store_model.type")).to eq("json")
      expect(span.get_metric("store_model.payload_size")).to eq(payload.bytesize)
      expect(span.parent_id).to eq(spans.find { |s| s.name == "parent" }.id)
    end

    it "does not trace casting a hash" do
      within_trace { customer_class.to_type.cast_value({"name" => "Ana"}) }

      expect(store_model_spans).to be_empty
    end

    it "does not trace casting a model instance" do
      instance = customer_class.new(name: "Ana")
      within_trace { customer_class.to_type.cast_value(instance) }

      expect(store_model_spans).to be_empty
    end
  end

  describe "#deserialize" do
    it "traces deserializing a database value" do
      model = within_trace { customer_class.to_type.deserialize(payload) }

      expect(model.name).to eq("Ana")
      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.name).to eq("store_model.deserialize")
      expect(store_model_spans.first.resource).to eq("Customer")
      expect(store_model_spans.first.get_tag("operation")).to eq("deserialize")
    end

    it "does not trace nil" do
      within_trace { customer_class.to_type.deserialize(nil) }

      expect(store_model_spans).to be_empty
    end

    it "marks the span as an error when the value cannot be cast" do
      expect do
        within_trace { customer_class.to_type.deserialize(1) }
      end.to raise_error(StoreModel::Types::CastError)

      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first).to have_error
      expect(store_model_spans.first).to have_error_type("StoreModel::Types::CastError")
    end

    it "does not record the error message, which embeds the stored value" do
      expect do
        within_trace { customer_class.to_type.deserialize(1) }
      end.to raise_error(StoreModel::Types::CastError)

      expect(store_model_spans.first.get_tag("error.message")).to be_nil
      expect(store_model_spans.first.get_tag("error.stack")).to be_nil
    end
  end

  describe "#serialize" do
    it "traces serializing a model and records the payload size" do
      instance = customer_class.new(name: "Ana", address: {street: "Main St"})
      json = within_trace { customer_class.to_type.serialize(instance) }

      expect(store_model_spans).to have(1).item

      span = store_model_spans.first
      expect(span.name).to eq("store_model.serialize")
      expect(span.resource).to eq("Customer")
      expect(span.get_tag("operation")).to eq("serialize")
      expect(span.get_metric("store_model.payload_size")).to eq(json.bytesize)
    end
  end

  describe "#changed_in_place?" do
    it "traces the dirty check and not the cast it performs" do
      instance = customer_class.new(name: "Bob")
      changed = within_trace { customer_class.to_type.changed_in_place?(payload, instance) }

      expect(changed).to be true
      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.name).to eq("store_model.changed_in_place")
      expect(store_model_spans.first.get_tag("operation")).to eq("changed_in_place")
    end
  end

  context "with an array type" do
    it "traces one span for the whole collection" do
      models = within_trace do
        address_class.to_array_type.cast_value('[{"street":"A"},{"street":"B"}]')
      end

      expect(models.map(&:street)).to eq(%w[A B])
      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.resource).to eq("Address")
      expect(store_model_spans.first.get_tag("store_model.type")).to eq("array")
    end

    it "traces one span for an array of JSON strings" do
      models = within_trace do
        address_class.to_array_type.cast_value(['{"street":"A"}', '{"street":"B"}'])
      end

      expect(models.map(&:street)).to eq(%w[A B])
      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.get_tag("store_model.type")).to eq("array")
    end

    it "does not trace an array of models" do
      within_trace { address_class.to_array_type.cast_value([address_class.new(street: "A")]) }

      expect(store_model_spans).to be_empty
    end
  end

  context "with a polymorphic type" do
    let(:polymorphic_type) do
      klass = address_class
      StoreModel.one_of { |_attributes| klass }.to_type
    end

    it "traces one span without a model resource" do
      model = within_trace { polymorphic_type.cast_value('{"street":"Main St"}') }

      expect(model.street).to eq("Main St")
      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.resource).to eq("store_model.cast")
      expect(store_model_spans.first.get_tag("store_model.type")).to eq("polymorphic")
    end
  end

  context "with a hash type", if: StoreModel::Types.const_defined?(:Hash, false) do
    it "traces one span for the whole hash" do
      models = within_trace do
        address_class.to_hash_type.cast_value('{"home":{"street":"A"},"work":{"street":"B"}}')
      end

      expect(models.transform_values(&:street)).to eq("home" => "A", "work" => "B")
      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.get_tag("store_model.type")).to eq("hash")
    end

    it "traces one span for a hash of JSON strings" do
      models = within_trace do
        address_class.to_hash_type.cast_value("home" => '{"street":"A"}', "work" => '{"street":"B"}')
      end

      expect(models.transform_values(&:street)).to eq("home" => "A", "work" => "B")
      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.get_tag("store_model.type")).to eq("hash")
    end
  end

  context "without an active trace" do
    it "does not trace" do
      customer_class.to_type.cast_value(payload)

      expect(spans).to be_empty
    end
  end

  context "with a trace continued from upstream and no local span" do
    let(:digest) { Datadog::Tracing::TraceDigest.new(trace_id: 12345, span_id: 67890) }

    it "traces under the upstream parent" do
      Datadog::Tracing.continue_trace!(digest) { customer_class.to_type.cast_value(payload) }

      expect(store_model_spans).to have(1).item
      expect(store_model_spans.first.parent_id).to eq(67890)
      expect(store_model_spans.first.trace_id).to eq(12345)
    end
  end

  context "with a block-scoped local trace and no local span started yet" do
    it "does not trace" do
      Datadog::Tracing.continue_trace!(nil) { customer_class.to_type.cast_value(payload) }

      expect(spans).to be_empty
    end
  end

  context "with a block-scoped local trace between local spans" do
    def cast_between_local_spans
      Datadog::Tracing.continue_trace!(nil) do
        Datadog::Tracing.trace("before") {}
        customer_class.to_type.cast_value(payload)
        Datadog::Tracing.trace("after") {}
      end
    end

    it "traces in the local trace" do
      cast_between_local_spans

      expect(store_model_spans).to have(1).item
      expect(spans.map(&:trace_id).uniq).to have(1).item
    end

    context "when partial flush has flushed the earlier local span" do
      before do
        Datadog.configure do |c|
          c.tracing.partial_flush.enabled = true
          c.tracing.partial_flush.min_spans_threshold = 1
        end
      end

      it "traces in the local trace" do
        cast_between_local_spans

        expect(traces).to have_at_least(2).items
        expect(store_model_spans).to have(1).item
        expect(spans.map(&:trace_id).uniq).to have(1).item
      end
    end
  end

  context "when the integration is disabled" do
    let(:configuration_options) { {enabled: false} }

    it "does not trace" do
      within_trace { customer_class.to_type.cast_value(payload) }

      expect(store_model_spans).to be_empty
    end
  end
end

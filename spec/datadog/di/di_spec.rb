require "datadog/di/spec_helper"
require "datadog/di"

RSpec.describe Datadog::DI do
  di_test

  # The probe-path trace and span reads share one lookup contract: the
  # read skips component-tree initialization, and the read is nil when
  # tracing is absent.
  shared_examples "a non-initializing active read" do |read|
    context "with components" do
      it "returns the tracer's value" do
        components = instance_double(Datadog::Core::Configuration::Components)
        tracer = instance_double(Datadog::Tracing::Tracer)
        value = Object.new
        expect(Datadog).to receive(:components).with(allow_initialization: false).and_return(components)
        expect(components).to receive(:tracer).and_return(tracer)
        expect(tracer).to receive(read).and_return(value)

        expect(described_class.public_send(read)).to equal(value)
      end
    end

    context "with no components" do
      it "returns nil" do
        expect(Datadog).to receive(:components).with(allow_initialization: false).and_return(nil)

        expect(described_class.public_send(read)).to be_nil
      end
    end

    context "when Datadog::Tracing is not defined" do
      it "returns nil without looking up components" do
        hide_const("Datadog::Tracing")
        expect(Datadog).not_to receive(:components)

        expect(described_class.public_send(read)).to be_nil
      end
    end

    context "with a built component tree" do
      before do
        Datadog.configure {}
      end

      after do
        Datadog.send(:reset!)
      end

      it "returns the tracing module's value" do
        Datadog::Tracing.trace("di active read") do
          expect(described_class.public_send(read)).to equal(Datadog::Tracing.public_send(read))
        end
      end
    end
  end

  describe ".active_trace" do
    include_examples "a non-initializing active read", :active_trace
  end

  describe ".active_span" do
    include_examples "a non-initializing active read", :active_span
  end

  describe ".start_span" do
    let(:span_id) { described_class.new_span_id }

    def start_test_span
      described_class.start_span("dd.dynamic.span", id: span_id, resource: "Foo.bar", tags: {"debugger.probeid" => "probe-1"})
    end

    context "with a built component tree" do
      before do
        Datadog.configure {}
      end

      after do
        Datadog.send(:reset!)
      end

      it "starts the active span as a child of the active span, with the id, the resource and the tags" do
        Datadog::Tracing.trace("di start span parent") do |parent|
          span = start_test_span

          expect(Datadog::Tracing.active_span).to equal(span)
          expect(span.name).to eq "dd.dynamic.span"
          expect(span.id).to eq span_id
          expect(span.resource).to eq "Foo.bar"
          expect(span.get_tag("debugger.probeid")).to eq "probe-1"
          expect(span.parent_id).to eq parent.id

          span.finish
          expect(Datadog::Tracing.active_span).to equal(parent)
        end
      end

      context "with the tracer disabled" do
        before do
          Datadog.configure { |c| c.tracing.enabled = false }
        end

        it "returns nil" do
          expect(start_test_span).to be_nil
        end
      end
    end

    context "with no components" do
      it "returns nil" do
        expect(Datadog).to receive(:components).with(allow_initialization: false).and_return(nil)

        expect(start_test_span).to be_nil
      end
    end
  end

  describe ".new_span_id" do
    context "with tracing not loaded" do
      before do
        hide_const("Datadog::Tracing::Utils")
      end

      it "returns nil" do
        expect(described_class.new_span_id).to be_nil
      end
    end
  end
end

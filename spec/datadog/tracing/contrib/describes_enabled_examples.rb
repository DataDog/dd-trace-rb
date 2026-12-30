# The including group defines:
# - `span_names` as the subject: it performs one operation and returns the names of the spans created;
# - `traced_span_name`: the span name the integration creates for that operation;
# - `matching_describes`: a `describes:` value that matches the operation;
# - `other_describes`: a `describes:` value that does not match the operation.
RSpec.shared_examples_for "enabled setting of describes configurations" do |integration_name|
  context "when the #{integration_name} integration is disabled after patching" do
    before { Datadog.configure { |c| c.tracing.instrument integration_name, enabled: false } }

    it("does not trace the operation") { is_expected.not_to include(traced_span_name) }
  end

  context "when a matching describes configuration sets enabled: false" do
    before { Datadog.configure { |c| c.tracing.instrument integration_name, describes: matching_describes, enabled: false } }

    it("does not trace the operation") { is_expected.not_to include(traced_span_name) }
  end

  context "when a describes configuration that does not match sets enabled: false" do
    before { Datadog.configure { |c| c.tracing.instrument integration_name, describes: other_describes, enabled: false } }

    it("traces the operation") { is_expected.to include(traced_span_name) }
  end

  context "when a matching describes configuration sets enabled: true and the #{integration_name} integration is disabled afterwards" do
    before do
      Datadog.configure do |c|
        c.tracing.instrument integration_name, describes: matching_describes, enabled: true
        c.tracing.instrument integration_name, enabled: false
      end
    end

    it("traces the operation") { is_expected.to include(traced_span_name) }
  end

  context "when a matching describes configuration leaves enabled unset and the #{integration_name} integration is disabled afterwards" do
    before do
      Datadog.configure do |c|
        c.tracing.instrument integration_name, describes: matching_describes, service_name: "described-service"
        c.tracing.instrument integration_name, enabled: false
      end
    end

    it("does not trace the operation") { is_expected.not_to include(traced_span_name) }
  end
end

require "datadog/di/spec_helper"
require "datadog/di"
require "datadog/tracing/tracer"
require "datadog/tracing/writer"

class SpanProbesIntegrationSpecTestClass
  class TestError < StandardError
  end

  def test_method(value)
    value * 2
  end

  def failing_method
    raise TestError, "failing method"
  end
end

RSpec.describe "Span probes integration" do
  di_test

  let(:diagnostics_transport) do
    double(Datadog::DI::Transport::Diagnostics::Transport)
  end

  let(:input_transport) do
    double(Datadog::DI::Transport::Input::Transport)
  end

  let(:diagnostics_batches) { [] }

  # The traces that the tracer writes when they finish.
  let(:written_traces) { [] }

  let(:trace_writer) do
    instance_double(Datadog::Tracing::Writer).tap do |writer|
      allow(writer).to receive(:write) { |trace| written_traces << trace }
    end
  end

  let(:tracer) { Datadog::Tracing::Tracer.new(writer: trace_writer) }

  before do
    # No agent implements the debugger endpoints in CI, so all transport
    # requests are captured instead of reaching the network.
    allow(Datadog::DI::Transport::HTTP).to receive(:diagnostics).and_return(diagnostics_transport)
    allow(Datadog::DI::Transport::HTTP).to receive(:input).and_return(input_transport)
    allow(diagnostics_transport).to receive(:send_diagnostics) { |batch| diagnostics_batches << batch }
    allow(input_transport).to receive(:send_input)
    # The span probe creates its span through the tracer of the built
    # component tree; the examples build the DI component alone.
    allow(Datadog::DI).to receive(:built_tracer).and_return(tracer)
  end

  after do
    component.shutdown!
  end

  let(:settings) do
    Datadog::Core::Configuration::Settings.new.tap do |settings|
      settings.remote.enabled = true
      settings.dynamic_instrumentation.enabled = true
      settings.dynamic_instrumentation.internal.development = true
      # Propagation is off so the error paths under test report their
      # error statuses instead of re-raising past the reporting code.
      settings.dynamic_instrumentation.internal.propagate_all_exceptions = false
    end
  end

  let(:agent_settings) do
    instance_double_agent_settings
  end

  let(:logger) do
    instance_double(Datadog::Core::Logger).tap do |logger|
      allow(logger).to receive_messages(debug: nil, warn: nil)
    end
  end

  let(:component) do
    Datadog::DI::Component.build(settings, agent_settings, logger, telemetry: nil, statsd: nil).tap do |component|
      if component.nil?
        raise "Component failed to create - unsuitable environment? Check log entries"
      end
      component.start!
    end
  end

  let(:probe_manager) do
    component.probe_manager
  end

  let(:method_name) { "test_method" }

  let(:probe_spec) do
    {"id" => "span-integration-probe",
     "version" => 0,
     "type" => "SPAN_PROBE",
     "language" => "ruby",
     "where" => {"typeName" => "SpanProbesIntegrationSpecTestClass", "methodName" => method_name},
     "evaluateAt" => "EXIT",
     "tags" => ["team:debugger"]}
  end

  def statuses
    diagnostics_batches.flatten.map { |payload| payload.dig(:debugger, :diagnostics, :status) }
  end

  def dynamic_spans
    written_traces.flat_map(&:spans).select { |span| span.name == "dd.dynamic.span" }
  end

  context "with a span probe on a method" do
    it "adds a span to the trace of each execution and reports the status sequence" do
      probe = component.parse_probe_spec_and_notify(probe_spec)
      probe_manager.add_probe(probe)

      tracer.trace("request") { SpanProbesIntegrationSpecTestClass.new.test_method(21) }
      expect(tracer.trace("request") { SpanProbesIntegrationSpecTestClass.new.test_method(21) }).to eq 42

      component.probe_notifier_worker.flush

      expect(dynamic_spans.length).to eq 2
      expect(dynamic_spans.map(&:resource).uniq).to eq ["SpanProbesIntegrationSpecTestClass.test_method"]
      expect(dynamic_spans.map { |span| span.get_tag("debugger.probeid") }.uniq).to eq ["span-integration-probe"]
      expect(dynamic_spans.map { |span| span.get_tag("team") }.uniq).to eq ["debugger"]
      expect(statuses).to eq ["RECEIVED", "INSTALLED", "EMITTING"]
    end
  end

  context "with a span probe on a method that raises" do
    let(:method_name) { "failing_method" }

    it "records the error on the span, re-raises the exception and reports EMITTING" do
      probe = component.parse_probe_spec_and_notify(probe_spec)
      probe_manager.add_probe(probe)

      expect do
        SpanProbesIntegrationSpecTestClass.new.failing_method
      end.to raise_error(SpanProbesIntegrationSpecTestClass::TestError, "failing method")

      component.probe_notifier_worker.flush

      expect(dynamic_spans.length).to eq 1
      expect(dynamic_spans.first.get_tag("error.type")).to eq "SpanProbesIntegrationSpecTestClass::TestError"
      expect(statuses).to eq ["RECEIVED", "INSTALLED", "EMITTING"]
    end
  end

  context "with a span probe removed" do
    it "adds no span to the executions after the removal" do
      probe = component.parse_probe_spec_and_notify(probe_spec)
      probe_manager.add_probe(probe)
      probe_manager.remove_probe(probe.id)

      expect(SpanProbesIntegrationSpecTestClass.new.test_method(21)).to eq 42

      expect(dynamic_spans).to be_empty
    end
  end

  context "with a span probe on a line" do
    let(:probe_spec) do
      super().merge("where" => {"sourceFile" => "span_probes_spec.rb", "lines" => ["10-12"]})
    end

    it "reports an ERROR status that states that span probes on lines are not supported" do
      expect do
        component.parse_probe_spec_and_notify(probe_spec)
      end.to raise_error(ArgumentError, "Span probes on lines are not supported: span-integration-probe")

      component.probe_notifier_worker.flush

      error_payloads = diagnostics_batches.flatten.select { |payload|
        payload.dig(:debugger, :diagnostics, :status) == "ERROR"
      }
      expect(error_payloads.length).to eq 1
      expect(error_payloads.first.dig(:debugger, :diagnostics, :exception, :message))
        .to eq "Span probes on lines are not supported: span-integration-probe"
    end
  end
end

# frozen_string_literal: true

require "datadog/di/spec_helper"
require "datadog/di/instrumenter"
require "datadog/di/capture_expression_evaluator"
require "datadog/di/correlation_sampler"
require "datadog/di/el"
require "datadog/di/metric_emitter"
require "datadog/di/proc_responder"
require "datadog/di/redactor"
require "datadog/di/serializer"
require "datadog/tracing/tracer"
require "datadog/tracing/writer"
require_relative "hook_method"

RSpec.describe "Datadog::DI::Instrumenter method probes on a shared method" do
  di_test

  mock_settings_for_di do |settings|
    stub_di_settings(settings.dynamic_instrumentation)
    allow(settings.dynamic_instrumentation.internal).to receive_messages(
      untargeted_trace_points: false,
      propagate_all_exceptions: true,
      max_processing_time: 1,
    )
  end

  let(:redactor) { Datadog::DI::Redactor.new(settings) }

  let(:serializer) do
    Datadog::DI::Serializer.new(settings, redactor, logger: logger, guardrails_telemetry: guardrails_telemetry)
  end

  let(:trace_messages) { [] }

  let(:logger) do
    instance_double(Datadog::DI::Logger).tap do |logger|
      allow(logger).to receive(:trace) { |&block| trace_messages << block.call }
      allow(logger).to receive(:debug)
    end
  end

  let(:guardrails_telemetry) { Datadog::DI::GuardrailsTelemetry.new(telemetry: nil) }

  let(:events) { [] }

  let(:metric_emitter) do
    instance_double(Datadog::DI::MetricEmitter).tap do |emitter|
      allow(emitter).to receive(:record) do |probe, value|
        events << [:metric_recorded, probe.id, value]
        true
      end
    end
  end

  let(:instrumenter) do
    Datadog::DI::Instrumenter.new(settings, serializer, logger, code_tracker: nil, telemetry: nil,
      guardrails_telemetry: guardrails_telemetry,
      capture_expression_evaluator: Datadog::DI::CaptureExpressionEvaluator.new(settings: settings,
        serializer: serializer, logger: logger, guardrails_telemetry: guardrails_telemetry, telemetry: nil),
      correlation_sampler: Datadog::DI::CorrelationSampler.new,
      metric_emitter: metric_emitter)
  end

  let(:tracer) { Datadog::Tracing::Tracer.new(writer: instance_double(Datadog::Tracing::Writer, write: nil)) }

  # Span probes create their spans through the tracer of the built
  # component tree; the examples build no component tree.
  before do
    allow(Datadog::DI).to receive(:built_tracer).and_return(tracer)
  end

  let(:log_contexts) { [] }

  let(:log_responder) do
    Datadog::DI::ProcResponder.new(proc do |context|
      log_contexts << context
      events << [:log_executed, context.probe.id]
    end)
  end

  let(:metric_responder) do
    Datadog::DI::ProcResponder.new(
      proc { |_context| fail "metric probes do not invoke the executed callback" },
      proc { |_context, _exc| fail "metric probes do not invoke the evaluation failed callback" },
      recorded_proc: proc {},
    )
  end

  let(:span_responder) do
    Datadog::DI::ProcResponder.new(
      proc { |_context| fail "span probes do not invoke the executed callback" },
      span_finished_proc: proc {},
    )
  end

  let(:installed_probes) { [] }

  after do
    installed_probes.each { |installed_probe| instrumenter.unhook(installed_probe) }
  end

  def log_probe(id)
    Datadog::DI::Probe.new(id: id, type: :log, type_name: "HookTestClass", method_name: "hook_test_method")
  end

  def duration_metric_probe(id)
    compiled, = Datadog::DI::EL::Compiler.new.compile({"ref" => "@duration"})
    Datadog::DI::Probe.new(
      id: id, type: :metric, type_name: "HookTestClass", method_name: "hook_test_method",
      metric_kind: :gauge, metric_name: "test.duration",
      metric_value: Datadog::DI::EL::Expression.new("@duration", compiled),
    )
  end

  def span_probe(id)
    Datadog::DI::Probe.new(id: id, type: :span, type_name: "HookTestClass", method_name: "hook_test_method")
  end

  def install(probe, responder)
    instrumenter.hook_method(probe, responder)
    installed_probes << probe
    probe
  end

  def uninstall(probe)
    instrumenter.unhook(probe)
    installed_probes.delete(probe)
  end

  def hook_count
    HookTestClass.ancestors.count { |ancestor| ancestor.is_a?(Datadog::DI::MethodHook) }
  end

  describe "order of the probes" do
    context "with two log probes" do
      it "runs the exit processing of the probe installed first last" do
        install(log_probe("log-first"), log_responder)
        install(log_probe("log-second"), log_responder)

        expect(HookTestClass.new.hook_test_method).to eq 42

        expect(events).to eq [[:log_executed, "log-second"], [:log_executed, "log-first"]]
      end

      it "logs the position of each probe at installation" do
        install(log_probe("log-first"), log_responder)
        install(log_probe("log-second"), log_responder)

        expect(trace_messages).to include(
          "di: log probe log-first runs at position 1 of 1 on HookTestClass#hook_test_method",
          "di: log probe log-second runs at position 2 of 2 on HookTestClass#hook_test_method",
        )
      end
    end

    context "with a metric probe installed before a log probe" do
      it "records the metric point after the exit processing of the log probe" do
        install(duration_metric_probe("metric-first"), metric_responder)
        install(log_probe("log-second"), log_responder)

        HookTestClass.new.hook_test_method

        expect(events.map(&:first)).to eq [:log_executed, :metric_recorded]
      end
    end

    context "with a span probe installed after a log probe" do
      it "places the span probe at the first position" do
        install(log_probe("log-first"), log_responder)
        install(span_probe("span-second"), span_responder)

        expect(trace_messages).to include(
          "di: span probe span-second runs at position 1 of 2 on HookTestClass#hook_test_method",
        )
      end
    end
  end

  describe "duration that the probes of a call receive" do
    context "with two log probes" do
      it "gives both snapshots the duration of the original method" do
        install(log_probe("log-first"), log_responder)
        install(log_probe("log-second"), log_responder)

        HookTestClass.new.hook_test_method

        expect(log_contexts.length).to eq 2
        expect(log_contexts.first.duration).to be_a(Float)
        expect(log_contexts.first.duration).to eq log_contexts.last.duration
      end
    end

    context "with a log probe and a metric probe whose value is @duration" do
      it "records the snapshot duration, in milliseconds, as the metric value" do
        install(log_probe("log-first"), log_responder)
        install(duration_metric_probe("metric-second"), metric_responder)

        HookTestClass.new.hook_test_method

        recorded_value = events.find { |event| event.first == :metric_recorded }.last
        expect(recorded_value).to eq log_contexts.first.duration * 1000
      end
    end
  end

  describe "snapshot stack of a log probe that runs inside another probe" do
    shared_examples "stack that starts at the probed method" do
      it "contains the probed method followed by the caller of the method" do
        method_location = HookTestClass.instance_method(:hook_test_method).source_location
        install(outer_probe, outer_responder)
        install(log_probe("log-inner"), log_responder)

        HookTestClass.new.hook_test_method

        frames = log_contexts.first.caller_locations
        expect([frames[0].path, frames[0].lineno]).to eq method_location
        expect(frames[1].path).to eq __FILE__
      end
    end

    context "with a log probe outside" do
      let(:outer_probe) { log_probe("log-outer") }
      let(:outer_responder) { Datadog::DI::ProcResponder.new(proc {}) }

      include_examples "stack that starts at the probed method"
    end

    context "with a metric probe outside" do
      let(:outer_probe) { duration_metric_probe("metric-outer") }
      let(:outer_responder) { metric_responder }

      include_examples "stack that starts at the probed method"
    end

    context "with a span probe outside" do
      let(:outer_probe) { span_probe("span-outer") }
      let(:outer_responder) { span_responder }

      include_examples "stack that starts at the probed method"
    end
  end

  describe "probe removal" do
    context "with the probe at the middle position removed" do
      it "keeps running the other probes of the method" do
        install(log_probe("log-first"), log_responder)
        middle = install(log_probe("log-middle"), log_responder)
        install(log_probe("log-last"), log_responder)

        uninstall(middle)
        HookTestClass.new.hook_test_method

        expect(events).to eq [[:log_executed, "log-last"], [:log_executed, "log-first"]]
      end
    end

    context "with the last probe of the method removed" do
      it "runs the original method without a wrapper" do
        probe = install(log_probe("log-1"), log_responder)

        uninstall(probe)

        expect(HookTestClass.instance_method(:hook_test_method).owner).to be HookTestClass
        expect(HookTestClass.new.hook_test_method).to eq 42
        expect(log_contexts).to be_empty
      end

      it "reuses the hook of the method for the next probe on the method" do
        uninstall(install(log_probe("log-1"), log_responder))

        expect do
          install(log_probe("log-2"), log_responder)
        end.not_to change { hook_count }

        HookTestClass.new.hook_test_method

        expect(events).to eq [[:log_executed, "log-2"]]
      end
    end
  end
end

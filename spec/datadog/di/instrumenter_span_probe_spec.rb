# frozen_string_literal: true

require "timeout"

require "datadog/di/spec_helper"
require "datadog/di/instrumenter"
require "datadog/di/capture_expression_evaluator"
require "datadog/di/correlation_sampler"
require "datadog/di/metric_emitter"
require "datadog/di/proc_responder"
require "datadog/di/redactor"
require "datadog/di/serializer"
require "datadog/core/telemetry/component"
require "datadog/error_tracking/collector"
require "datadog/tracing/span_event"
require "datadog/tracing/tracer"
require "datadog/tracing/writer"
require_relative "hook_method"

RSpec.describe "Datadog::DI::Instrumenter span probes" do
  di_test

  let(:propagate_all_exceptions) { true }

  let(:max_processing_time) { 1 }

  mock_settings_for_di do |settings|
    stub_di_settings(settings.dynamic_instrumentation)
    allow(settings.dynamic_instrumentation.internal).to receive_messages(
      untargeted_trace_points: false,
      propagate_all_exceptions: propagate_all_exceptions,
      max_processing_time: max_processing_time,
    )
  end

  let(:redactor) { Datadog::DI::Redactor.new(settings) }

  let(:serializer) do
    Datadog::DI::Serializer.new(settings, redactor, logger: logger, guardrails_telemetry: guardrails_telemetry)
  end

  let(:debug_messages) { [] }

  let(:trace_messages) { [] }

  let(:logger) do
    instance_double(Datadog::DI::Logger).tap do |logger|
      allow(logger).to receive(:trace) { |&block| trace_messages << block.call }
      allow(logger).to receive(:debug) { |&block| debug_messages << block.call }
    end
  end

  let(:guardrails_telemetry) { Datadog::DI::GuardrailsTelemetry.new(telemetry: nil) }

  let(:telemetry) { nil }

  let(:instrumenter) do
    Datadog::DI::Instrumenter.new(settings, serializer, logger, code_tracker: nil, telemetry: telemetry,
      guardrails_telemetry: guardrails_telemetry,
      capture_expression_evaluator: Datadog::DI::CaptureExpressionEvaluator.new(settings: settings,
        serializer: serializer, logger: logger, guardrails_telemetry: guardrails_telemetry, telemetry: nil),
      correlation_sampler: Datadog::DI::CorrelationSampler.new,
      metric_emitter: instance_double(Datadog::DI::MetricEmitter))
  end

  let(:written_traces) { [] }

  let(:trace_writer) do
    instance_double(Datadog::Tracing::Writer).tap do |writer|
      allow(writer).to receive(:write) { |trace| written_traces << trace }
    end
  end

  let(:tracer) { Datadog::Tracing::Tracer.new(writer: trace_writer) }

  # The span probe creates its span through the tracer of the built
  # component tree; the examples build no component tree.
  before do
    allow(Datadog::DI).to receive(:built_tracer).and_return(tracer)
  end

  let(:finished_probes) { [] }

  let(:span_responder) do
    Datadog::DI::ProcResponder.new(
      proc { |_context| fail "span probes do not invoke the executed callback" },
      span_finished_proc: proc { |probe| finished_probes << probe },
    )
  end

  let(:log_contexts) { [] }

  let(:log_responder) do
    Datadog::DI::ProcResponder.new(proc { |context| log_contexts << context })
  end

  let(:installed_probes) { [] }

  after do
    installed_probes.each { |installed_probe| instrumenter.unhook(installed_probe) }
  end

  def span_probe(id, type_name: "HookTestClass", method_name: "hook_test_method", tags: ["team:debugger"])
    Datadog::DI::Probe.new(id: id, type: :span, type_name: type_name, method_name: method_name, tags: tags)
  end

  def log_probe(id, type_name: "HookTestClass", method_name: "hook_test_method")
    Datadog::DI::Probe.new(id: id, type: :log, type_name: type_name, method_name: method_name)
  end

  def install(probe, responder)
    instrumenter.hook_method(probe, responder)
    installed_probes << probe
    probe
  end

  def written_spans
    written_traces.flat_map(&:spans)
  end

  def dynamic_spans
    written_spans.select { |span| span.name == "dd.dynamic.span" }
  end

  describe "span probe execution" do
    let(:probe) { install(span_probe("span-1"), span_responder) }

    before { probe }

    context "inside an active trace" do
      it "returns the method's value and adds a dd.dynamic.span child span with the probe's resource and tags" do
        result = tracer.trace("request") { HookTestClass.new.hook_test_method }

        expect(result).to eq 42
        request_span = written_spans.find { |span| span.name == "request" }
        expect(dynamic_spans.length).to eq 1
        span = dynamic_spans.first
        expect(span.resource).to eq "HookTestClass.hook_test_method"
        expect(span.parent_id).to eq request_span.id
        expect(span.get_tag("debugger.probeid")).to eq "span-1"
        expect(span.get_tag("team")).to eq "debugger"
        expect(span.status).to eq 0
        expect(finished_probes).to eq [probe]
      end
    end

    context "outside of a trace" do
      it "adds the span as the root span of a new trace" do
        expect(HookTestClass.new.hook_test_method).to eq 42

        expect(written_traces.length).to eq 1
        expect(dynamic_spans.length).to eq 1
        expect(dynamic_spans.first.parent_id).to eq 0
      end
    end

    context "while the method runs" do
      let(:probe) { install(span_probe("span-1", method_name: "yielding"), span_responder) }

      it "makes the span the active span" do
        active_span_names = []
        HookTestClass.new.yielding(1) { active_span_names << Datadog::DI.active_span&.name }

        expect(active_span_names).to eq ["dd.dynamic.span"]
        expect(Datadog::DI.active_span).to be nil
      end
    end

    context "when the method raises" do
      let(:probe) { install(span_probe("span-1", method_name: "exception_method"), span_responder) }

      it "records the exception on the span, finishes the span and re-raises the exception" do
        expect do
          HookTestClass.new.exception_method
        end.to raise_error(HookTestClass::TestException, "Test exception")

        span = dynamic_spans.first
        expect(span.status).to eq Datadog::Tracing::Metadata::Ext::Errors::STATUS
        expect(span.get_tag("error.type")).to eq "HookTestClass::TestException"
        expect(span.get_tag("error.message")).to eq "Test exception"
        expect(finished_probes).to eq [probe]
      end
    end

    context "on Object#raise, which the runner calls to re-raise the probed method's exception" do
      let(:probe) { install(span_probe("span-1", type_name: "Object", method_name: "raise"), span_responder) }

      it "passes a raised exception to the caller and finishes the span of the raise call with the exception" do
        expect do
          HookTestClass.new.exception_method
        end.to raise_error(HookTestClass::TestException, "Test exception")

        expect(dynamic_spans.map { |span| span.get_tag("error.type") }).to include "HookTestClass::TestException"
      end
    end

    context "with error tracking recording handled exceptions on the span" do
      let(:probe) { install(span_probe("span-1", method_name: "yielding"), span_responder) }

      # Stands in for the handled-exception TracePoint of error tracking.
      def record_handled_exception(exception)
        span_op = Datadog::DI.active_span
        collector = span_op.get_collector_or_initialize { Datadog::ErrorTracking::Collector.new }
        span_event = Datadog::Tracing::SpanEvent.new("exception", attributes: {"exception.message" => exception.message})
        collector.add_span_event(span_op, span_event, exception)
      end

      context "when the method handles an exception" do
        it "keeps the span event of the handled exception on the span" do
          HookTestClass.new.yielding(1) { record_handled_exception(RuntimeError.new("handled")) }

          expect(dynamic_spans.first.events.map { |event| event.attributes["exception.message"] }).to eq ["handled"]
        end
      end

      context "when an exception that the method handled escapes the method" do
        it "removes the span event of the escaping exception from the span" do
          escaping_error = RuntimeError.new("escaping")
          expect do
            HookTestClass.new.yielding(1) do
              record_handled_exception(escaping_error)
              raise escaping_error
            end
          end.to raise_error(escaping_error)

          expect(dynamic_spans.first.events).to be_empty
        end
      end
    end

    context "when the method raises an exception whose message raises" do
      let(:propagate_all_exceptions) { false }

      let(:probe) { install(span_probe("span-1", method_name: "yielding"), span_responder) }

      let(:unformattable_error_class) do
        Class.new(StandardError) do
          def message
            raise "message failure"
          end
        end
      end

      it "finishes the span, leaves no active span, re-raises the method's exception and reports the failure" do
        expect do
          HookTestClass.new.yielding(1) { raise unformattable_error_class }
        end.to raise_error(unformattable_error_class)

        expect(dynamic_spans.length).to eq 1
        expect(Datadog::DI.active_span).to be nil
        expect(debug_messages).to include(
          a_string_starting_with("di: unhandled exception in span method probe: RuntimeError: message failure ("),
        )
      end
    end

    context "when an asynchronous exception arrives after the span starts and before the method runs" do
      before do
        allow(Datadog::DI).to receive(:start_span).and_wrap_original do |original, name, **options|
          span = original.call(name, **options)
          Thread.current.raise(Timeout::Error, "interrupt")
          span
        end
      end

      it "finishes the span with the exception, leaves no active span and raises the exception to the caller" do
        expect do
          HookTestClass.new.hook_test_method
        end.to raise_error(Timeout::Error, "interrupt")

        expect(dynamic_spans.map { |span| span.get_tag("error.type") }).to eq ["Timeout::Error"]
        expect(Datadog::DI.active_span).to be nil
      end
    end

    context "when an asynchronous exception arrives at a blocking call of a span start subscriber" do
      let(:propagate_all_exceptions) { false }

      let(:probe) { install(span_probe("span-1", method_name: "yielding"), span_responder) }

      let(:method_calls) { [] }

      before do
        stub_const("SpanProbeStartInterrupt", Class.new(Exception)) # rubocop:disable Lint/InheritException
      end

      # Calls the probed method in a worker thread, inside a request trace
      # whose span start subscriber runs the given block for the probe span
      # and then blocks, and interrupts the worker at the blocking call.
      # Returns nil when the call returned, or the exception that the caller
      # received and the active span after the call.
      def call_with_interrupted_span_start(&before_blocking)
        subscriber_reached = Queue.new
        calls = method_calls
        worker = Thread.new do
          tracer.trace("request") do |_request_span, trace_op|
            trace_op.send(:events).span_before_start.subscribe do |span_op, _trace_op|
              if span_op.name == "dd.dynamic.span"
                before_blocking&.call
                subscriber_reached << true
                Queue.new.pop
              end
            end
            HookTestClass.new.yielding(1) { calls << :called }
          end
          nil
        rescue SpanProbeStartInterrupt => interrupt
          [interrupt, Datadog::DI.active_span]
        end
        begin
          Timeout.timeout(5) { subscriber_reached.pop }
        rescue Timeout::Error
          worker.kill.join
          raise
        end
        worker.raise(SpanProbeStartInterrupt, "interrupt")
        joined = worker.join(5)
        worker.kill.join unless joined
        raise "the blocking span start subscriber was not interrupted" unless joined

        worker.value
      end

      context "with the probe span active at the blocking call" do
        it "finishes the span with the exception, skips the method and raises the exception to the caller" do
          caller_exception, active_span_after_call = call_with_interrupted_span_start

          expect(caller_exception).to be_a(SpanProbeStartInterrupt)
          expect(method_calls).to be_empty
          expect(dynamic_spans.map { |span| span.get_tag("error.type") }).to eq ["SpanProbeStartInterrupt"]
          expect(active_span_after_call).to be nil
        end
      end

      context "with a span that the subscriber started active at the blocking call" do
        it "leaves the subscriber's span unfinished, reports the exception and runs the method without a span" do
          subscriber_span = nil
          result = call_with_interrupted_span_start { subscriber_span = tracer.trace("subscriber span") }

          expect(result).to be nil
          expect(subscriber_span.finished?).to be false
          expect(method_calls).to eq [:called]
          expect(debug_messages).to include(
            a_string_starting_with("di: unhandled exception in span method probe: SpanProbeStartInterrupt: interrupt ("),
          )
        end
      end
    end

    context "when an asynchronous exception arrives while the span finishes" do
      let(:propagate_all_exceptions) { false }

      let(:span_responder) do
        Datadog::DI::ProcResponder.new(
          proc { |_context| fail "span probes do not invoke the executed callback" },
          span_finished_proc: proc { |_probe| Thread.current.raise(Timeout::Error, "interrupt") },
        )
      end

      it "finishes the span and raises the exception to the caller after the finished callback returns" do
        expect do
          HookTestClass.new.hook_test_method
        end.to raise_error(Timeout::Error, "interrupt")

        expect(dynamic_spans.length).to eq 1
        expect(Datadog::DI.active_span).to be nil
      end
    end

    context "with the tracer disabled" do
      before { tracer.enabled = false }

      it "runs the method without a span and without the finished callback" do
        expect(HookTestClass.new.hook_test_method).to eq 42

        expect(written_spans).to be_empty
        expect(finished_probes).to be_empty
        expect(trace_messages).to include "di: span probe span-1 created no span: the tracer is disabled or not built"
      end
    end

    context "with no built tracer" do
      let(:tracer) { nil }

      it "runs the method without a span and without the finished callback" do
        expect(HookTestClass.new.hook_test_method).to eq 42

        expect(finished_probes).to be_empty
      end
    end

    context "when the span start raises" do
      before do
        allow(Datadog::DI).to receive(:start_span).and_raise(RuntimeError, "span start failure")
      end

      context "with exception propagation off" do
        let(:propagate_all_exceptions) { false }

        let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component, report: nil) }

        it "runs the method without a span and reports the exception" do
          expect(HookTestClass.new.hook_test_method).to eq 42

          expect(finished_probes).to be_empty
          expect(debug_messages).to include(
            a_string_starting_with("di: unhandled exception in span method probe: RuntimeError: span start failure ("),
          )
          expect(telemetry).to have_received(:report)
            .with(an_instance_of(RuntimeError), description: "Unhandled exception in span method probe")
        end

        context "when the lookup of the active span after the failed start raises" do
          before do
            allow(Datadog::DI).to receive(:active_span).and_raise(RuntimeError, "active span lookup failure")
          end

          it "runs the method without a span and reports both exceptions" do
            expect(HookTestClass.new.hook_test_method).to eq 42

            expect(finished_probes).to be_empty
            expect(debug_messages).to include(
              a_string_starting_with("di: unhandled exception in span method probe: RuntimeError: active span lookup failure ("),
              a_string_starting_with("di: unhandled exception in span method probe: RuntimeError: span start failure ("),
            )
          end
        end
      end

      context "with exception propagation on" do
        it "raises the exception to the caller" do
          expect do
            HookTestClass.new.hook_test_method
          end.to raise_error(RuntimeError, "span start failure")
        end
      end
    end

    context "when the finished callback raises" do
      let(:propagate_all_exceptions) { false }

      let(:span_responder) do
        Datadog::DI::ProcResponder.new(
          proc { |_context| fail "span probes do not invoke the executed callback" },
          span_finished_proc: proc { |_probe| raise "callback failure" },
        )
      end

      it "returns the method's value, finishes the span and reports the exception" do
        expect(HookTestClass.new.hook_test_method).to eq 42

        expect(dynamic_spans.length).to eq 1
        expect(debug_messages).to include(
          a_string_starting_with("di: unhandled exception in span method probe: RuntimeError: callback failure ("),
        )
      end
    end

    context "when the processing exceeds the CPU time limit" do
      let(:max_processing_time) { 0 }

      let(:disabled_probes) { [] }

      let(:span_responder) do
        disabled = disabled_probes
        finished = finished_probes
        Class.new do
          define_method(:probe_span_finished_callback) { |probe| finished << probe }
          define_method(:probe_disabled_callback) { |probe, _duration| disabled << probe }
        end.new
      end

      it "disables the probe, and the next call creates no span" do
        expect(HookTestClass.new.hook_test_method).to eq 42
        expect(HookTestClass.new.hook_test_method).to eq 42

        expect(disabled_probes).to eq [probe]
        expect(probe.enabled?).to be false
        expect(dynamic_spans.length).to eq 1
      end
    end
  end

  describe "span probes and other method probes on a method" do
    context "with a log probe installed after the span probe" do
      it "runs the log probe inside the span, so the log probe reads the span as the active span" do
        install(span_probe("span-1"), span_responder)
        install(log_probe("log-1"), log_responder)

        expect(tracer.trace("request") { HookTestClass.new.hook_test_method }).to eq 42

        expect(log_contexts.length).to eq 1
        expect(log_contexts.first.admission_span.name).to eq "dd.dynamic.span"
        expect(log_contexts.first.admission_span.id).to eq dynamic_spans.first.id
        expect(trace_messages).to include(
          "di: moved span probe span-1 outside the other method probes on HookTestClass.hook_test_method",
        )
      end

      it "gives the log probe the source location of the probed method" do
        method_location = HookTestClass.instance_method(:hook_test_method).source_location
        install(span_probe("span-1"), span_responder)
        install(log_probe("log-1"), log_responder)

        HookTestClass.new.hook_test_method

        top_frame = log_contexts.first.caller_locations.first
        expect([top_frame.path, top_frame.lineno]).to eq method_location
      end

      it "keeps the installed method probe count" do
        expect do
          install(span_probe("span-1"), span_responder)
          install(log_probe("log-1"), log_responder)
        end.to change { Datadog::DI.instrumented_count(:method) }.by(2)
      end
    end

    context "with a log probe installed before the span probe" do
      it "runs the log probe inside the span" do
        install(log_probe("log-1"), log_responder)
        install(span_probe("span-1"), span_responder)

        tracer.trace("request") { HookTestClass.new.hook_test_method }

        expect(log_contexts.first.admission_span.id).to eq dynamic_spans.first.id
      end
    end

    context "with several span probes" do
      it "encloses the spans of the later span probes in the span of the span probe installed first" do
        first = install(span_probe("span-first"), span_responder)
        second = install(span_probe("span-second"), span_responder)
        install(log_probe("log-1"), log_responder)

        tracer.trace("request") { HookTestClass.new.hook_test_method }

        spans_by_probe_id = dynamic_spans.to_h { |span| [span.get_tag("debugger.probeid"), span] }
        request_span = written_spans.find { |span| span.name == "request" }
        expect(spans_by_probe_id.fetch("span-first").parent_id).to eq request_span.id
        expect(spans_by_probe_id.fetch("span-second").parent_id).to eq spans_by_probe_id.fetch("span-first").id
        expect(log_contexts.first.admission_span.id).to eq spans_by_probe_id.fetch("span-second").id
        expect(finished_probes).to eq [second, first]
      end
    end

    context "with a span probe on a module that two classes prepend, and a log probe installed on one of the classes" do
      before do
        shared_module = Module.new do
          def shared_method
            42
          end
        end
        stub_const("SpanProbeSharedModule", shared_module)
        install(span_probe("span-1", type_name: "SpanProbeSharedModule", method_name: "shared_method"), span_responder)
        stub_const("SpanProbeFirstConsumer", Class.new { prepend shared_module })
        stub_const("SpanProbeSecondConsumer", Class.new { prepend shared_module })
        install(log_probe("log-1", type_name: "SpanProbeFirstConsumer", method_name: "shared_method"), log_responder)
      end

      it "creates the span of the span probe on the calls of both classes" do
        expect(SpanProbeFirstConsumer.new.shared_method).to eq 42
        expect(SpanProbeSecondConsumer.new.shared_method).to eq 42

        expect(dynamic_spans.length).to eq 2
        expect(log_contexts.length).to eq 1
      end
    end

    context "with a span probe removed" do
      it "keeps running the other probes of the method without the removed probe's span" do
        span = install(span_probe("span-1"), span_responder)
        install(log_probe("log-1"), log_responder)

        instrumenter.unhook(span)
        installed_probes.delete(span)
        tracer.trace("request") { HookTestClass.new.hook_test_method }

        expect(dynamic_spans).to be_empty
        expect(log_contexts.first.admission_span.name).to eq "request"
      end
    end
  end
end

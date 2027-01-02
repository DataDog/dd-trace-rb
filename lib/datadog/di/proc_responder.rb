# frozen_string_literal: true

module Datadog
  module DI
    # An adapter to convert procs to responders.
    #
    # Used in test suite and benchmarks.
    #
    # @api private
    class ProcResponder
      def initialize(executed_proc, failed_proc = nil, recorded_proc: nil, span_finished_proc: nil)
        @executed_proc = executed_proc
        @failed_proc = failed_proc
        @recorded_proc = recorded_proc
        @span_finished_proc = span_finished_proc
      end

      attr_reader :executed_proc
      attr_reader :failed_proc
      attr_reader :recorded_proc

      # The proc that {#probe_span_finished_callback} calls, or nil when the
      # responder serves no span probe.
      # @return [Proc, nil]
      attr_reader :span_finished_proc

      def probe_executed_callback(context)
        executed_proc.call(context)
      end

      def probe_expression_evaluation_failed_callback(context, _expr, exc)
        if failed_proc.nil?
          raise NotImplementedError, "Failed proc not provided"
        end

        failed_proc.call(context, exc)
      end

      def probe_metric_recorded_callback(probe)
        if recorded_proc.nil?
          raise NotImplementedError, "Recorded proc not provided"
        end

        recorded_proc.call(probe)
      end

      # Calls the span finished proc with the probe whose span finished.
      #
      # @param probe [Probe] the span probe whose span finished
      # @return [void]
      # @raise [NotImplementedError] when the responder has no span finished proc
      def probe_span_finished_callback(probe)
        if span_finished_proc.nil?
          raise NotImplementedError, "Span finished proc not provided"
        end

        span_finished_proc.call(probe)
      end

      def probe_disabled_callback(probe, duration)
        raise NotImplementedError
      end
    end
  end
end

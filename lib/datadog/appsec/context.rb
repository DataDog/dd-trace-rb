# frozen_string_literal: true

require_relative "counter_sampler"
require_relative "metrics"
require_relative "security_event"

module Datadog
  module AppSec
    # Request-bound context providing threat detection interface.
    #
    # Activated at the start of a request (see `Contrib::Rack::RequestMiddleware`)
    # and shared across all instrumentations within that request's lifecycle.
    #
    # Accumulates security events, metrics, and state needed for coordinated
    # threat detection.
    #
    # @api private
    class Context
      # Steep: https://github.com/soutaro/steep/issues/1880
      ActiveContextError = Class.new(StandardError) # steep:ignore IncompatibleAssignment

      # TODO: add delegators for active trace span
      attr_reader :trace, :span, :metrics

      # Shared mutable storage for counters, flags, and data accumulated during
      # the request's lifecycle.
      #
      # NOTE: This attribute is a subject to change, but in a current form
      #       it's a `Hash`-like structure.
      attr_reader :state

      # Sampler for downstream HTTP request/response body analysis.
      attr_reader :downstream_body_sampler

      class << self
        def activate(context)
          raise ArgumentError, "not a Datadog::AppSec::Context" unless context.instance_of?(Context)
          raise ActiveContextError, "another context is active, nested contexts are not supported" if active

          # NOTE: Activation makes the caller a member, so a caller that only
          #       activates and deactivates never has to call `attach`
          context.attach
          Thread.current[Ext::ACTIVE_CONTEXT_KEY] = context
        end

        def deactivate
          active&.detach
        ensure
          Thread.current[Ext::ACTIVE_CONTEXT_KEY] = nil
        end

        def active
          context = Thread.current[Ext::ACTIVE_CONTEXT_KEY]
          context if context && !context.finalized?
        end
      end

      def initialize(trace, span, waf_runner)
        @trace = trace
        @span = span
        @waf_runner = waf_runner
        @mutex = Mutex.new
        @attached_count = 0
        @finalized = false
        @metrics = Metrics::Collector.new
        @downstream_body_sampler = CounterSampler.new(
          Datadog.configuration.appsec.api_security.downstream_body_analysis.sample_rate,
        )
        @state = {
          events: [],
          interrupted: false,
          downstream_body_analyzed_count: 0,
        }
      end

      def run_waf(evaluation_data, timeout = WAF::LibDDWAF::DDWAF_RUN_TIMEOUT)
        result = @waf_runner.run(evaluation_data, timeout)

        Metrics::Telemetry.report_waf_error(result, ruleset_version: waf_runner_ruleset_version)
        @metrics.record_waf(result)
        result
      end

      def run_rasp(type, evaluation_data, timeout = WAF::LibDDWAF::DDWAF_RUN_TIMEOUT, phase: nil)
        result = @waf_runner.run(evaluation_data, timeout, persist: false)

        Metrics::Telemetry.report_rasp_error(result, type: type, ruleset_version: waf_runner_ruleset_version, phase: phase)
        Metrics::Telemetry.report_rasp(type, result, phase: phase)
        @metrics.record_rasp(result, type: type, phase: phase)

        result
      end

      def events
        @state[:events]
      end

      def catch_interrupt
        Kernel.catch(Ext::INTERRUPT) do
          yield
          return false
        end

        true
      end

      def interrupt!(action_params)
        @mutex.synchronize do
          @state[:interrupted] = true
          @state[:interrupt_params] = action_params unless @state.key?(:interrupt_params)
        end

        throw(Ext::INTERRUPT, action_params)
      rescue UncaughtThrowError
        # NOTE: Without a catch up the stack, the throw raises into the host app
        Datadog.logger.warn("AppSec: request was interrupted outside of an interruption point, continuing execution")
      end

      def interrupted?
        @mutex.synchronize { @state[:interrupted] }
      end

      def mark_as_interrupted!
        @mutex.synchronize { @state[:interrupted] = true }
      end

      def waf_runner_ruleset_version
        @waf_runner.ruleset_version
      end

      def waf_runner_known_addresses
        @waf_runner.waf_addresses
      end

      def extract_schema!
        evaluation_data = {"waf.context.processor" => {"extract-schema" => true}}
        waf_result = run_waf(evaluation_data, Datadog.configuration.appsec.waf_timeout)
        security_event = AppSec::SecurityEvent.new(waf_result, trace: trace, span: span)

        @state[:schema_extracted] = security_event.schema?

        events.push(security_event)
      end

      def export_metrics
        return if @span.nil?

        Metrics::Exporter.export_waf_metrics(@metrics.waf, @span)
        Metrics::Exporter.export_rasp_metrics(@metrics.rasp, @span)
        Metrics::Exporter.export_downstream_response_metrics(@metrics.downstream_responses, @span)
      end

      def export_request_telemetry
        return if @trace.nil?

        Metrics::TelemetryExporter.export_waf_request_metrics(@metrics.waf, self)
        Metrics::TelemetryExporter.export_api_security_metrics(self)
      end

      def attach
        @mutex.synchronize do
          return false if @finalized

          @attached_count += 1
        end

        true
      end

      def detach
        @mutex.synchronize do
          return if @attached_count.zero?

          @attached_count -= 1
          return unless @attached_count.zero?

          @finalized = true
        end

        @waf_runner.finalize!
      rescue => e
        AppSec.telemetry.report(e, description: "AppSec: Failed to finalize context")
      end

      def finalized?
        @mutex.synchronize { @finalized }
      end

      def shared?
        @mutex.synchronize { @attached_count > 1 }
      end
    end
  end
end

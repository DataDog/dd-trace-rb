# frozen_string_literal: true

require_relative "transport"
require_relative "transport/agentless"
require_relative "evaluation_engine"
require_relative "../core/utils/time"
require_relative "configuration/source"
require_relative "exposures/buffer"
require_relative "exposures/worker"
require_relative "exposures/deduplicator"
require_relative "exposures/reporter"
require_relative "metrics/flag_eval_metrics"
require_relative "flag_evaluation/writer"
require_relative "hooks/flag_eval_metrics_hook"
require_relative "hooks/flag_eval_evp_hook"
require_relative "hooks/span_enrichment_hook"
require_relative "hooks/debug_logging_hook"
require_relative "hooks/exposure_logging_hook"

module Datadog
  module OpenFeature
    # This class is the entry point for the OpenFeature component
    class Component
      CONFIGURATION_READY = :ready
      CONFIGURATION_TIMEOUT = :timeout
      CONFIGURATION_SHUTDOWN = :shutdown
      CONFIGURATION_CHANGED = :changed
      CONFIGURATION_LOST = :lost

      attr_reader :engine, :flag_eval_metrics_hook, :flag_eval_evp_hook, :span_enrichment_hook

      def self.build(settings, agent_settings, resolution:, on_configuration_change:, logger:, telemetry:)
        return unless resolution.enabled?

        unless ["ruby", "truffleruby"].include?(RUBY_ENGINE)
          message = "OpenFeature could not be enabled as MRI is required, " \
            "but running on #{RUBY_ENGINE.inspect}"

          logger.warn(message)
          return
        end

        if (libdatadog_api_failure = Core::LIBDATADOG_API_FAILURE)
          message = "OpenFeature could not be enabled as `libdatadog` is not loaded: " \
            "#{libdatadog_api_failure.inspect}. For help solving this issue, " \
            "please contact Datadog support at https://docs.datadoghq.com/help/."

          logger.warn(message)
          return
        end

        new(
          settings,
          agent_settings,
          resolution: resolution,
          on_configuration_change: on_configuration_change,
          logger: logger,
          telemetry: telemetry,
        )
      end

      def initialize(settings, agent_settings, logger:, telemetry:, on_configuration_change: nil,
        resolution: Configuration::Source.resolve(settings))
        if resolution.source == Configuration::Source::AGENTLESS
          @event_transport = Transport::Agentless.new(
            agent_settings: agent_settings, site: settings.site, api_key: settings.api_key, logger: logger,
          )
        end
        transport = @event_transport || Transport::HTTP.build(agent_settings: agent_settings, logger: logger)
        @worker = Exposures::Worker.new(settings: settings, transport: transport, telemetry: telemetry, logger: logger)

        @engine = EvaluationEngine.new(telemetry: telemetry, logger: logger)

        @telemetry = telemetry
        @logger = logger
        @settings = settings
        @agent_settings = agent_settings
        @on_configuration_change = on_configuration_change
        @exposure_logging_hook_mutex = Mutex.new
        @exposure_logging_hook = create_exposure_logging_hook
        @flag_eval_metrics_hook = create_flag_eval_metrics_hook
        @flag_eval_evp_hook = create_flag_eval_evp_hook
        @span_enrichment_hook = create_span_enrichment_hook
        @debug_logging_hook = nil

        @configuration_mutex = Mutex.new
        @reconfiguration_mutex = Mutex.new
        @configuration_condition = ConditionVariable.new
        @configuration_received = false
        @configuration_shutdown = false

        @engine.warn_raw_data_logging
      end

      # Without notify, providers get no event and the caller gets it back: a handover seed repeats configuration
      # providers already have, and agentless delivery saves the payload before it notifies them.
      def reconfigure!(configuration, notify: true)
        event = @reconfiguration_mutex.synchronize do
          return if configuration_shutdown?

          @engine.reconfigure!(configuration)

          @configuration_mutex.synchronize do
            return if @configuration_shutdown

            previously_received = @configuration_received
            @configuration_received = !configuration.nil?
            @configuration_condition.broadcast

            if @configuration_received
              previously_received ? CONFIGURATION_CHANGED : CONFIGURATION_READY
            elsif previously_received
              CONFIGURATION_LOST
            end
          end
        end

        return event unless notify

        @on_configuration_change&.call(event) if event
        nil
      end

      # Retried until the OpenFeature SDK loads, since Remote Configuration can build this component first.
      # Built at most once: each hook owns an exposure cache, and two caches would send repeats.
      def exposure_logging_hook
        hook = @exposure_logging_hook
        return hook if hook

        @exposure_logging_hook_mutex.synchronize { @exposure_logging_hook ||= create_exposure_logging_hook }
      end

      # Checked per evaluation so the SDK skips hook dispatch unless debug logging is on. Built lazily
      # because Remote Configuration can build this component before the OpenFeature SDK loads.
      def debug_logging_hook
        return unless @logger.debug?

        @engine.warn_raw_data_logging
        @debug_logging_hook ||= create_debug_logging_hook
      end

      def initialization_deadline
        Core::Utils::Time.get_time + @settings.feature_flags.initialization_timeout_ms / 1000.0
      end

      def wait_for_configuration(deadline = initialization_deadline, &cancelled)
        @logger.debug do
          remaining_ms = [((deadline - Core::Utils::Time.get_time) * 1000).round, 0].max
          "Feature Flags: waiting up to #{remaining_ms}ms for configuration"
        end

        @configuration_mutex.synchronize do
          loop do
            return CONFIGURATION_SHUTDOWN if @configuration_shutdown || cancelled&.call
            return CONFIGURATION_READY if @configuration_received

            remaining = deadline - Core::Utils::Time.get_time
            return CONFIGURATION_TIMEOUT unless remaining.positive?

            @configuration_condition.wait(@configuration_mutex, remaining)
          end
        end
      end

      def wake_configuration_waiters
        @configuration_mutex.synchronize { @configuration_condition.broadcast }
        nil
      end

      def configuration_received?
        @configuration_mutex.synchronize { @configuration_received }
      end

      def shutdown!
        @configuration_mutex.synchronize do
          @configuration_shutdown = true
          @configuration_condition.broadcast
        end

        @event_transport&.shutdown!(timeout: 5)
        @flag_eval_evp_writer&.request_stop
        @worker.graceful_shutdown
        @flag_eval_evp_writer&.stop
        @event_transport&.close
        # Symmetric teardown: drop any accumulated span-enrichment state and
        # subscriptions (Ruby CLAUDE.md mandates closing resources).
        @span_enrichment_hook&.shutdown
      end

      private

      def configuration_shutdown?
        @configuration_mutex.synchronize { @configuration_shutdown }
      end

      def create_exposure_logging_hook
        return unless Hooks::ExposureLoggingHook.available?

        reporter = Exposures::Reporter.new(
          @worker,
          logger: @logger,
          datadog_logging_enabled: @settings.feature_flags.exposures_datadog_logging_enabled,
        )
        Hooks::ExposureLoggingHook.new(reporter, telemetry: @telemetry, logger: @logger)
      end

      def create_flag_eval_metrics_hook
        return unless Hooks::FlagEvalMetricsHook.available?

        metrics = Metrics::FlagEvalMetrics.new(telemetry: @telemetry, logger: @logger)
        Hooks::FlagEvalMetricsHook.new(metrics)
      end

      # Killswitch: DD_FLAGGING_EVALUATION_COUNTS_ENABLED (default on) gates only the EVP path.
      # Read through the datadog config registry, not raw ENV.
      def create_flag_eval_evp_hook
        return unless @settings.open_feature.evaluation_counts_enabled
        return unless Hooks::FlagEvalEVPHook.available?

        evp_transport = @event_transport || Transport::HTTP.build_flagevaluations(
          agent_settings: @agent_settings,
          logger: @logger,
        )
        @flag_eval_evp_writer = FlagEvaluation::Writer.new(transport: evp_transport, logger: @logger, telemetry: @telemetry)
        Hooks::FlagEvalEVPHook.new(@flag_eval_evp_writer)
      end

      # Construct the span-enrichment hook only when the opt-in gate is on, so
      # there is no idle per-span overhead when disabled.
      def create_span_enrichment_hook
        return unless @settings.open_feature.span_enrichment_enabled

        store = Hooks::SpanEnrichmentHook::SpanEnrichmentStateStore.new
        Hooks::SpanEnrichmentHook.new(store, logger: @logger)
      end

      def create_debug_logging_hook
        return unless Hooks::DebugLoggingHook.available?

        Hooks::DebugLoggingHook.new(@logger)
      end
    end
  end
end

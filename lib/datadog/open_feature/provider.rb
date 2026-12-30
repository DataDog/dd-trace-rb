# frozen_string_literal: true

require_relative "ext"
require_relative "../open_feature"
require_relative "configuration/flag_selection"
require_relative "../core/utils/time"
require_relative "../core/utils/only_once"
require_relative "hooks/evaluation_telemetry_opt_out_hook"
require_relative "split_features"
require_relative "exposure_hook"
require_relative "exposure_resolution_details"
require "open_feature/sdk"

module Datadog
  module OpenFeature
    # OpenFeature feature flagging provider backed by Datadog configuration delivery.
    #
    # Requires openfeature-sdk >= 0.5.1: exposures, evaluation counts and metrics are sent from provider
    # hooks, and earlier releases run no hooks.
    #
    # Hook lifecycle note: FlagEvalEVPHook is returned from #hooks so EVP uses the SDK-final
    # EvaluationDetails. This matches FlagEvalMetricsHook and records defaults/errors produced
    # by OpenFeature hook failures or post-provider type validation.
    #
    # Implementation follows the OpenFeature contract of Provider SDK.
    # For details see:
    #   - https://github.com/open-feature/ruby-sdk/blob/v0.4.1/README.md#develop-a-provider
    #   - https://github.com/open-feature/ruby-sdk/blob/v0.4.1/lib/open_feature/sdk/provider/no_op_provider.rb
    #
    # In the example below you can see how to configure the OpenFeature SDK
    # https://github.com/open-feature/ruby-sdk to use the Datadog feature flags provider.
    #
    # Example:
    #
    #   Feature Flags use agentless configuration delivery by default. To use
    #   Remote Configuration delivery instead, configure the source explicitly.
    #
    #   ```ruby
    #   # FILE: initializers/datadog.rb
    #   Datadog.configure do |config|
    #     config.remote.enabled = true
    #     config.feature_flags.configuration_source = "remote_config"
    #   end
    #   ```
    #
    #   And configure the OpenFeature SDK to use the Datadog feature flagging provider.
    #
    #   ```ruby
    #   # FILE: initializers/open_feature.rb
    #   require 'open_feature/sdk'
    #   require 'datadog/open_feature/provider'
    #
    #   OpenFeature::SDK.configure do |config|
    #     config.set_provider(Datadog::OpenFeature::Provider.new)
    #   end
    #   ```
    #
    #   Now you can create OpenFeature SDK client and use it to fetch feature flag values.
    #
    #   ```ruby
    #   client = OpenFeature::SDK.build_client
    #   context = OpenFeature::SDK::EvaluationContext.new('email' => 'john.doe@gmail.com')
    #
    #   client.fetch_string_value(
    #     flag_key: 'banner', default_value: 'Greetings!', evaluation_context: context
    #   )
    #   # => 'Welcome back!'
    #   ```
    class Provider
      include ::OpenFeature::SDK::Provider::EventEmitter

      NAME = Ext::PROVIDER_NAME
      INITIALIZATION_CANCELLED_MESSAGE = "Feature Flags provider initialization was cancelled by shutdown"
      HOOKS_UNSUPPORTED_MESSAGE = "Feature Flags: the installed openfeature-sdk does not run provider hooks, " \
        "so Datadog exposures and evaluation counts are not sent; upgrade openfeature-sdk to 0.5.1 or later"
      HOOKS_UNSUPPORTED_WARNING = Core::Utils::OnlyOnce.new

      attr_reader :metadata

      # @param evaluation_telemetry_enabled [Boolean] whether this provider sends flag evaluation events,
      #   records the feature_flag.evaluations metric and enriches spans.
      # @param exposures_enabled [Boolean] whether evaluations through this provider are exposures. When
      #   false, none is recorded, deduplicated, sent, or reported to ExposureHook as an exposure, so a later
      #   evaluation through a provider with exposures enabled still sends it, and enriched spans omit the subject.
      #   Neither option changes flag values or assignment. Each raises ArgumentError unless true or false.
      def initialize(
        experimentation_opt_out_mode: nil,
        enable_evaluation_telemetry_opt_out_parameter: nil,
        flag_selection: nil,
        evaluation_telemetry_enabled: true,
        exposures_enabled: true
      )
        mode = experimentation_opt_out_mode
        mode = Datadog.configuration.feature_flags.experimentation_opt_out_mode if mode.nil?
        # Preserve the requested policy if this provider is activated after configuration changes.
        @requested_experimentation_opt_out_mode = mode.to_s.dup.freeze
        @experimentation_opt_out_mode = if OpenFeature.enabled? && Core::LIBDATADOG_API_FAILURE.nil?
          resolve_experimentation_opt_out_mode(@requested_experimentation_opt_out_mode)
        end
        @enable_evaluation_telemetry_opt_out_parameter = case enable_evaluation_telemetry_opt_out_parameter
        when nil
          Datadog.configuration.feature_flags.evaluation_telemetry_per_subject_opt_out_enabled
        when true, false
          enable_evaluation_telemetry_opt_out_parameter
        else
          raise ArgumentError, "enable_evaluation_telemetry_opt_out_parameter expects true, false, or nil"
        end
        @evaluation_telemetry_enabled = validate_switch(:evaluation_telemetry_enabled, evaluation_telemetry_enabled)
        @exposures_enabled = validate_switch(:exposures_enabled, exposures_enabled)
        log_disabled_switches
        @flag_selection = Configuration::FlagSelection.canonicalize(flag_selection)
        @metadata = ::OpenFeature::SDK::Provider::ProviderMetadata.new(name: NAME).freeze
        @initialization_mutex = Mutex.new
        @initialization_condition = ConditionVariable.new
        @initializing = false
        @ready_recovery_pending = false
        @initialization_thread = nil
        @awaiting_ready_after_fork = false
        @initialization_failed = false
        @provider_error_observed = false
        @ready_pending = false
        @ready_dispatch_claimed = false
        @stale_emitted = false
        @stale_pending = false
        @error_handler = nil
        @initialization_ready_handler = nil
        @waiting_component = nil
        @shutdown = false
      end

      def init
        warn_if_hooks_unsupported
        @initialization_mutex.synchronize do
          raise INITIALIZATION_CANCELLED_MESSAGE if @shutdown

          @initializing = true
          @initialization_thread = Thread.current
          @awaiting_ready_after_fork = false
          @initialization_failed = false
          @provider_error_observed = false
          @ready_pending = false
          @ready_recovery_pending = false
          @ready_dispatch_claimed = false
          @stale_emitted = false
          @stale_pending = false
        end
        Datadog.logger.debug { "Feature Flags: provider initialization started" }
        ready_handler_installed = install_initialization_ready_handler

        component, failure = OpenFeature.activate_provider(self)
        cancel_initialization_if_shutdown!
        fail_initialization(component, failure || "Feature Flags component could not be activated") unless component

        @initialization_mutex.synchronize do
          raise INITIALIZATION_CANCELLED_MESSAGE if @shutdown

          @waiting_component = component
        end
        # A replacement component keeps this deadline, so Datadog.configure does not extend or shorten initialization.
        initialization_deadline = component.initialization_deadline
        # Shutdown publishes this flag through the component lock; taking our mutex here would invert lock order.
        wait_result = component.wait_for_configuration(initialization_deadline) { @shutdown }
        cancel_initialization_if_shutdown!
        # Datadog.configure replaces the component tree, so keep waiting on the replacement.
        while wait_result == Component::CONFIGURATION_SHUTDOWN
          replacement = reactivate_until(initialization_deadline)
          if replacement == Component::CONFIGURATION_TIMEOUT
            wait_result = Component::CONFIGURATION_TIMEOUT
            break
          end
          break unless replacement && !replacement.equal?(component)

          component = replacement #: Component
          @initialization_mutex.synchronize do
            raise INITIALIZATION_CANCELLED_MESSAGE if @shutdown

            @waiting_component = component
          end
          wait_result = component.wait_for_configuration(initialization_deadline) { @shutdown }
          cancel_initialization_if_shutdown!
        end

        case wait_result
        when Component::CONFIGURATION_READY
          end_initialization unless ready_handler_installed
          Datadog.logger.debug { "Feature Flags: provider initialized successfully" }
        when Component::CONFIGURATION_TIMEOUT
          message = "Feature Flags provider initialization timed out while waiting for configuration"
          if remote_configuration_not_polling?
            message += ": Remote Configuration polling starts with the first request through Datadog's Rack " \
              "middleware. With set_provider, the provider becomes ready when the flags arrive; raise " \
              "initialization_timeout_ms if the first request comes later, or use the agentless configuration " \
              "source in processes that serve no request"
          end
          Datadog.logger.error(message)
          fail_initialization(component, message)
        else
          fail_initialization(component, "Feature Flags provider initialization stopped before configuration arrived")
        end
      rescue
        prepare_initialization_failure(component) if @initialization_mutex.synchronize { @initializing }
        raise
      ensure
        @initialization_mutex.synchronize do
          @waiting_component = nil
          # The SDK still owes READY after init returns; the initializing thread owns that dispatch.
          @initialization_thread = nil unless @initializing
        end
      end

      def shutdown
        configuration = @configuration
        # @type var error_handler: Provider::provider_event_handler?
        error_handler = nil
        # @type var initialization_ready_handler: Provider::provider_event_handler?
        initialization_ready_handler = nil
        waiting_component = nil #: Component?
        @initialization_mutex.synchronize do
          return if @shutdown

          @shutdown = true
          @initializing = false
          @ready_recovery_pending = false
          @initialization_condition.broadcast
          @initialization_thread = nil
          error_handler = @error_handler
          initialization_ready_handler = @initialization_ready_handler
          waiting_component = @waiting_component
          @error_handler = nil
          @initialization_ready_handler = nil
        end

        waiting_component&.wake_configuration_waiters
        configuration&.remove_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR, error_handler) if error_handler
        if initialization_ready_handler
          configuration&.remove_handler(
            ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY,
            initialization_ready_handler,
          )
        end
        OpenFeature.deactivate_provider(self)
        Datadog.logger.debug { "Feature Flags: provider shut down" }
      end

      def hooks
        component = Datadog.send(:components).open_feature
        # The exposure hook and its cache are shared by every provider, so a provider with exposures
        # disabled must not run it: its evaluations would suppress another provider's exposures.
        exposure_hook = component&.exposure_logging_hook if @exposures_enabled

        [exposure_hook, *telemetry_hooks(component), component&.debug_logging_hook].compact
      end

      def fetch_boolean_value(flag_key:, default_value:, evaluation_context: nil)
        evaluate(flag_key, default_value: default_value, expected_type: :boolean, evaluation_context: evaluation_context)
      end

      def fetch_string_value(flag_key:, default_value:, evaluation_context: nil)
        evaluate(flag_key, default_value: default_value, expected_type: :string, evaluation_context: evaluation_context)
      end

      def fetch_number_value(flag_key:, default_value:, evaluation_context: nil)
        evaluate(flag_key, default_value: default_value, expected_type: :number, evaluation_context: evaluation_context)
      end

      def fetch_integer_value(flag_key:, default_value:, evaluation_context: nil)
        evaluate(flag_key, default_value: default_value, expected_type: :integer, evaluation_context: evaluation_context)
      end

      def fetch_float_value(flag_key:, default_value:, evaluation_context: nil)
        evaluate(flag_key, default_value: default_value, expected_type: :float, evaluation_context: evaluation_context)
      end

      def fetch_object_value(flag_key:, default_value:, evaluation_context: nil)
        evaluate(flag_key, default_value: default_value, expected_type: :object, evaluation_context: evaluation_context)
      end

      private

      attr_reader :flag_selection

      def telemetry_hooks(component)
        return [] unless @evaluation_telemetry_enabled

        metrics_hook = component&.flag_eval_metrics_hook
        evp_hook = component&.flag_eval_evp_hook
        if @enable_evaluation_telemetry_opt_out_parameter
          evp_hook = Hooks::EvaluationTelemetryOptOutHook.new(evp_hook) if evp_hook
        end

        [metrics_hook, evp_hook].compact
      end

      def validate_switch(name, option)
        return option if option == true || option == false

        raise ArgumentError, "#{name} expects true or false"
      end

      def log_disabled_switches
        return if @evaluation_telemetry_enabled && @exposures_enabled

        Datadog.logger.debug do
          "Feature Flags: provider evaluation telemetry #{@evaluation_telemetry_enabled ? "enabled" : "disabled"}, " \
            "exposures #{@exposures_enabled ? "enabled" : "disabled"}"
        end
      end

      def warn_if_hooks_unsupported
        return if defined?(::OpenFeature::SDK::Hooks::HookExecutor)

        HOOKS_UNSUPPORTED_WARNING.run { Datadog.logger.warn(HOOKS_UNSUPPORTED_MESSAGE) }
      end

      def after_fork(component)
        handler = @initialization_mutex.synchronize do
          return if @shutdown || @initialization_thread&.alive?
          # A timed-out provider recovers through the SDK's PROVIDER_ERROR, which the parent dispatches.
          awaiting_error_dispatch = @initialization_failed && !@provider_error_observed
          return unless @initializing || awaiting_error_dispatch

          @initializing = false
          @initialization_failed = false
          @ready_pending = false
          @ready_recovery_pending = false
          @initialization_condition.broadcast
          @initialization_thread = nil
          @waiting_component = nil
          @awaiting_ready_after_fork = true
          @stale_pending = false
          previous_handler = @initialization_ready_handler
          @initialization_ready_handler = nil
          previous_handler
        end
        if handler
          @configuration&.remove_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, handler)
        end
        configuration_changed(Component::CONFIGURATION_READY) if component&.configuration_received?
      end

      # Initialization ends after the SDK marks the provider ready, or when it fails or is cancelled.
      # A timed-out provider that received flags still owes the SDK the READY that recovers it.
      def wait_for_initialization(timeout_seconds)
        deadline = Core::Utils::Time.get_time + timeout_seconds
        @initialization_mutex.synchronize do
          while @initializing || @ready_recovery_pending
            remaining = deadline - Core::Utils::Time.get_time
            return false unless remaining.positive?

            @initialization_condition.wait(@initialization_mutex, remaining)
          end
        end
        true
      end

      def end_ready_recovery
        @initialization_mutex.synchronize do
          @ready_recovery_pending = false
          @initialization_condition.broadcast
        end
      end

      def end_initialization
        @initialization_mutex.synchronize do
          @initializing = false
          @initialization_condition.broadcast
        end
      end

      def remote_configuration_not_polling?
        components = Datadog.send(:components, allow_initialization: false)
        return false unless components

        components.send(:open_feature_activation)&.delivery_source == Configuration::Source::REMOTE_CONFIG &&
          !components.remote&.started?
      end

      # Datadog.configure holds its lock while the replacement starts, so a stalled startup must not hold
      # initialization past its deadline. A lookup that times out finishes on its own once the lock is released.
      def reactivate_until(deadline)
        remaining = deadline - Core::Utils::Time.get_time
        return Component::CONFIGURATION_TIMEOUT unless remaining.positive?

        lookup = Thread.new do
          OpenFeature.reactivate_provider(self)
        # A lookup that fails after the timeout has no caller, and Thread.abort_on_exception would re-raise its
        # error in the main thread.
        rescue => e
          e
        end
        lookup.name = "Datadog::OpenFeature::Provider#reactivate_until"
        lookup.report_on_exception = false
        return Component::CONFIGURATION_TIMEOUT unless lookup.join(remaining)

        result = lookup.value
        raise result if result.is_a?(StandardError)

        result
      end

      def fail_initialization(component, message)
        prepare_initialization_failure(component)
        cancel_initialization_if_shutdown!
        # Non-blocking set_provider surfaces this only as a PROVIDER_ERROR event.
        Datadog.logger.debug { "Feature Flags: provider failed to initialize: #{message}" }
        raise message.to_s
      end

      def prepare_initialization_failure(component)
        cancelled, initialization_ready_handler = @initialization_mutex.synchronize do
          handler = @initialization_ready_handler
          @initialization_ready_handler = nil
          @stale_pending = false
          @initializing = false
          @initialization_condition.broadcast
          @initialization_thread = nil
          if @shutdown
            [true, handler]
          else
            @initialization_failed = true
            @ready_pending ||= !!component&.configuration_received?
            @ready_recovery_pending = @ready_pending
            [false, handler]
          end
        end
        if initialization_ready_handler
          @configuration&.remove_handler(
            ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY,
            initialization_ready_handler,
          )
        end
        return if cancelled

        install_error_handler
      end

      def cancel_initialization_if_shutdown!
        cancelled = @initialization_mutex.synchronize do
          if @shutdown
            @initializing = false
            @initialization_condition.broadcast
          end
          @shutdown
        end
        raise INITIALIZATION_CANCELLED_MESSAGE if cancelled
      end

      def shutdown?
        @initialization_mutex.synchronize { @shutdown }
      end

      def install_initialization_ready_handler
        configuration = @configuration
        return false unless configuration

        handler = @initialization_mutex.synchronize do
          return false if @shutdown
          return true if @initialization_ready_handler

          @initialization_ready_handler = ->(details) { provider_ready(details) }
        end
        configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, handler)

        cancelled = @initialization_mutex.synchronize { @shutdown }
        configuration.remove_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, handler) if cancelled
        return false if cancelled

        true
      end

      def install_error_handler
        configuration = @configuration
        return unless configuration

        handler = @initialization_mutex.synchronize do
          return if @shutdown

          @error_handler ||= ->(details) { provider_error(details) }
        end
        configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR, handler)

        cancelled = @initialization_mutex.synchronize { @shutdown }
        configuration.remove_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR, handler) if cancelled
      end

      def provider_error(_details)
        configuration = @configuration
        return unless configuration
        return unless configuration.send(:provider_state, self) == ::OpenFeature::SDK::ProviderState::ERROR

        emit_ready = @initialization_mutex.synchronize do
          if @shutdown
            false
          else
            @provider_error_observed = true
            if @ready_pending && !@ready_dispatch_claimed
              @ready_dispatch_claimed = true
            else
              false
            end
          end
        end
        return unless emit_ready

        emit_claimed_ready
        end_ready_recovery
      end

      def provider_ready(_details)
        configuration = @configuration
        return unless configuration
        return unless configuration.send(:provider_state, self) == ::OpenFeature::SDK::ProviderState::READY

        handler, emit_stale = @initialization_mutex.synchronize do
          handler = @initialization_ready_handler
          @initialization_ready_handler = nil
          @initializing = false
          @initialization_condition.broadcast
          @initialization_thread = nil
          if @stale_pending && !@shutdown
            @stale_pending = false
            @stale_emitted = true
            [handler, true]
          else
            [handler, false]
          end
        end
        configuration.remove_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, handler) if handler
        emit_state_event(::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE) if emit_stale
      end

      def configuration_changed(event)
        ready_claimed = false
        event_type = @initialization_mutex.synchronize do
          if @shutdown
            nil
          elsif event == Component::CONFIGURATION_READY
            if @initializing
              @ready_pending = true
              @stale_pending = false
              nil
            elsif @awaiting_ready_after_fork
              @awaiting_ready_after_fork = false
              @stale_emitted = false
              ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY
            elsif @initialization_failed && !@provider_error_observed
              @stale_emitted = false
              @ready_pending = true
              @ready_recovery_pending = true
              nil
            elsif @stale_emitted
              @stale_emitted = false
              ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY
            elsif @initialization_failed
              if @provider_error_observed && !@ready_dispatch_claimed
                @ready_dispatch_claimed = true
                ready_claimed = true
              else
                @ready_pending = true
              end
              nil
            end
          elsif event == Component::CONFIGURATION_CHANGED && !@initializing
            ::OpenFeature::SDK::ProviderEvent::PROVIDER_CONFIGURATION_CHANGED
          elsif event == Component::CONFIGURATION_LOST
            @ready_pending = false
            @ready_recovery_pending = false
            @initialization_condition.broadcast
            if @initializing
              @stale_pending = true
              nil
            else
              @stale_emitted = true
              ::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE
            end
          end
        end

        if ready_claimed
          emit_claimed_ready
        elsif event_type
          emit_state_event(event_type)
        end
      end

      # Datadog.configure can kill the poller before the SDK records READY, so the claim is released for the
      # replacement's READY. A delivered READY keeps it, even after its handlers moved the provider to STALE.
      def emit_claimed_ready
        dispatched = false
        begin
          emit_state_event(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY)
          dispatched = true
        ensure
          if !dispatched && @configuration&.send(:provider_state, self) == ::OpenFeature::SDK::ProviderState::ERROR
            @initialization_mutex.synchronize do
              @ready_dispatch_claimed = false
              @ready_pending = true
            end
          end
        end
      end

      def emit_state_event(event_type)
        log_state_event(event_type)
        emit_event(event_type)
      end

      def log_state_event(event_type)
        logger = Datadog.logger
        logger.debug do
          availability = case event_type
          when ::OpenFeature::SDK::ProviderEvent::PROVIDER_READY
            "; configuration is available"
          when ::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE
            "; configuration is no longer available"
          end
          "Feature Flags: provider emitted #{event_type}#{availability}"
        end
      end

      def evaluate(flag_key, default_value:, expected_type:, evaluation_context:)
        # Stamp evaluation entry time once, here on the eval thread. The EVP path uses this for
        # accurate first/last_evaluation bounds instead of a later hook-fire clock read.
        eval_time_ms = (Core::Utils::Time.now.to_f * 1000).to_i
        flag_meta = nil

        engine = OpenFeature.engine
        if engine.nil?
          log_component_not_configured(flag_key, expected_type)
          return component_not_configured_default(default_value, eval_time_ms)
        end

        result = fetch_engine_value(engine, flag_key, default_value, expected_type, evaluation_context)

        span_hook = span_enrichment_hook if @evaluation_telemetry_enabled && !result.error?

        # Build metadata before branching so provider-returned details carry eval-entry time.
        flag_meta = build_flag_metadata(result, eval_time_ms, span_enrichment: !span_hook.nil?)

        record_dependency_evaluations(result, evaluation_context, eval_time_ms, span_enrichment: !span_hook.nil?)

        if result.error?
          return sdk_error_details(default_value, result.error_code, result.error_message, result.reason, flag_meta)
        end

        # Drive APM span enrichment directly from the evaluation path. This is the only reliable
        # way to attach `ffe_*` tags across all supported OpenFeature SDK versions, since older
        # SDKs do not dispatch provider hooks. Guarded so enrichment can never break evaluation.
        if @evaluation_telemetry_enabled && !evaluation_telemetry_opted_out?(evaluation_context)
          enrich_span(flag_key, result, evaluation_context, span_hook)
        end

        details = sdk_success_details(result, flag_meta)
        details.pending_exposures = pending_exposures(result, flag_key, evaluation_context)
        details
      rescue => e
        error_message = "#{e.class}: #{e.message}"
        error_result = Datadog::OpenFeature::ResolutionDetails.build_error(
          value: default_value,
          error_code: Ext::GENERAL,
          error_message: error_message,
        )
        error_flag_meta = flag_meta
        error_flag_meta ||= build_flag_metadata(
          error_result, eval_time_ms || (Core::Utils::Time.now.to_f * 1000).to_i,
        )

        sdk_error_details(default_value, Ext::GENERAL, error_message, Ext::ERROR, error_flag_meta)
      end

      def pending_exposures(result, flag_key, evaluation_context)
        # Application hooks can mutate SDK values and context before exposures are committed.
        snapshot = snapshot_exposure_result(result)
        key = flag_key.dup
        context = if evaluation_context
          fields = evaluation_context.fields.transform_values { |value| value.is_a?(String) ? value.dup : value }
          ::OpenFeature::SDK::EvaluationContext.new(**fields)
        end
        exposures = (snapshot.dependency_evaluations || []).each_with_object([]) do |(dependency_key, dependency, eligible), pending|
          pending << [dependency_key, dependency, context] if eligible && !dependency.error?
        end
        exposures << [key, snapshot, context]
      end

      def snapshot_exposure_result(result)
        snapshot = result.dup
        snapshot.variant = result.variant&.dup
        snapshot.allocation_key = result.allocation_key&.dup
        snapshot.dependency_evaluations = (result.dependency_evaluations || []).map do |key, dependency, eligible|
          [key.dup, snapshot_exposure_result(dependency), eligible]
        end
        snapshot
      end

      def record_dependency_evaluations(result, evaluation_context, eval_time_ms, span_enrichment: false)
        return unless @evaluation_telemetry_enabled
        return if result.dependency_evaluations.nil? || result.dependency_evaluations.empty?

        component = Datadog.send(:components).open_feature
        return unless component

        result.dependency_evaluations.each do |key, dependency, _eligible|
          metadata = build_flag_metadata(dependency, eval_time_ms, span_enrichment: span_enrichment)
          details = sdk_success_details(dependency, metadata)
          if dependency.error?
            details = sdk_error_details(dependency.value, dependency.error_code, dependency.error_message, dependency.reason, metadata)
          end
          evaluation_details = ::OpenFeature::SDK::EvaluationDetails.new(flag_key: key, resolution_details: details)
          opted_out = evaluation_telemetry_opted_out?(evaluation_context)
          unless opted_out
            capture_dependency_telemetry do
              component.flag_eval_evp_hook&.capture(key, evaluation_context, evaluation_details)
            end
          end
          capture_dependency_telemetry do
            component.flag_eval_metrics_hook&.capture(key, evaluation_details)
          end
        end
      # Best-effort prerequisite telemetry must not replace the root's result.
      rescue => e
        Datadog.logger.debug { "OpenFeature: prerequisite telemetry failed: #{e.class}" }
      end

      def capture_dependency_telemetry
        yield
      # A failed sink must not suppress other prerequisite observations.
      rescue => e
        Datadog.logger.debug { "OpenFeature: prerequisite telemetry capture failed: #{e.class}" }
      end

      def fetch_engine_value(engine, flag_key, default_value, expected_type, evaluation_context)
        mode = @experimentation_opt_out_mode ||= resolve_experimentation_opt_out_mode(@requested_experimentation_opt_out_mode)
        engine.fetch_value(
          flag_key,
          default_value: default_value,
          expected_type: expected_type,
          evaluation_context: evaluation_context,
          experimentation_opt_out_mode: mode,
        )
      end

      def resolve_experimentation_opt_out_mode(mode)
        normalized = mode.strip.downcase
        return :disabled if normalized.empty? || normalized == "disabled"

        case normalized
        when "immediate"
          unless Core::FeatureFlags::Configuration.method_defined?(:get_assignment_with_options)
            raise ArgumentError, "Immediate experimentation opt-out requires a libdatadog build with evaluation options"
          end
          :immediate
        when "future_experiments_only"
          unless Core::FeatureFlags::Configuration.method_defined?(:get_assignment_with_opt_out_mode)
            raise ArgumentError, "Future experimentation opt-out requires a libdatadog build with opt-out modes"
          end
          :future_experiments_only
        else
          raise ArgumentError, "Experimentation opt-out mode must be disabled, immediate, or future_experiments_only"
        end
      end

      def sdk_success_details(result, flag_meta)
        ExposureResolutionDetails.new(
          value: result.value,
          variant: result.variant,
          reason: result.reason,
          flag_metadata: flag_meta,
        )
      end

      def sdk_error_details(default_value, error_code, error_message, reason, flag_meta = {})
        ::OpenFeature::SDK::Provider::ResolutionDetails.new(
          value: default_value,
          error_code: error_code,
          error_message: error_message,
          reason: reason,
          flag_metadata: flag_meta,
        )
      end

      def build_flag_metadata(result, eval_time_ms, span_enrichment: false)
        metadata = result.flag_metadata&.dup || {}
        metadata[Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA] =
          metadata[Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA] == true
        allocation_key = result.allocation_key
        metadata[Ext::METADATA_ALLOCATION_KEY] = allocation_key if allocation_key && !allocation_key.empty?
        # Reporting only: the engine already selected the allocation from its configured do_log.
        if exposure?(result)
          metadata[Ext::METADATA_DO_LOG] = true
          serial_id = result.serial_id
          metadata[Ext::METADATA_SPLIT_SERIAL_ID] = serial_id unless serial_id.nil?
        elsif !@exposures_enabled
          # Exposure decisions stay disabled even when span enrichment needs the serial ID.
          metadata.delete(Ext::METADATA_DO_LOG)
          metadata.delete(Ext::METADATA_SPLIT_SERIAL_ID)
          metadata.delete(Ext::METADATA_EXPOSURE_CACHE_HIT)
        end
        features = result.features
        SplitFeatures.write(metadata, features) if features && !features.empty?

        serial_id = result.serial_id
        metadata[Ext::METADATA_SPLIT_SERIAL_ID] = serial_id if !serial_id.nil? && span_enrichment

        # Eval-time stamped at provider entry; the EVP hook reads 'dd.eval.timestamp_ms' for
        # accurate first/last_evaluation bounds (it falls back to hook-fire time when absent).
        metadata["dd.eval.timestamp_ms"] = eval_time_ms

        metadata
      end

      # Dispatch span enrichment from the evaluation path in a never-throw
      # wrapper. Reads the split serial id / do-log flag directly off the Datadog
      # `ResolutionDetails` struct and the targeting key off the built evaluation
      # context. A nil hook (gate off or component absent) is a no-op.
      def enrich_span(flag_key, result, evaluation_context, hook)
        return unless hook

        return unless Datadog::Tracing.active_trace

        hook.capture(
          flag_key: flag_key,
          variant: result.variant,
          value: result.value,
          serial_id: result.serial_id,
          do_log: exposure?(result),
          targeting_key: evaluation_context&.targeting_key,
        )
      rescue => e
        Datadog.logger.debug { "OpenFeature: span enrichment dispatch failed: #{e.class}: #{e.message}" }
      end

      def exposure?(result)
        @exposures_enabled && result.log? == true
      end

      def span_enrichment_hook
        Datadog.send(:components).open_feature&.span_enrichment_hook
      # Hook discovery must not replace a successful flag assignment.
      rescue => e
        Datadog.logger.debug { "OpenFeature: span enrichment dispatch failed: #{e.class}: #{e.message}" }
        nil
      end

      # No component means no DebugLoggingHook and no raw-data warning, so only non-raw fields are logged.
      def log_component_not_configured(flag_key, expected_type)
        logger = Datadog.logger
        logger.debug do
          "Feature Flags: provider returned the default value for #{flag_key.inspect} (type=#{expected_type}): " \
            "the Feature Flags component is not active; see the provider initialization logs " \
            "(error_code=#{Ext::PROVIDER_FATAL})"
        end
      end

      def evaluation_telemetry_opted_out?(evaluation_context)
        @enable_evaluation_telemetry_opt_out_parameter &&
          Hooks::EvaluationTelemetryOptOutHook.opted_out?(evaluation_context)
      end

      def component_not_configured_default(value, eval_time_ms)
        ::OpenFeature::SDK::Provider::ResolutionDetails.new(
          value: value,
          error_code: Ext::PROVIDER_FATAL,
          error_message: "Datadog's OpenFeature component must be configured",
          reason: Ext::ERROR,
          flag_metadata: {
            "dd.eval.timestamp_ms" => eval_time_ms,
            Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => false,
          },
        )
      end
    end
  end
end

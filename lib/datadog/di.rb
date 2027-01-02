# frozen_string_literal: true

require_relative "di/configuration"
require_relative "di/extensions"
require_relative "di/remote"

module Datadog
  # Namespace for Datadog dynamic instrumentation.
  #
  # @api private
  module DI
    INSTRUMENTED_COUNTERS_LOCK = Mutex.new

    # Captured at load time from Exception itself (not a subclass).
    # Used to bypass subclass overrides of backtrace_locations.
    #
    # This does NOT protect against monkeypatching Exception#backtrace_locations
    # before dd-trace-rb loads — in that case we'd capture the monkeypatch.
    # The practical threat model is customer subclasses overriding the method:
    #
    #   class MyError < StandardError
    #     def backtrace_locations; []; end
    #   end
    #
    # The UnboundMethod bypasses subclass overrides: bind(exception).call
    # always dispatches to the original Exception implementation.
    #
    # Note: if the subclass overrides #backtrace (not #backtrace_locations),
    # MRI's setup_exception skips storing the VM backtrace entirely — both
    # @bt and @bt_locations stay nil. In that case this UnboundMethod also
    # returns nil. See EXCEPTION_BACKTRACE comment for details.
    EXCEPTION_BACKTRACE_LOCATIONS = Exception.instance_method(:backtrace_locations)

    # Same UnboundMethod trick for Exception#backtrace (Array<String>).
    # Used as a fallback when backtrace_locations returns nil — which happens
    # when someone calls Exception#set_backtrace with an Array<String>.
    #
    # set_backtrace accepts Array<String> or nil. When called with strings,
    # it replaces the VM-level backtrace: backtrace returns the new strings,
    # but backtrace_locations returns nil because the VM cannot reconstruct
    # Location objects from formatted strings. This occurs in exception
    # wrapping patterns where a library catches an exception, creates a new
    # one, and copies the original's string backtrace onto it via
    # set_backtrace before re-raising.
    #
    # Ruby 3.4+ also allows set_backtrace(Array<Location>), which preserves
    # backtrace_locations — but older Rubies and most existing code use
    # the string form.
    #
    # Like EXCEPTION_BACKTRACE_LOCATIONS, this UnboundMethod bypasses
    # subclass overrides of #backtrace: bind(exception).call dispatches
    # to Exception#backtrace regardless of what the subclass defines.
    #
    # However, when a subclass overrides #backtrace, MRI's setup_exception
    # (eval.c) calls the override via rb_get_backtrace during raise. If it
    # gets a non-nil result, it skips storing the VM backtrace in @bt and
    # @bt_locations entirely. So the UnboundMethod bypasses the override
    # at dispatch but reads nil from @bt because the data was never stored.
    #
    # This constant is used as a fallback when backtrace_locations returns
    # nil. In the common set_backtrace-with-strings case, no subclass
    # override is involved and the fallback works. The only unrecoverable
    # case: a subclass overrides #backtrace, the exception is raised
    # normally, and set_backtrace is never called. Both @bt and
    # @bt_locations are nil — DI reports an empty stacktrace (type and
    # message are still reported).
    EXCEPTION_BACKTRACE = Exception.instance_method(:backtrace)

    class << self
      def enabled?
        Datadog.configuration.dynamic_instrumentation.enabled
      end

      # Returns a human-readable reason why dynamic instrumentation cannot run
      # under the given settings, or nil if all build-time preconditions are met.
      #
      # Single source of truth for the preconditions checked in
      # {Component.build} and reported back by {Remote.handle_rc_enablement}
      # when an implicit enablement signal arrives but the component was not
      # built at startup. Checks are ordered from most-actionable to
      # platform-constraint so the most useful reason wins.
      #
      # The settings argument is optional so the helper can be called from
      # contexts that don't have settings in scope (e.g. the RC handler).
      #
      # @param settings [Datadog::Core::Configuration::Settings]
      # @return [String, nil] reason string or nil when supported
      def unsupported_reason(settings = Datadog.configuration)
        # Symmetric to the respond_to?(:remote) guard below: in unusual
        # configurations (test doubles, partial Settings) the DI namespace
        # may be absent. Returning a reason here lets callers — most
        # importantly Remote.handle_rc_enablement — emit the customer-facing
        # warn instead of raising NoMethodError on the unguarded access at
        # line 92 (`settings.dynamic_instrumentation.internal.development`).
        unless settings.respond_to?(:dynamic_instrumentation)
          return "dynamic instrumentation settings are not available"
        end
        unless settings.respond_to?(:remote) && settings.remote.enabled
          return "Remote Configuration is not enabled. See https://docs.datadoghq.com/agent/remote_config"
        end
        unless settings.dynamic_instrumentation.internal.development
          if Datadog::Core::Environment::Execution.development?
            return "development environment detected"
          end
        end
        if (reason = unsupported_platform_reason)
          return reason
        end
        unless respond_to?(:exception_message)
          return "C extension is not available"
        end
        nil
      end

      # Whether the current Ruby runtime can run dynamic instrumentation:
      # MRI (CRuby) on Ruby 2.6 or later.
      #
      # @return [Boolean]
      def supported_runtime?
        unsupported_platform_reason.nil?
      end

      # Reason the current Ruby runtime cannot run dynamic instrumentation, or
      # nil when the platform is supported. Single source of truth for the
      # minimum-runtime definition, shared by {unsupported_reason} (which layers
      # the settings and C-extension checks on top) and {supported_runtime?}.
      #
      # @return [String, nil]
      private def unsupported_platform_reason
        if RUBY_ENGINE != "ruby"
          "MRI is required, but running on #{RUBY_ENGINE}"
        elsif Datadog::RubyVersion.is?("< 2.6")
          "Ruby 2.6+ is required, but running on #{RUBY_VERSION}"
        end
      end

      # Returns the tracer of the built component tree, or nil when tracing
      # is not loaded or the tree is not built. The component lookup skips
      # initialization because initialization would run from the customer's
      # call stack.
      #
      # @return [Datadog::Tracing::Tracer, nil]
      private def built_tracer
        if defined?(Datadog::Tracing)
          components = Datadog.send(:components, allow_initialization: false)
          components&.tracer
        end
      end

      # Returns the active APM trace, or nil when tracing is not loaded or
      # no trace is active.
      #
      # @return [Datadog::Tracing::TraceOperation, nil]
      def active_trace
        built_tracer&.active_trace
      end

      # Returns the active APM span, or nil when tracing is not loaded or no
      # span is active.
      #
      # @return [Datadog::Tracing::SpanOperation, nil]
      def active_span
        built_tracer&.active_span
      end

      # Starts a span through the tracer of the built component tree and
      # makes it the active span; the caller finishes the span. Returns nil
      # when tracing is not loaded, the tree is not built or the tracer is
      # disabled, because a disabled tracer writes none of the spans that it
      # creates.
      #
      # @param name [String] operation name of the span
      # @param id [Integer, nil] id of the span, or nil for an id that the
      #   tracer generates
      # @param resource [String, nil] resource of the span
      # @param tags [Hash{String => String}, nil] tags of the span
      # @return [Datadog::Tracing::SpanOperation, nil]
      def start_span(name, id:, resource:, tags:)
        tracer = built_tracer
        return unless tracer&.enabled

        tracer.trace(name, id: id, resource: resource, tags: tags)
      end

      # Returns a new span id for #start_span, or nil when tracing is not
      # loaded.
      #
      # @return [Integer, nil]
      def new_span_id
        Datadog::Tracing::Utils.next_id if defined?(Datadog::Tracing::Utils)
      end

      # Returns iseqs that correspond to loaded files (filtering out eval'd code).
      #
      # There are several types of iseqs returned by +all_iseqs+:
      #
      # 1. Eval'd code — these have a nil +absolute_path+ and are filtered out here.
      # 2. Whole-file iseqs — have +absolute_path+ set and +first_lineno+ of 0.
      #    Only available for a subset of loaded files (the full-file iseq may be
      #    garbage collected after loading completes). Easiest to work with since
      #    we just match the file path to the probe specification.
      # 3. Per-method iseqs — have +absolute_path+ set and +first_lineno+ > 0.
      #    Often the only iseqs available for third-party code. Require identifying
      #    the correct iseq containing the target line, which may involve examining
      #    the iseq's +trace_points+ since +define_method+ can create nested,
      #    non-contiguous line ranges.
      #
      # Note: the same line of code can appear in multiple iseqs (e.g. when
      # +define_method+ is used inside a method). DI treats this as an error
      # since a probe must resolve to exactly one code location.
      #
      # @return [Array<RubyVM::InstructionSequence>] iseqs with non-nil +absolute_path+
      def file_iseqs
        all_iseqs.select do |iseq|
          iseq.absolute_path
        end
      end

      # This method is called from DI Remote handler to issue DI operations
      # to the probe manager (add or remove probes).
      #
      # When DI Remote is executing, Datadog.components should be initialized
      # and we should be able to reference it to get to the DI component.
      #
      # Given that we need the current_component anyway for code tracker,
      # perhaps we should delete the +component+ method and just use
      # +current_component+ in all cases.
      def component
        Datadog.send(:components).dynamic_instrumentation
      end

      # Reports an evaluation timeout: increments the evaluation_timeouts
      # telemetry counter, emits the canonical guardrail skip metric for the
      # timeout, and logs at debug with the probe id, the evaluation kind and
      # the exception. Returns whether +exc+ was an evaluation timeout, so
      # callers can run timeout-specific follow-up.
      #
      # @param telemetry [Datadog::Core::Telemetry::Component, nil] component
      #   the counter increments through.
      # @param guardrails_telemetry [GuardrailsTelemetry] emitter for the
      #   canonical evaluation-timeout skip metric.
      # @param logger [DI::Logger] logger the timeout log writes through.
      # @param probe [Probe] the probe whose evaluation timed out.
      # @param kind [String] the evaluation kind, e.g. "condition",
      #   "capture expression" or "template".
      # @param exc [Exception] the exception raised by the evaluation.
      # @return [Boolean] whether the exception was an evaluation timeout.
      def report_evaluation_timeout(telemetry:, guardrails_telemetry:, logger:, probe:, kind:, exc:)
        return false unless exc.is_a?(DI::Error::EvaluationTimeout)
        telemetry&.inc(TELEMETRY_NAMESPACE, "evaluation_timeouts", 1)
        guardrails_telemetry.skipped(
          reason: GuardrailsTelemetry::Reason::EVALUATION_TIMEOUT,
          probe: probe,
        )
        logger.debug { "di: probe #{probe.id}: #{kind} evaluation timed out: #{exc.class}: #{exc.message}" }
        true
      end

      # Track how many outstanding instrumentations are in DI.
      #
      # It is hard to find the actual instrumentations - there is no
      # method provided by Ruby to list all trace points, and we would
      # need to manually track our instrumentation modules for method probes.
      # Plus, tracking the modules could create active references to
      # instrumentation, which is not desired.
      #
      # A simpler solution is to maintain a counter which is increased
      # whenever a probe is installed and decreased when a probe is removed.
      #
      # This counter does not include pending probes - being not installed,
      # those pose no concerns to customer applications.
      def instrumented_count(kind = nil)
        INSTRUMENTED_COUNTERS_LOCK.synchronize do
          if defined?(@instrumented_count)
            if kind
              validate_kind!(kind)
              @instrumented_count[kind] || 0
            else
              @instrumented_count.inject(0) do |sum, (_kind, count)|
                sum + count
              end
            end
          else
            0
          end
        end
      end

      def instrumented_count_inc(kind)
        validate_kind!(kind)
        INSTRUMENTED_COUNTERS_LOCK.synchronize do
          @instrumented_count = Hash.new(0) unless defined?(@instrumented_count)
          @instrumented_count[kind] += 1
        end
      end

      def instrumented_count_dec(kind)
        validate_kind!(kind)
        INSTRUMENTED_COUNTERS_LOCK.synchronize do
          @instrumented_count = Hash.new(0) unless defined?(@instrumented_count)
          if @instrumented_count[kind] <= 0
            Datadog.logger.debug { "di: attempting to decrease instrumented count below zero for #{kind}" }
            return
          end
          @instrumented_count[kind] -= 1
        end
      end

      private def validate_kind!(kind)
        unless %i[line method].include?(kind)
          raise ArgumentError, "Invalid kind: #{kind}"
        end
      end
    end

    # Expose DI to global shared objects
    Extensions.activate!
  end
end

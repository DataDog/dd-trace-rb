# frozen_string_literal: true

module Datadog
  module OpenFeature
    module Hooks
      class EvaluationTelemetryOptOutHook
        PARAMETER = "dd_evaluation_telemetry_opt_out"
        HOOK_DATA_KEY = "evaluation_telemetry_opted_out"

        def self.opted_out?(evaluation_context)
          evaluation_context&.fields&.[](PARAMETER).equal?(true)
        end

        def initialize(hook, record_without_trace_context: false)
          @hook = hook
          @record_without_trace_context = record_without_trace_context
        end

        def before(hook_context:, **_options)
          record_decision(hook_context)
        end

        def error(hook_context:, **_options)
          record_decision(hook_context)
        end

        def finally(hook_context:, evaluation_details:, **options)
          if opted_out?(hook_context)
            return unless @record_without_trace_context

            options = options.merge(without_trace_context: true)
          end

          @hook.finally(hook_context: hook_context, evaluation_details: evaluation_details, **options)
        end

        private

        def record_decision(hook_context)
          data = hook_data(hook_context)
          return unless data
          return if data.key?(HOOK_DATA_KEY)

          data[HOOK_DATA_KEY] = self.class.opted_out?(hook_context.evaluation_context)
        end

        def opted_out?(hook_context)
          data = hook_data(hook_context)
          return self.class.opted_out?(hook_context.evaluation_context) unless data&.key?(HOOK_DATA_KEY)

          data[HOOK_DATA_KEY]
        end

        def hook_data(hook_context)
          return unless hook_context.respond_to?(:hook_data_for)

          hook_context.hook_data_for(self)
        end
      end
    end
  end
end

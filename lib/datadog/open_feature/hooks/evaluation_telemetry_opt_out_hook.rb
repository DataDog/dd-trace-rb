# frozen_string_literal: true

module Datadog
  module OpenFeature
    module Hooks
      class EvaluationTelemetryOptOutHook
        PARAMETER = "dd_evaluation_telemetry_opt_out"

        def self.opted_out?(evaluation_context)
          evaluation_context&.fields&.[](PARAMETER).equal?(true)
        end

        def initialize(hook, record_without_context: false)
          @hook = hook
          @record_without_context = record_without_context
        end

        def finally(hook_context:, evaluation_details:, **options)
          if self.class.opted_out?(hook_context.evaluation_context)
            return unless @record_without_context

            options = options.merge(suppress_context: true)
          end

          @hook.finally(hook_context: hook_context, evaluation_details: evaluation_details, **options)
        end
      end
    end
  end
end

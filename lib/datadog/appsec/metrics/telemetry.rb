# frozen_string_literal: true

module Datadog
  module AppSec
    module Metrics
      # A class responsible for reporting WAF and RASP telemetry metrics.
      module Telemetry
        ACTION_BLOCK = "block_request"
        ACTION_REDIRECT = "redirect_request"
        BLOCK_SUCCESS = "success"
        BLOCK_IRRELEVANT = "irrelevant"

        def self.report_rasp(type, result, phase: nil)
          return if result.error?

          tags = {rule_type: type, waf_version: WAF::VERSION::BASE_STRING}
          tags[:rule_variant] = phase if phase

          context = AppSec.active_context
          tags[:event_rules_version] = context.waf_runner_ruleset_version if context

          namespace = Ext::TELEMETRY_METRICS_NAMESPACE

          AppSec.telemetry.inc(namespace, "rasp.rule.eval", 1, tags: tags)
          AppSec.telemetry.inc(namespace, "rasp.timeout", 1, tags: tags) if result.timeout?

          if result.rule_triggered?
            blocked = result.actions.key?(ACTION_BLOCK) || result.actions.key?(ACTION_REDIRECT)
            # NOTE: Mutates tags to avoid an extra hash allocation. Keep this the last .inc call.
            tags[:block] = blocked ? BLOCK_SUCCESS : BLOCK_IRRELEVANT

            AppSec.telemetry.inc(namespace, "rasp.rule.match", 1, tags: tags)
          end
        end

        def self.report_waf_error(result, ruleset_version:)
          return unless result.is_a?(SecurityEngine::Result::Error)

          AppSec.telemetry.inc(
            Ext::TELEMETRY_METRICS_NAMESPACE, "waf.error", 1,
            tags: {
              waf_version: WAF::VERSION::BASE_STRING,
              event_rules_version: ruleset_version,
              waf_error: result.error_code.to_s,
            },
          )
        end

        def self.report_rasp_error(result, type:, ruleset_version:, phase: nil)
          return unless result.is_a?(SecurityEngine::Result::Error)

          tags = {
            waf_version: WAF::VERSION::BASE_STRING,
            event_rules_version: ruleset_version,
            waf_error: result.error_code.to_s,
            rule_type: type,
          }
          tags[:rule_variant] = phase if phase

          AppSec.telemetry.inc(Ext::TELEMETRY_METRICS_NAMESPACE, "rasp.error", 1, tags: tags)
        end
      end
    end
  end
end

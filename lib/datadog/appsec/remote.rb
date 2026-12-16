# frozen_string_literal: true

require_relative "../core/remote/dispatcher"
require_relative "../core/remote/configuration/error"
require_relative "../core/utils/truncation"
require_relative "processor/rule_loader"

module Datadog
  module AppSec
    # Remote
    module Remote
      class NoRulesError < StandardError; end

      class << self
        CAP_ASM_RESERVED_1 = 1 << 0
        CAP_ASM_ACTIVATION = 1 << 1
        CAP_ASM_IP_BLOCKING = 1 << 2
        CAP_ASM_DD_RULES = 1 << 3
        CAP_ASM_EXCLUSIONS = 1 << 4
        CAP_ASM_REQUEST_BLOCKING = 1 << 5
        CAP_ASM_RESPONSE_BLOCKING = 1 << 6
        CAP_ASM_USER_BLOCKING = 1 << 7
        CAP_ASM_CUSTOM_RULES = 1 << 8
        CAP_ASM_CUSTOM_BLOCKING_RESPONSE = 1 << 9
        CAP_ASM_TRUSTED_IPS = 1 << 10
        CAP_ASM_PROCESSOR_OVERRIDES = 1 << 16
        CAP_ASM_CUSTOM_DATA_SCANNERS = 1 << 17
        CAP_ASM_RASP_SSRF = 1 << 23
        CAP_ASM_RASP_SQLI = 1 << 21
        CAP_ASM_AUTO_USER_INSTRUM_MODE = 1 << 31
        CAP_ASM_ENDPOINT_FINGERPRINT = 1 << 32
        CAP_ASM_SESSION_FINGERPRINT = 1 << 33
        CAP_ASM_NETWORK_FINGERPRINT = 1 << 34
        CAP_ASM_HEADER_FINGERPRINT = 1 << 35
        CAP_ASM_TRACE_TAGGING_RULES = 1 << 43

        # TODO: we need to dynamically add CAP_ASM_ACTIVATION once we support it
        ASM_CAPABILITIES = [
          CAP_ASM_IP_BLOCKING,
          CAP_ASM_USER_BLOCKING,
          CAP_ASM_EXCLUSIONS,
          CAP_ASM_REQUEST_BLOCKING,
          CAP_ASM_RESPONSE_BLOCKING,
          CAP_ASM_DD_RULES,
          CAP_ASM_CUSTOM_RULES,
          CAP_ASM_CUSTOM_BLOCKING_RESPONSE,
          CAP_ASM_TRUSTED_IPS,
          CAP_ASM_PROCESSOR_OVERRIDES,
          CAP_ASM_CUSTOM_DATA_SCANNERS,
          CAP_ASM_RASP_SSRF,
          CAP_ASM_RASP_SQLI,
          CAP_ASM_AUTO_USER_INSTRUM_MODE,
          CAP_ASM_ENDPOINT_FINGERPRINT,
          CAP_ASM_SESSION_FINGERPRINT,
          CAP_ASM_NETWORK_FINGERPRINT,
          CAP_ASM_HEADER_FINGERPRINT,
          CAP_ASM_TRACE_TAGGING_RULES,
        ].freeze

        ASM_PRODUCTS = [
          "ASM_DD",       # Datadog employee issued configuration
          "ASM",          # customer issued configuration (rulesets, passlist...)
          "ASM_FEATURES", # capabilities
          "ASM_DATA",     # config files (IP addresses or users for blocking)
        ].freeze

        def capabilities
          remote_features_enabled? ? ASM_CAPABILITIES : []
        end

        def products
          remote_features_enabled? ? ASM_PRODUCTS : []
        end

        def receivers(telemetry)
          return [] unless remote_features_enabled?

          matcher = Core::Remote::Dispatcher::Matcher::Product.new(ASM_PRODUCTS)
          receiver = Core::Remote::Dispatcher::Receiver.new(matcher) do |repository, changes|
            engine = AppSec.security_engine
            next unless engine

            # We must process delete operations before insert and update operations
            # to prevent duplicate-rule errors when the config name changes
            changes.each do |change|
              next unless change.type == :delete

              engine.remove_config_at_path(change.path.to_s)
            end

            changes.each do |change|
              content = repository[change.path]
              next unless content

              case change.type
              when :insert, :update
                # @type var content: Core::Remote::Configuration::Content
                begin
                  config = content.parse_json_object
                rescue JSON::ParserError, Core::Remote::Configuration::Error => e
                  # Raising here would abort the remaining changes in this
                  # batch and the reconfiguration below.
                  error_message = "#{e.class}: #{Core::Utils::Truncation.truncate_in_middle(e.message, 1000, 1000)}"
                  Datadog.logger.debug { "AppSec: skipping unparseable remote configuration at #{change.path}: #{error_message}" }
                  telemetry.report(e, description: "AppSec: Failed to parse remote configuration")
                  content.errored(error_message)
                  next
                end

                if engine.add_or_update_config(config, path: change.path.to_s)
                  content.applied
                else
                  content.errored("AppSec configuration rejected at path: #{change.path}")
                end
              end
            end

            # This is subject to change - we need to remove the reconfiguration mutex
            # and track usages of each WAF handle instead, so that we know when an old
            # WAF handle can be finalized.
            AppSec.reconfigure!
          end

          [receiver]
        end

        private

        def remote_features_enabled?
          Datadog.configuration.appsec.using_default?(:ruleset)
        end
      end
    end
  end
end

# frozen_string_literal: true

module Datadog
  module Tracing
    module Contrib
      module Karafka
        # Resolves the configuration that a `describes:` matcher applies to by
        # Kafka topic name, as used by the Karafka and WaterDrop integrations.
        module TopicNameMatching
          # Returns the configuration that applies to the topic that a String or
          # Symbol `matcher` names, which can be the configuration of a broader
          # matcher. For other matchers, which describe no single topic, returns
          # the configuration added for the matcher itself.
          #
          # Karafka and WaterDrop match topic names as Strings, so a Symbol
          # matcher is resolved by its name.
          #
          # @param [Object] matcher `describes:` matcher
          # @return [Datadog::Tracing::Contrib::Configuration::Settings, nil] the configuration,
          #   or `nil` when none applies
          def described_configuration(matcher)
            return super unless matcher.is_a?(String) || matcher.is_a?(Symbol)

            matching_configuration(matcher.to_s)
          end
        end
      end
    end
  end
end

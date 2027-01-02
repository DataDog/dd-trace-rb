# frozen_string_literal: true

require_relative "settings"

module Datadog
  module Tracing
    module Contrib
      module WaterDrop
        module Configuration
          # WaterDrop settings for the topics that only a topic configuration of
          # another integration matches.
          #
          # Each option takes the value of the inherited configuration unless the
          # value set on these settings has the same or a higher precedence, so
          # values written to these settings leave the inherited configuration
          # unchanged.
          class InheritedSettings < Settings
            # @return [Datadog::Tracing::Contrib::Configuration::Settings] the topic configuration
            #   of the other integration
            attr_reader :inherited_settings

            # @param [Datadog::Tracing::Contrib::Configuration::Settings] inherited_settings the topic
            #   configuration of the other integration
            def initialize(inherited_settings)
              super()
              @inherited_settings = inherited_settings
            end

            # Returns the value of the option `name`, taken from the inherited
            # configuration when the inherited value has a higher precedence.
            #
            # @param [Symbol] name option name
            # @return [Object, nil] the option value
            def get_option(name)
              value = super
              return value unless inherited_settings.option_defined?(name)

              inherited_value = inherited_settings.get_option(name)
              return value if options.fetch(name).precedence_set >= inherited_settings.options.fetch(name).precedence_set

              inherited_value
            end
          end
        end
      end
    end
  end
end

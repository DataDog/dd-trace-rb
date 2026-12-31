# frozen_string_literal: true

require_relative "../integration"
require_relative "../configuration/resolvers/pattern_resolver"
require_relative "configuration/settings"
require_relative "patcher"

module Datadog
  module Tracing
    module Contrib
      module WaterDrop
        # Description of WaterDrop integration
        class Integration
          include Contrib::Integration

          # WaterDrop added class-level instrumentation in version 2.8.8.rc1
          MINIMUM_VERSION = Gem::Version.new("2.8.8.rc1")

          register_as :waterdrop, auto_patch: false

          # @return [Datadog::Tracing::Contrib::Integration, nil] the integration whose topic configurations
          #   apply to topics that no WaterDrop topic configuration matches
          attr_reader :topic_configuration_source

          def self.version
            Gem.loaded_specs["waterdrop"]&.version
          end

          def self.loaded?
            !defined?(::WaterDrop).nil?
          end

          def self.compatible?
            super && version >= MINIMUM_VERSION
          end

          def new_configuration
            Configuration::Settings.new
          end

          def patcher
            Patcher
          end

          def resolver
            @resolver ||= Contrib::Configuration::Resolvers::PatternResolver.new
          end

          # Applies the topic configurations of `integration` to the topics
          # that no WaterDrop topic configuration matches.
          #
          # @param [Datadog::Tracing::Contrib::Integration] integration integration to inherit topic configurations from
          def inherit_topic_configurations(integration)
            @topic_configuration_source = integration
          end

          # Returns the WaterDrop topic configuration that matches `topic`.
          # When none matches and WaterDrop tracing is enabled, returns the matching
          # topic configuration of the integration set by {#inherit_topic_configurations}.
          #
          # Topic configurations are inherited at lookup time, so that changes to them
          # after the inheritance starts apply to WaterDrop.
          #
          # @param [String, Symbol, nil] topic Kafka topic name
          # @return [Datadog::Tracing::Contrib::Configuration::Settings, nil] the matching configuration,
          #   or `nil` when no topic configuration matches
          def matching_configuration(topic)
            configuration = super
            return configuration if configuration || !default_configuration.enabled

            topic_configuration_source&.matching_configuration(topic)
          end

          # Resets all configuration options and stops the inheritance of topic configurations.
          def reset_configuration!
            @topic_configuration_source = nil
            super
          end
        end
      end
    end
  end
end

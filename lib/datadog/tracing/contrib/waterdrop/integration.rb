# frozen_string_literal: true

require_relative "../integration"
require_relative "../configuration/resolvers/pattern_resolver"
require_relative "../karafka/topic_name_matching"
require_relative "configuration/inherited_settings"
require_relative "configuration/settings"
require_relative "patcher"

module Datadog
  module Tracing
    module Contrib
      module WaterDrop
        # Description of WaterDrop integration
        class Integration
          include Contrib::Integration
          include Contrib::Karafka::TopicNameMatching

          # WaterDrop added class-level instrumentation in version 2.8.8.rc1
          MINIMUM_VERSION = Gem::Version.new("2.8.8.rc1")

          # Creates the integration and the storage for the WaterDrop settings
          # that inherit topic configurations.
          #
          # Defined before `register_as`, which creates the registered instance.
          #
          # @param [Symbol] name integration name
          # @param [Hash] options keyword options of {Datadog::Tracing::Contrib::Registerable}
          def initialize(name, **options)
            super
            @inheriting_configurations = {}.compare_by_identity
            @inheriting_configurations_lock = Mutex.new
          end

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
            clear_inheriting_configurations
          end

          # Returns the configuration that applies to messages of the Kafka topic `topic`.
          #
          # The lookup bypasses {#resolve}, which returns the default configuration
          # for `:default`, because WaterDrop accepts `:default` as a topic name.
          #
          # @param [String, Symbol, nil] topic Kafka topic name
          # @return [Datadog::Tracing::Contrib::Configuration::Settings] the matching configuration,
          #   or the default configuration when no topic configuration matches
          def topic_configuration(topic)
            matching_configuration(topic) || default_configuration
          end

          # Returns the WaterDrop topic configuration that matches `topic`.
          # When none matches, returns WaterDrop settings that inherit the matching
          # topic configuration of the integration set by {#inherit_topic_configurations},
          # unless WaterDrop is {#disabled?}.
          #
          # Topic configurations are inherited at lookup time, so that changes to them
          # after the inheritance starts apply to WaterDrop.
          #
          # Matchers receive the topic name as a String. WaterDrop dispatches a Symbol
          # topic under its name, and acknowledgements report that name, so every
          # lookup for a message applies the same configuration.
          #
          # @param [String, Symbol, nil] topic Kafka topic name
          # @return [Datadog::Tracing::Contrib::Configuration::Settings, nil] the matching configuration,
          #   or `nil` when no topic configuration matches
          def matching_configuration(topic)
            topic_name = topic.to_s
            configuration = super(topic_name)
            return configuration if configuration || disabled?

            inherited_configuration = topic_configuration_source&.matching_configuration(topic_name)
            inheriting_configuration(inherited_configuration) if inherited_configuration
          end

          # Returns whether a WaterDrop `enabled` value with a precedence above
          # the default disables WaterDrop. A disabled default leaves WaterDrop
          # enabled for the topics of inherited topic configurations.
          #
          # @return [Boolean] whether the application disabled WaterDrop
          def disabled?
            !default_configuration.enabled && !default_configuration.using_default?(:enabled)
          end

          # Resets all configuration options and stops the inheritance of topic configurations.
          def reset_configuration!
            @topic_configuration_source = nil
            clear_inheriting_configurations
            super
          end

          private

          # @return [Hash{Datadog::Tracing::Contrib::Configuration::Settings => Configuration::InheritedSettings}]
          #   the WaterDrop settings that inherit each inherited topic configuration
          attr_reader :inheriting_configurations

          # @return [Thread::Mutex] the lock that guards {#inheriting_configurations}
          attr_reader :inheriting_configurations_lock

          # Returns the WaterDrop settings that inherit `inherited_configuration`.
          # The settings are kept, so that values written to them apply to every
          # topic that `inherited_configuration` matches.
          #
          # @param [Datadog::Tracing::Contrib::Configuration::Settings] inherited_configuration topic
          #   configuration of the integration set by {#inherit_topic_configurations}
          # @return [Configuration::InheritedSettings] the inheriting settings
          def inheriting_configuration(inherited_configuration)
            inheriting_configurations_lock.synchronize do
              inheriting_configurations[inherited_configuration] ||=
                Configuration::InheritedSettings.new(inherited_configuration).tap do |configuration|
                  set_integration_settings_path!(configuration)
                end
            end
          end

          # Discards the WaterDrop settings that inherit topic configurations.
          def clear_inheriting_configurations
            inheriting_configurations_lock.synchronize { inheriting_configurations.clear }
          end
        end
      end
    end
  end
end

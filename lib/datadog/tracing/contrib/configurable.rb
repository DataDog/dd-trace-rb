# frozen_string_literal: true

require_relative "configuration/resolver"
require_relative "configuration/settings"

module Datadog
  module Tracing
    module Contrib
      # Defines configurable behavior for integrations.
      #
      # This module is responsible for coordination between
      # the configuration resolver and default configuration
      # fallback.
      module Configurable
        def self.included(base)
          base.include(InstanceMethods)
        end

        # Configurable instance behavior for integrations
        module InstanceMethods
          # Get matching configuration by matcher.
          # If no match, returns the default configuration instance.
          def configuration(matcher = :default)
            return default_configuration if matcher == :default

            resolver.get(matcher) || default_configuration
          end

          # Resolves the matching configuration for integration-specific value.
          # If no match, returns the default configuration instance.
          def resolve(value)
            return default_configuration if value == :default

            matching_configuration(value) || default_configuration
          end

          # Returns the configuration whose matcher matches the
          # integration-specific `value`.
          #
          # @param [Object] value integration-specific value
          # @return [Datadog::Tracing::Contrib::Configuration::Settings, nil] the matching configuration,
          #   or `nil` when no matcher matches
          def matching_configuration(value)
            resolver.resolve(value)
          end

          # Returns all registered matchers and their respective configurations.
          def configurations
            resolver.configurations.merge(default: default_configuration)
          end

          # Create or update configuration associated with `matcher` with
          # the provided `options` and `&block`.
          def configure(matcher = :default, options = {}, &block)
            config = if matcher == :default
              default_configuration
            else
              resolver.get(matcher) || resolver.add(matcher, new_configuration_with_settings_path)
            end

            # Apply the settings
            config&.configure(options, &block)
            config
          end

          # Create or update configuration associated with `matcher` with
          # the provided `options` and `&block`.
          #
          # A configuration created by this method has lower precedence than
          # every configuration already associated with a matcher.
          #
          # @param [Object] matcher integration-specific matcher
          # @param [Hash] options integration-specific settings
          # @return [Datadog::Tracing::Contrib::Configuration::Settings] the created or updated settings object
          # @raise [ArgumentError] if `matcher` is `:default`
          def configure_fallback(matcher, options, &block)
            raise ArgumentError, "A fallback configuration requires a matcher other than :default" if matcher == :default

            config = resolver.get(matcher) || resolver.add_fallback(matcher, new_configuration_with_settings_path)
            config.configure(options, &block)
            config
          end

          # Resets all configuration options
          def reset_configuration!
            @resolver = nil
            @default_configuration = nil
          end

          # Returns the integration-specific configuration object.
          #
          # If one does not exist, invoke {.new_configuration} a memoize
          # its value.
          #
          # @return [Datadog::Tracing::Contrib::Configuration::Settings] the memoized integration-specific settings object
          def default_configuration
            @default_configuration ||= new_configuration_with_settings_path
          end

          protected

          # Returns a new configuration object for this integration,
          # with the integration's settings path.
          #
          # @return [Datadog::Tracing::Contrib::Configuration::Settings] a new, integration-specific settings object
          def new_configuration_with_settings_path
            configuration = new_configuration
            set_integration_settings_path!(configuration)
            configuration
          end

          def set_integration_settings_path!(configuration)
            # name is called from Registerable::InstanceMethods#name
            # which is set by register_as
            return unless respond_to?(:name)

            configuration.class.settings_path = "tracing.#{name}" if configuration.class.respond_to?(:settings_path=)
          end

          # Returns a new configuration object for this integration.
          #
          # This method normally needs to be overridden for each integration
          # as their settings, defaults and environment variables are
          # specific for each integration.
          #
          # @return [Datadog::Tracing::Contrib::Configuration::Settings] a new, integration-specific settings object
          def new_configuration
            Configuration::Settings.new
          end

          # Overridable configuration resolver.
          #
          # This resolver is responsible for performing the matching
          # of `#configure(matcher)` `matcher`s with `value`s provided
          # in subsequent calls to `#resolve(value)`.
          #
          # By default, the `value` in `#resolve(value)` must be equal
          # to the `matcher` object provided in `#configure(matcher)`
          # to retrieve the associated configuration.
          def resolver
            @resolver ||= Configuration::Resolver.new
          end
        end
      end
    end
  end
end

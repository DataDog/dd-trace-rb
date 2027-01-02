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

            resolver.resolve(value) || default_configuration
          end

          # Returns whether the integration traces work matching the
          # integration-specific `value`.
          #
          # The matching configuration decides when its `enabled` option was
          # set in code. Otherwise the default configuration decides, because
          # environment variables and option defaults give every configuration
          # of the integration the same `enabled` value.
          #
          # @param [Object] value integration-specific value, such as a host name
          # @return [Boolean]
          def enabled?(value)
            matching_configuration = resolver.resolve(value) unless value == :default

            if matching_configuration && enabled_set_in_code?(matching_configuration)
              matching_configuration.enabled
            else
              default_configuration.enabled
            end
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
              resolver.get(matcher) || begin
                new_config = new_configuration
                set_integration_settings_path!(new_config)
                resolver.add(matcher, new_config)
              end
            end

            # Apply the settings
            config&.configure(options, &block)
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
            @default_configuration ||= begin
              configuration = new_configuration
              set_integration_settings_path!(configuration)
              configuration
            end
          end

          protected

          # Returns whether the `enabled` option of `configuration` was set
          # programmatically or through remote configuration.
          def enabled_set_in_code?(configuration)
            # Builds the option object whose precedence is read below.
            configuration.get_option(:enabled)
            configuration.options.fetch(:enabled).precedence_set >= Core::Configuration::Option::Precedence::PROGRAMMATIC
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

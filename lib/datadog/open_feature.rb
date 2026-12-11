# frozen_string_literal: true

require_relative "core/configuration"
require_relative "open_feature/configuration"
require_relative "open_feature/configuration/source"

module Datadog
  # A namespace for the OpenFeature component.
  module OpenFeature
    Core::Configuration::Settings.extend(Configuration::Settings)

    def self.enabled?
      Configuration::Source.resolve(Datadog.configuration).enabled?
    end

    def self.engine
      Datadog.send(:components).open_feature&.engine
    end

    def self.activate_provider(provider)
      # Initialize the component tree before taking its reconfiguration lock.
      Datadog.send(:components)
      Datadog.send(:safely_synchronize) do
        return [nil, nil] if provider.send(:shutdown?)

        components = Datadog.send(:components, allow_initialization: false)
        activation = components&.send(:open_feature_activation)
        providers = @adopted_providers ||= {}.compare_by_identity
        providers[provider] = true
        [activation&.activate(provider), activation&.failure]
      end
    end

    # Returns the replacement component after Datadog.configure shut down the one a provider waited on.
    # Never builds components: after Datadog.shutdown! there is no replacement to wait for.
    def self.reactivate_provider(provider)
      Datadog.send(:safely_synchronize) do
        return if provider.send(:shutdown?)
        return unless @adopted_providers&.key?(provider)

        components = Datadog.send(:components, allow_initialization: false)
        components&.send(:open_feature_activation)&.activate(provider)
      end
    end

    def self.deactivate_provider(provider)
      Datadog.send(:safely_synchronize) do
        @adopted_providers&.delete(provider)
        components = Datadog.send(:components, allow_initialization: false)
        components&.send(:open_feature_activation)&.deactivate(provider)
      end
    end

    # Components startup already holds the non-reentrant reconfiguration lock.
    def self.reattach(activation)
      providers = @adopted_providers&.keys || []
      providers.each { |provider| activation.activate(provider) }
      nil
    end
  end
end

# frozen_string_literal: true

module Datadog
  module Tracing
    module Contrib
      module Karafka
        # Karafka framework code, used to essentially:
        # - handle configuration entries which are specific to Datadog tracing
        # - instrument parts of the framework when needed
        module Framework
          # Applies the Karafka tracing configurations to WaterDrop.
          def self.setup
            # Applying the Karafka settings would enable WaterDrop tracing
            # that the user disabled.
            return unless Datadog.configuration.tracing[:waterdrop][:enabled]

            karafka_integration = Datadog.configuration.tracing.fetch_integration(:karafka)
            waterdrop_integration = Datadog.configuration.tracing.fetch_integration(:waterdrop)

            Datadog.configure do |datadog_config|
              activate_waterdrop!(datadog_config, karafka_integration.default_configuration)
              activate_waterdrop_topics!(waterdrop_integration, karafka_integration.configurations)
            end
          end

          # Apply relevant configuration from Karafka to WaterDrop
          def self.activate_waterdrop!(datadog_config, karafka_config)
            datadog_config.tracing.instrument(:waterdrop, waterdrop_options(karafka_config))
          end

          # Applies the Karafka topic configurations to WaterDrop, with lower
          # precedence than the WaterDrop topic configurations.
          def self.activate_waterdrop_topics!(waterdrop_integration, karafka_configurations)
            waterdrop_configurations = waterdrop_integration.configurations

            # Each fallback has lower precedence than the fallbacks added before it,
            # so the reverse order keeps the precedence order of the Karafka configurations.
            karafka_configurations.reverse_each do |matcher, karafka_config|
              # Do +not+ overwrite custom WaterDrop configurations
              # (e.g. user-created with `describes`)
              next if matcher == :default || waterdrop_configurations.key?(matcher)

              waterdrop_integration.configure_fallback(matcher, waterdrop_options(karafka_config))
            end
          end

          # Returns the WaterDrop settings that a Karafka configuration specifies.
          def self.waterdrop_options(karafka_config)
            {
              enabled: karafka_config[:enabled],
              service_name: karafka_config[:service_name],
              distributed_tracing: karafka_config[:distributed_tracing],
            }
          end
        end
      end
    end
  end
end

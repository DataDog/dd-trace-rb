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
            Datadog.configuration.tracing.fetch_integration(:waterdrop).inherit_topic_configurations(karafka_integration)

            Datadog.configure do |datadog_config|
              activate_waterdrop!(datadog_config, karafka_integration.default_configuration)
            end
          end

          # Apply relevant configuration from Karafka to WaterDrop
          def self.activate_waterdrop!(datadog_config, karafka_config)
            datadog_config.tracing.instrument(:waterdrop, waterdrop_options(karafka_config))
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

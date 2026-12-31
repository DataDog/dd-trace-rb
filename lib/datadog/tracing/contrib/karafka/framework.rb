# frozen_string_literal: true

module Datadog
  module Tracing
    module Contrib
      module Karafka
        # Karafka framework code, used to essentially:
        # - handle configuration entries which are specific to Datadog tracing
        # - instrument parts of the framework when needed
        module Framework
          # Names of the settings that Karafka applies to WaterDrop.
          WATERDROP_OPTION_NAMES = [:enabled, :service_name, :distributed_tracing].freeze

          # Applies the Karafka tracing configurations to WaterDrop.
          def self.setup
            # Inherited Karafka topic configurations would enable WaterDrop
            # tracing that the user disabled.
            return unless Datadog.configuration.tracing[:waterdrop][:enabled]

            karafka_integration = Datadog.configuration.tracing.fetch_integration(:karafka)
            Datadog.configuration.tracing.fetch_integration(:waterdrop).inherit_topic_configurations(karafka_integration)

            Datadog.configure do |datadog_config|
              activate_waterdrop!(datadog_config, karafka_integration.default_configuration)
            end
          end

          # Apply relevant configuration from Karafka to WaterDrop, keeping
          # the WaterDrop settings that the application configured.
          #
          # The Karafka values become WaterDrop defaults: they are set with the
          # default precedence, so that a Karafka value that disables tracing
          # does not count as the application disabling WaterDrop tracing.
          def self.activate_waterdrop!(datadog_config, karafka_config)
            # `instrument` skips a disabled integration, so it runs before a
            # disabled Karafka default is applied.
            datadog_config.tracing.instrument(:waterdrop)

            waterdrop_config = datadog_config.tracing[:waterdrop]
            WATERDROP_OPTION_NAMES.each do |name|
              next unless waterdrop_config.using_default?(name)

              waterdrop_config.set_option(name, karafka_config[name], precedence: Core::Configuration::Option::Precedence::DEFAULT)
            end
          end
        end
      end
    end
  end
end

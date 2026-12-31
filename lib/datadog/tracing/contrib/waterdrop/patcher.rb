# frozen_string_literal: true

require_relative "../patcher"
require_relative "ext"
require_relative "distributed/propagation"

module Datadog
  module Tracing
    module Contrib
      module WaterDrop
        # Patcher enables patching of 'waterdrop' module.
        module Patcher
          include Contrib::Patcher

          def self.target_version
            Integration.version
          end

          def self.patch
            require_relative "producer"
            require_relative "middleware"

            ::WaterDrop::Producer.prepend(Producer)
            ::WaterDrop.instrumentation.subscribe("producer.configured") do |event|
              producer = event[:producer]
              add_middleware(producer)

              # Always subscribed so DSM enabled at runtime (remote config) covers existing producers.
              producer.monitor.subscribe("message.acknowledged") do |ack_event|
                payload = ack_event.payload
                if Datadog::DataStreams.enabled? &&
                    Datadog.configuration.tracing.fetch_integration(:waterdrop).topic_configuration(payload[:topic])[:enabled]
                  Datadog::DataStreams.track_kafka_produce(payload[:topic], payload[:partition], payload[:offset])
                end
              rescue => e
                Datadog.logger.debug { "Error tracking DSM produce ack: #{e.class}: #{e.message}" }
              end
            end
          end

          def self.add_middleware(producer)
            included_middlewares = producer.middleware.instance_variable_get(:@steps)
            producer.middleware.append(Middleware) unless included_middlewares.include?(Middleware)
          end
        end
      end
    end
  end
end

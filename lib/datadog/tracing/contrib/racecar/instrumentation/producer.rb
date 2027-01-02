# frozen_string_literal: true

require_relative "../ext"
require_relative "../../kafka/instrumentation/producer"
require_relative "../../utils/data_streams"

module Datadog
  module Tracing
    module Contrib
      module Racecar
        module Instrumentation
          # Instrumentation that injects Data Streams Monitoring pathway context
          # into the headers of messages produced by Racecar.
          module Producer
            PROCESSING_SPAN_NAMES = [Ext::SPAN_MESSAGE, Ext::SPAN_BATCH].freeze
            private_constant :PROCESSING_SPAN_NAMES

            # Returns the headers to produce a message to `topic` with: when DSM
            # is enabled, a copy of `headers` carrying the DSM pathway context.
            def self.inject_pathway_context(topic, headers)
              return headers || {} unless Datadog::DataStreams.enabled?

              injected_headers = headers || {}
              begin
                # Callers may pass frozen headers, such as those of a consumed rdkafka message.
                injected_headers = headers.dup if headers
                Contrib::Utils::DataStreams.preserving_span_pathway_tag(PROCESSING_SPAN_NAMES) do
                  Datadog::DataStreams.set_produce_checkpoint(
                    type: Ext::TAG_MESSAGING_SYSTEM,
                    destination: topic,
                    auto_instrumentation: true,
                  ) { |key, value| injected_headers[key] = value }
                end
              rescue => e
                Datadog.logger.debug { "Error setting DSM produce checkpoint: #{e.class}: #{e.message}" }
              end

              injected_headers
            end

            # Instrumentation for `Racecar::Consumer#produce`.
            module Consumer
              def self.prepended(base)
                base.prepend(InstanceMethods)
              end

              # Instance methods for consumer-side production instrumentation
              module InstanceMethods
                # `Racecar::Consumer#produce` is protected; preserve that visibility.

                protected

                def produce(payload, topic:, headers: nil, **kwargs)
                  headers = Producer.inject_pathway_context(topic, headers)

                  super
                end
              end
            end

            # Instrumentation for `Racecar::Consumer#configure` in Racecar 0.4 to 1.x,
            # which receives the ruby-kafka producer that the consumer produces through.
            module LegacyConfiguration
              def configure(producer:, **kwargs)
                producer.extend(LegacyKafkaProducer) if producer && !producer.is_a?(LegacyKafkaProducer)

                super
              end
            end

            # Instrumentation for the ruby-kafka producer of a Racecar 0.4 to 1.x
            # consumer. It sets the produce checkpoints of that producer, so the Kafka
            # integration leaves the producer alone.
            module LegacyKafkaProducer
              include Contrib::Kafka::Instrumentation::Producer::ExternallyCheckpointed

              def produce(value, topic:, headers: {}, **options)
                headers = Producer.inject_pathway_context(topic, headers)

                super
              end
            end

            # Instrumentation for the standalone `Racecar::Producer`.
            module Standalone
              def self.prepended(base)
                base.prepend(InstanceMethods)
              end

              # Instance methods for standalone producer instrumentation
              module InstanceMethods
                def produce_async(value:, topic:, **options)
                  options[:headers] = Producer.inject_pathway_context(topic, options[:headers])

                  super
                end

                def produce_sync(value:, topic:, **options)
                  options[:headers] = Producer.inject_pathway_context(topic, options[:headers])

                  super
                end
              end
            end
          end
        end
      end
    end
  end
end

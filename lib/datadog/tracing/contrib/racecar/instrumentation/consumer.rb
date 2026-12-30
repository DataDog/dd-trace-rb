# frozen_string_literal: true

require_relative "../ext"

module Datadog
  module Tracing
    module Contrib
      module Racecar
        module Instrumentation
          # Instrumentation that sets Data Streams Monitoring consume checkpoints
          # and consumer lag offsets for messages consumed by Racecar.
          #
          # In Racecar 2.x this wraps `Racecar::Runner#process` and `#process_batch`,
          # where the individual rdkafka messages (with their headers) are available. A
          # per-message checkpoint preserves N:M pathway topology: each message
          # in a batch keeps its own upstream context, so fan-in from multiple
          # sources is represented as distinct edges.
          module Consumer
            # Extracts the DSM pathway context from a single message and records
            # a consume checkpoint.
            def self.set_consume_checkpoint(message)
              return unless Datadog::DataStreams.enabled?

              headers = message.headers
              Datadog::DataStreams.set_consume_checkpoint(
                type: Ext::TAG_MESSAGING_SYSTEM,
                source: message.topic,
                auto_instrumentation: true,
              ) { |key| header_value(headers, key) }
            rescue => e
              Datadog.logger.debug { "Error setting DSM consume checkpoint: #{e.class}: #{e.message}" }
            end

            # Records the offset Racecar stored for a message, for consumer lag.
            def self.track_stored_offset(message)
              return unless Datadog::DataStreams.enabled?

              Datadog::DataStreams.track_kafka_consume(message.topic, message.partition, message.offset)
            rescue => e
              Datadog.logger.debug { "Error tracking DSM consume offset: #{e.class}: #{e.message}" }
            end

            # Runs the block, then restores the calling fiber's DSM pathway context,
            # so that work after processing does not continue the consumed pathway.
            def self.preserving_pathway_context
              return yield unless Datadog::DataStreams.enabled?

              context = Datadog::DataStreams.pathway_context
              begin
                yield
              ensure
                begin
                  Datadog::DataStreams.pathway_context = context
                rescue => e
                  Datadog.logger.debug { "Error restoring DSM pathway context: #{e.class}: #{e.message}" }
                end
              end
            end

            # rdkafka returns consumed headers keyed by String (>= 0.13) or by
            # Symbol (<= 0.12). Fall back to a stringified-key match rather than
            # interning the lookup key, since symbols from dynamic input were not
            # garbage collected on older Rubies.
            # rdkafka >= 0.22 returns the values of a repeated header as an Array
            # (KIP-82); the last value is used, as with Kafka's Headers#lastHeader.
            def self.header_value(headers, key)
              return unless headers

              value = if headers.key?(key)
                headers[key]
              else
                headers.find { |header_key, _| header_key.to_s == key }&.last
              end
              value.is_a?(Array) ? value.last : value
            end

            def self.prepended(base)
              base.prepend(InstanceMethods)
            end

            # Instance methods for consumer instrumentation
            module InstanceMethods
              def process(message)
                Consumer.preserving_pathway_context do
                  Consumer.set_consume_checkpoint(message)

                  super
                end
              end

              def process_batch(messages)
                Consumer.preserving_pathway_context do
                  messages.each { |message| Consumer.set_consume_checkpoint(message) }

                  super
                end
              end
            end

            # Instrumentation for `Racecar::ConsumerSet#store_offset`, which Racecar
            # calls once a message or batch is processed and its output delivered.
            module OffsetStore
              def store_offset(message)
                result = super
                Consumer.track_stored_offset(message)
                result
              end
            end

            # Instrumentation for `Racecar::Runner` in Racecar 1.x and earlier, which
            # consumes through ruby-kafka.
            module LegacyRunner
              # Instruments the ruby-kafka consumer that this runner created, leaving
              # other `Kafka::Consumer` instances in the process untouched.
              def consumer
                kafka_consumer = super
                kafka_consumer.extend(LegacyKafkaConsumer) if kafka_consumer && !kafka_consumer.is_a?(LegacyKafkaConsumer)
                kafka_consumer
              end
            end

            # Instrumentation for the ruby-kafka consumer of a Racecar 1.x runner.
            module LegacyKafkaConsumer
              def each_message(**kwargs)
                super do |message|
                  Consumer.preserving_pathway_context do
                    Consumer.set_consume_checkpoint(message)

                    yield message
                  end
                end
              end

              def each_batch(**kwargs)
                super do |batch|
                  Consumer.preserving_pathway_context do
                    batch.messages.each { |message| Consumer.set_consume_checkpoint(message) }

                    yield batch
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end

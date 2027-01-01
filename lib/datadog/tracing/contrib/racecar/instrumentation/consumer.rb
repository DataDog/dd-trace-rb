# frozen_string_literal: true

require_relative "../ext"
require_relative "../../kafka/instrumentation/consumer"

module Datadog
  module Tracing
    module Contrib
      module Racecar
        module Instrumentation
          # Instrumentation that sets Data Streams Monitoring consume checkpoints
          # and consumer lag offsets for messages consumed by Racecar.
          #
          # Checkpoints are set in the application's Racecar consumer, which Racecar
          # calls inside its message and batch processing spans, so those spans carry
          # the consume pathway. A per-message checkpoint preserves N:M pathway
          # topology: each message in a batch keeps its own upstream context, so
          # fan-in from multiple sources is represented as distinct edges.
          module Consumer
            PENDING_BATCH_KEY = :datadog_racecar_data_streams_pending_batch
            BATCH_PATHWAY_CONTEXTS_KEY = :datadog_racecar_data_streams_batch_pathway_contexts
            private_constant :PENDING_BATCH_KEY, :BATCH_PATHWAY_CONTEXTS_KEY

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

            # Records consumer lag offsets once Racecar stored the offset of `message`:
            # the offsets of every message in the batch that `message` ends, or of
            # `message` alone. DSM detects skipped messages from gaps between offsets.
            def self.track_stored_offset(message)
              return unless Datadog::DataStreams.enabled?

              batch = Thread.current[PENDING_BATCH_KEY]
              stored_messages = (batch && batch.last.equal?(message)) ? batch : [message]
              stored_messages.each do |stored_message|
                Datadog::DataStreams.track_kafka_consume(stored_message.topic, stored_message.partition, stored_message.offset)
              end
            rescue => e
              Datadog.logger.debug { "Error tracking DSM consume offset: #{e.class}: #{e.message}" }
            end

            # Runs the block with `messages` as the batch being processed, whose offsets
            # are tracked when Racecar stores the offset of its last message.
            def self.tracking_batch_offsets(messages)
              previous_batch = Thread.current[PENDING_BATCH_KEY]
              Thread.current[PENDING_BATCH_KEY] = messages
              begin
                yield
              ensure
                Thread.current[PENDING_BATCH_KEY] = previous_batch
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

            # Extends an application's Racecar consumer with checkpoints for the
            # processing methods it defines that accept Racecar's single argument.
            # The extension keeps whether a method's arity is one, which Racecar 2.x
            # checks.
            def self.instrument_processor(racecar_consumer)
              # The application supplies the consumer instance, which may be frozen;
              # Racecar's runner reads it several times per message.
              return if racecar_consumer.frozen?

              instrument_processing_method(racecar_consumer, :process, MessageProcessor, MessageProcessorWithOptionalArguments)
              instrument_processing_method(
                racecar_consumer,
                :process_batch,
                BatchProcessor,
                BatchProcessorWithOptionalArguments,
              )
            rescue => e
              Datadog.logger.debug { "Error instrumenting Racecar consumer for DSM: #{e.class}: #{e.message}" }
            end

            def self.instrument_processing_method(racecar_consumer, method_name, single_argument_instrumentation, optional_arguments_instrumentation)
              return unless racecar_consumer.respond_to?(method_name)
              return if racecar_consumer.is_a?(single_argument_instrumentation) || racecar_consumer.is_a?(optional_arguments_instrumentation)

              processing_method = racecar_consumer.method(method_name)
              if processing_method.arity == 1
                racecar_consumer.extend(single_argument_instrumentation)
              elsif accepts_single_argument?(processing_method)
                racecar_consumer.extend(optional_arguments_instrumentation)
              end
            end

            # Whether a method can be called with one positional argument and no keywords.
            def self.accepts_single_argument?(method)
              parameters = method.parameters
              required_count = parameters.count { |type, _| type == :req }
              return false if required_count > 1 || parameters.any? { |type, _| type == :keyreq }

              required_count == 1 || parameters.any? { |type, _| type == :opt || type == :rest }
            end

            # Sets the consume checkpoint of every message in a batch, then runs the
            # block with the pathway context of each message's checkpoint captured for
            # `set_message_checkpoint`. Racecar 2.x passes an Array of messages; earlier
            # versions pass a ruby-kafka batch.
            def self.checkpointing_batch(batch)
              messages = case batch
              when Array then batch
              else batch.messages
              end
              pathway_contexts = {}.compare_by_identity
              messages.each do |message|
                set_consume_checkpoint(message)
                captured_pathway_context = Datadog::DataStreams.capture_pathway_context
                # A failed checkpoint, or a processor replaced after it, leaves no pathway to restore.
                pathway_contexts[message] = captured_pathway_context if captured_pathway_context&.last
              end

              previous_pathway_contexts = Thread.current[BATCH_PATHWAY_CONTEXTS_KEY]
              Thread.current[BATCH_PATHWAY_CONTEXTS_KEY] = pathway_contexts
              begin
                yield
              ensure
                Thread.current[BATCH_PATHWAY_CONTEXTS_KEY] = previous_pathway_contexts
              end
            end

            # Sets the consume checkpoint of a message processed on its own. For a
            # message of the batch being processed, as when a batch callback calls the
            # single-message callback, it restores the pathway context of that
            # message's batch checkpoint instead, so the message is counted once,
            # unless the DSM processor that recorded the checkpoint was replaced.
            def self.set_message_checkpoint(message)
              captured_pathway_context = Thread.current[BATCH_PATHWAY_CONTEXTS_KEY]&.[](message)
              return if captured_pathway_context && Datadog::DataStreams.restore_pathway_context(captured_pathway_context)

              set_consume_checkpoint(message)
            end

            def self.prepended(base)
              base.prepend(InstanceMethods)
            end

            # Instance methods for consumer instrumentation
            module InstanceMethods
              def process(message)
                Datadog::DataStreams.preserving_pathway_context { super }
              end

              def process_batch(messages)
                Datadog::DataStreams.preserving_pathway_context do
                  Consumer.tracking_batch_offsets(messages) { super }
                end
              end
            end

            # Instrumentation for `Racecar::Runner#processor`, the application's
            # Racecar consumer.
            module RunnerProcessor
              def processor
                racecar_consumer = super
                Consumer.instrument_processor(racecar_consumer) if racecar_consumer
                racecar_consumer
              end
            end

            # Instrumentation for an application's Racecar consumer that processes
            # one message at a time.
            module MessageProcessor
              def process(message)
                Consumer.set_message_checkpoint(message)

                super
              end
            end

            # Instrumentation for a single-message callback that takes optional
            # arguments after the message, which Racecar 1.x and early 2.x accept.
            module MessageProcessorWithOptionalArguments
              def process(message, *arguments, &block)
                Consumer.set_message_checkpoint(message)

                super
              end
              # Ruby 2.7 and later pass keywords through `arguments` to the callback only
              # when the method is marked; Ruby 2.5 and 2.6 pass them as a trailing Hash.
              ruby2_keywords(:process) if respond_to?(:ruby2_keywords, true)
            end

            # Instrumentation for an application's Racecar consumer that processes
            # batches.
            module BatchProcessor
              def process_batch(batch)
                Consumer.checkpointing_batch(batch) { super }
              end
            end

            # Instrumentation for a batch callback that takes optional arguments after
            # the batch, which Racecar 1.x and early 2.x accept.
            module BatchProcessorWithOptionalArguments
              def process_batch(batch, *arguments, &block)
                Consumer.checkpointing_batch(batch) { super(batch, *arguments, &block) }
              end
              ruby2_keywords(:process_batch) if respond_to?(:ruby2_keywords, true)
            end

            # Instrumentation for `Racecar::ConsumerSet`, whose `#store_offset` stores
            # the offset of a processed message or batch through its current rdkafka
            # consumer.
            module ConsumerSet
              # Instruments the rdkafka consumer that this consumer set returns, leaving
              # other rdkafka consumers in the process untouched.
              def current
                rdkafka_consumer = super
                rdkafka_consumer.extend(RdkafkaConsumer) if rdkafka_consumer && !rdkafka_consumer.is_a?(RdkafkaConsumer)
                rdkafka_consumer
              end
            end

            # Instrumentation for the rdkafka consumers of a Racecar 2.x consumer set.
            # `Racecar::ConsumerSet#store_offset` handles some rdkafka errors and returns
            # nil for both success and those errors, so a stored offset is tracked here,
            # once rdkafka stored it.
            module RdkafkaConsumer
              def store_offset(message, *)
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

            # Instrumentation for the ruby-kafka consumer of a Racecar 1.x runner. The
            # application's Racecar consumer sets the consume checkpoints of its
            # messages, so the Kafka integration leaves this consumer alone.
            module LegacyKafkaConsumer
              include Contrib::Kafka::Instrumentation::Consumer::ExternallyCheckpointed

              def each_message(**kwargs)
                super do |message|
                  Datadog::DataStreams.preserving_pathway_context { yield message }
                end
              end

              def each_batch(**kwargs)
                super do |batch|
                  Datadog::DataStreams.preserving_pathway_context { yield batch }
                end
              end
            end
          end
        end
      end
    end
  end
end

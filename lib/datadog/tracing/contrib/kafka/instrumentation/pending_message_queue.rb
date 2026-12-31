# frozen_string_literal: true

require_relative "../ext"
require_relative "../../utils/data_streams"

module Datadog
  module Tracing
    module Contrib
      module Kafka
        module Instrumentation
          # Instrumentation for Kafka::PendingMessageQueue that sets the DSM
          # produce checkpoint of each message that Kafka::Producer#produce
          # buffers.
          #
          # Kafka::Producer#produce writes the message to the queue after the
          # producer interceptors and the buffer checks, so the checkpoint
          # covers the topic and headers that are delivered, and messages that
          # the producer rejects get no checkpoint. The write happens during
          # the produce call and uses the pathway context of that call; by
          # delivery, later checkpoints can have replaced it.
          module PendingMessageQueue
            CHECKPOINT_NEXT_WRITE_KEY = :datadog_kafka_checkpoint_next_write
            PROCESSING_SPAN_NAMES = [Ext::SPAN_PROCESS_MESSAGE, Ext::SPAN_PROCESS_BATCH].freeze
            private_constant :CHECKPOINT_NEXT_WRITE_KEY, :PROCESSING_SPAN_NAMES

            # Runs the block. When `checkpoint` is true, the next message that
            # the current fiber writes to a pending message queue during the
            # block gets a DSM produce checkpoint.
            def self.checkpointing_next_write(checkpoint)
              previous_checkpoint = Thread.current[CHECKPOINT_NEXT_WRITE_KEY]
              Thread.current[CHECKPOINT_NEXT_WRITE_KEY] = checkpoint
              begin
                yield
              ensure
                Thread.current[CHECKPOINT_NEXT_WRITE_KEY] = previous_checkpoint
              end
            end

            # Sets the DSM produce checkpoint of `message` and returns a copy
            # of `message` whose headers carry the pathway context. Returns
            # `message` when the checkpoint cannot be set.
            def self.checkpointed_message(message)
              # Callers may pass frozen headers or reuse one hash for many
              # messages.
              headers = message.headers ? message.headers.dup : {}
              # Copied first so that a message that cannot be copied gets no
              # checkpoint. The copy's headers reader returns `headers`.
              message_copy = copy_message(message, headers)
              Contrib::Utils::DataStreams.preserving_span_pathway_tag(PROCESSING_SPAN_NAMES) do
                Datadog::DataStreams.set_produce_checkpoint(
                  type: "kafka",
                  destination: message.topic,
                  auto_instrumentation: true,
                ) do |key, value|
                  headers[key] = value
                end
              end
              message_copy
            rescue => e
              Datadog.logger.debug("Error setting DSM checkpoint: #{e.class}: #{e.message}")
              message
            end

            # Returns a clone of `message` whose `headers` reader returns
            # `headers`. A partitioner can read the class, singleton methods
            # and instance variables that the application or a producer
            # interceptor gave the message, and the clone keeps them.
            def self.copy_message(message, headers)
              # Ruby 3.0+ passes the freeze keyword to initialize_clone, which a
              # one-argument initialize_clone rejects.
              message_copy = message.frozen? ? message.clone(freeze: false) : message.clone
              if message_copy.method(:headers).owner.equal?(::Kafka::PendingMessage)
                # Kafka::PendingMessage has no headers writer. Setting the
                # variable behind its reader keeps PendingMessage#== consistent
                # and keeps the copy serializable with Marshal.
                message_copy.instance_variable_set(:@headers, headers)
              else
                message_copy.define_singleton_method(:headers) { headers }
              end
              message_copy
            end

            # Writes `message`, or its checkpointed copy when the produce call
            # of the current fiber requested a checkpoint.
            def write(message)
              return super unless Thread.current[CHECKPOINT_NEXT_WRITE_KEY]

              Thread.current[CHECKPOINT_NEXT_WRITE_KEY] = false
              super(PendingMessageQueue.checkpointed_message(message))
            end

            # Replaces the queued messages without setting checkpoints and
            # keeps the checkpoint request of the current produce call for its
            # own message. Kafka::Producer requeues the messages whose
            # partition assignment failed through this method, and a producer
            # interceptor can trigger that delivery during a produce call.
            def replace(messages)
              PendingMessageQueue.checkpointing_next_write(false) { super }
            end
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require_relative "pending_message_queue"

module Datadog
  module Tracing
    module Contrib
      module Kafka
        module Instrumentation
          # Instrumentation for Kafka::Producer
          module Producer
            def self.prepended(base)
              base.prepend(InstanceMethods)
            end

            # Marks a ruby-kafka producer whose DSM produce checkpoints another
            # integration sets; the instance methods below leave such a producer alone.
            module ExternallyCheckpointed
            end

            # Instance methods for producer instrumentation
            module InstanceMethods
              def produce(value, topic:, **options)
                checkpoint = !is_a?(ExternallyCheckpointed) && Datadog::DataStreams.enabled?
                PendingMessageQueue.checkpointing_next_write(checkpoint) { super }
              end
            end
          end
        end
      end
    end
  end
end

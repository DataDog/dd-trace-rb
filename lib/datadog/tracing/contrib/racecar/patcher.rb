# frozen_string_literal: true

require_relative "../patcher"
require_relative "ext"
require_relative "events"

module Datadog
  module Tracing
    module Contrib
      module Racecar
        # Patcher enables patching of 'racecar' module.
        module Patcher
          include Contrib::Patcher

          def self.target_version
            Integration.version
          end

          def self.patch
            # Subscribe to Racecar events
            Events.subscribe!

            # Apply monkey patches for additional instrumentation (e.g., DSM)
            patch_consumer
            patch_producer
          end

          def self.patch_consumer
            if defined?(::Racecar::Runner) && ::Racecar::Runner.private_method_defined?(:process)
              # Racecar 2.x (rdkafka): the runner dispatches each message through
              # `Runner#process`/`#process_batch`, where the rdkafka messages and
              # their headers are available for per-message DSM checkpoints.
              require_relative "instrumentation/consumer"
              ::Racecar::Runner.prepend(Instrumentation::Consumer)
              ::Racecar::ConsumerSet.prepend(Instrumentation::Consumer::OffsetStore) if defined?(::Racecar::ConsumerSet)
            elsif defined?(::Kafka::Consumer)
              # Racecar 1.x (ruby-kafka): the runner consumes directly through
              # `Kafka::Consumer#each_message`/`#each_batch`, so reuse the kafka
              # integration's consumer instrumentation.
              require_relative "../kafka/instrumentation/consumer"
              ::Kafka::Consumer.prepend(Contrib::Kafka::Instrumentation::Consumer)
            end
          end

          def self.patch_producer
            require_relative "instrumentation/producer"

            ::Racecar::Consumer.prepend(Instrumentation::Producer::Consumer) if consumer_produce_accepts_headers?
            ::Racecar::Producer.prepend(Instrumentation::Producer::Standalone) if defined?(::Racecar::Producer)
          end

          # Racecar 0.x and 1.x forward produce options to ruby-kafka, which accepts
          # headers from 0.7.
          def self.consumer_produce_accepts_headers?
            return false unless defined?(::Racecar::Consumer) && ::Racecar::Consumer.method_defined?(:produce)

            parameters = ::Racecar::Consumer.instance_method(:produce).parameters
            return true if parameters.include?([:key, :headers])
            return false unless parameters.any? { |type, _| type == :keyrest }

            !!(defined?(::Kafka::Producer) && ::Kafka::Producer.instance_method(:produce).parameters.include?([:key, :headers]))
          end
        end
      end
    end
  end
end

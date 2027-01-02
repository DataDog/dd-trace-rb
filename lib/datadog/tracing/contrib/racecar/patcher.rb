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
            return unless defined?(::Racecar::Runner)

            if ::Racecar::Runner.private_method_defined?(:process)
              # Racecar 2.x (rdkafka): the runner dispatches each message through
              # `Runner#process`/`#process_batch`.
              require_relative "instrumentation/consumer"
              ::Racecar::Runner.prepend(Instrumentation::Consumer)
              ::Racecar::Runner.prepend(Instrumentation::Consumer::RunnerProcessor)
              ::Racecar::ConsumerSet.prepend(Instrumentation::Consumer::ConsumerSet) if defined?(::Racecar::ConsumerSet)
            elsif ::Racecar::Runner.method_defined?(:consumer) && legacy_messages_have_headers?
              # Racecar 1.x (ruby-kafka): the runner consumes directly through the
              # `Kafka::Consumer` that it exposes.
              require_relative "instrumentation/consumer"
              ::Racecar::Runner.prepend(Instrumentation::Consumer::LegacyRunner)
              ::Racecar::Runner.prepend(Instrumentation::Consumer::RunnerProcessor)
            end
          end

          def self.patch_producer
            require_relative "instrumentation/producer"

            if consumer_produce_declares_headers?
              ::Racecar::Consumer.prepend(Instrumentation::Producer::Consumer)
            elsif consumer_produce_forwards_headers_to_ruby_kafka?
              ::Racecar::Consumer.prepend(Instrumentation::Producer::LegacyConfiguration)
            end
            ::Racecar::Producer.prepend(Instrumentation::Producer::Standalone) if defined?(::Racecar::Producer)
          end

          # ruby-kafka added message headers in 0.7.
          def self.legacy_messages_have_headers?
            !!(defined?(::Kafka::FetchedMessage) && ::Kafka::FetchedMessage.method_defined?(:headers))
          end

          # Racecar 2.x declares headers on `Racecar::Consumer#produce`.
          def self.consumer_produce_declares_headers?
            return false unless defined?(::Racecar::Consumer) && ::Racecar::Consumer.method_defined?(:produce)

            ::Racecar::Consumer.instance_method(:produce).parameters.include?([:key, :headers])
          end

          # Racecar 0.4 to 1.x receive a ruby-kafka producer in `Racecar::Consumer#configure`
          # and forward produce options to it; ruby-kafka accepts headers from 0.7.
          def self.consumer_produce_forwards_headers_to_ruby_kafka?
            return false unless defined?(::Racecar::Consumer) &&
              ::Racecar::Consumer.method_defined?(:produce) &&
              ::Racecar::Consumer.method_defined?(:configure)
            return false unless ::Racecar::Consumer.instance_method(:produce).parameters.any? { |type, _| type == :keyrest }

            !!(defined?(::Kafka::Producer) && ::Kafka::Producer.instance_method(:produce).parameters.include?([:key, :headers]))
          end
        end
      end
    end
  end
end

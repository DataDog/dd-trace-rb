# frozen_string_literal: true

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

            module InstanceMethods
              # Checkpoints at produce time: by delivery, later checkpoints
              # can have replaced the caller's pathway context.
              def produce(value, topic:, headers: {}, **options)
                return super if is_a?(ExternallyCheckpointed)
                return super unless Datadog::DataStreams.enabled?

                begin
                  # Callers may pass frozen headers or reuse one hash for many messages.
                  headers = headers ? headers.dup : {}
                  Datadog::DataStreams.set_produce_checkpoint(
                    type: "kafka",
                    destination: topic,
                    auto_instrumentation: true,
                  ) do |key, header_value|
                    headers[key] = header_value
                  end
                rescue => e
                  Datadog.logger.debug("Error setting DSM checkpoint: #{e.class}: #{e.message}")
                end

                super
              end
            end
          end
        end
      end
    end
  end
end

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
              def deliver_messages
                return super if is_a?(ExternallyCheckpointed)

                if Datadog::DataStreams.enabled?
                  begin
                    pending_messages = instance_variable_get(:@pending_message_queue)

                    if pending_messages && !pending_messages.empty?
                      pending_messages.each do |message|
                        message.headers ||= {}
                        Datadog::DataStreams.set_produce_checkpoint(
                          type: "kafka",
                          destination: message.topic,
                          auto_instrumentation: true,
                        ) do |key, value|
                          message.headers[key] = value
                        end
                      end
                    end
                  rescue => e
                    Datadog.logger.debug("Error setting DSM checkpoint: #{e.class}: #{e.message}")
                  end
                end

                super
              end

              def send_messages(messages)
                return super if is_a?(ExternallyCheckpointed)

                if Datadog::DataStreams.enabled?
                  begin
                    messages.each do |message|
                      message[:headers] ||= {}
                      Datadog::DataStreams.set_produce_checkpoint(
                        type: "kafka",
                        destination: message[:topic],
                        auto_instrumentation: true,
                      ) do |key, value|
                        message[:headers][key] = value
                      end
                    end
                  rescue => e
                    Datadog.logger.debug("Error setting DSM checkpoint: #{e.class}: #{e.message}")
                  end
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

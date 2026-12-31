# frozen_string_literal: true

require_relative "ext"

module Datadog
  module Tracing
    module Contrib
      module WaterDrop
        # Middleware to propagate tracing context in messages produced by WaterDrop
        module Middleware
          class << self
            def call(message)
              configuration = datadog_configuration(message[:topic])
              return message unless configuration[:enabled]

              trace_op = Datadog::Tracing.active_trace
              propagate_trace = trace_op && Datadog::Tracing::Distributed::PropagationPolicy.enabled?(
                global_config: configuration,
                trace: trace_op,
              )
              set_checkpoint = Datadog::DataStreams.enabled?
              return message unless propagate_trace || set_checkpoint

              # Callers may pass frozen messages or headers, or reuse one headers hash for many messages.
              headers = message[:headers] ? message[:headers].dup : {}
              WaterDrop.inject(trace_op.to_digest, headers) if propagate_trace

              if set_checkpoint
                Datadog::DataStreams.set_produce_checkpoint(
                  type: "kafka",
                  destination: message[:topic],
                  auto_instrumentation: true,
                ) do |key, value|
                  headers[key] = value
                end
              end

              message.merge(headers: headers)
            rescue => e
              Datadog.logger.debug { "Error propagating context in WaterDrop message headers: #{e.class}: #{e.message}" }
              message
            end

            private

            def datadog_configuration(topic)
              Datadog.configuration.tracing.fetch_integration(:waterdrop).topic_configuration(topic)
            end
          end
        end
      end
    end
  end
end

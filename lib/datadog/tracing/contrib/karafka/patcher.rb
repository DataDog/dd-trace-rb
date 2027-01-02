# frozen_string_literal: true

require_relative "../patcher"
require_relative "ext"
require_relative "../kafka/ext"
require_relative "../kafka/distributed/fetcher"
require_relative "kafka_config"
require_relative "distributed/propagation"

module Datadog
  module Tracing
    module Contrib
      module Karafka
        # Patch to add tracing to Karafka::Messages::Messages
        module MessagesPatch
          # `each` is the most popular access point to Karafka messages,
          # but not the only one
          #  Other access patterns do not have a straightforward tracing avenue
          # (e.g. `my_batch_operation messages.payloads`)
          # @see https://github.com/karafka/karafka/blob/b06d1f7c17818e1605f80c2bb573454a33376b40/README.md?plain=1#L29-L35
          def each(&block)
            # Outside a worker job, e.g. when the batch is iterated on another thread, the routed topic is
            # unknown and the app-wide brokers are used.
            bootstrap_servers = KafkaConfig.job_bootstrap_servers ||
              KafkaConfig.bootstrap_servers(::Karafka::App.config.kafka)

            @messages_array.each do |message|
              configuration = datadog_configuration(message.topic)
              unless configuration[:enabled]
                yield message
                next
              end

              trace_digest = if configuration[:distributed_tracing]
                headers = if message.metadata.respond_to?(:raw_headers)
                  message.metadata.raw_headers
                else
                  message.metadata.headers
                end
                Karafka.extract(headers)
              end

              Tracing.trace(Ext::SPAN_MESSAGE_CONSUME, continue_from: trace_digest) do |span, trace|
                if Datadog::DataStreams.enabled?
                  begin
                    headers = if message.metadata.respond_to?(:raw_headers)
                      message.metadata.raw_headers
                    else
                      message.metadata.headers
                    end
                    header_fetcher = Contrib::Kafka::Distributed::Fetcher.new(headers)

                    Datadog::DataStreams.set_consume_checkpoint(
                      type: "kafka",
                      source: message.topic,
                      auto_instrumentation: true,
                    ) { |key| header_fetcher[key] }
                  rescue => e
                    Datadog.logger.debug("Error setting DSM checkpoint: #{e.class}: #{e.message}")
                  end
                end

                span.set_tag(Ext::TAG_OFFSET, message.metadata.offset)
                span.set_tag(Contrib::Ext::Messaging::TAG_DESTINATION, message.topic)
                span.set_tag(Contrib::Ext::Messaging::TAG_SYSTEM, Ext::TAG_SYSTEM)
                span.set_tag(Tracing::Metadata::Ext::TAG_KIND, Tracing::Metadata::Ext::SpanKind::TAG_CONSUMER)

                span.set_tag(Contrib::Kafka::Ext::TAG_KAFKA_BOOTSTRAP_SERVERS, bootstrap_servers) if bootstrap_servers

                span.resource = message.topic

                yield message
              end
            end
          end

          private

          def datadog_configuration(topic)
            Datadog.configuration.tracing[:karafka, topic]
          end
        end

        # Patcher enables patching of 'karafka' module.
        module Patcher
          include Contrib::Patcher

          ACTIVATE_FRAMEWORK_ONLY_ONCE = Core::Utils::OnlyOnce.new

          def self.target_version
            Integration.version
          end

          def self.patch
            require_relative "monitor"
            require_relative "framework"
            require_relative "../waterdrop"

            ::Karafka::Instrumentation::Monitor.prepend(Monitor)
            ::Karafka::Messages::Messages.prepend(MessagesPatch)

            if Contrib::WaterDrop::Integration.compatible?
              ::Karafka.monitor.subscribe("app.initialized") do |event|
                ACTIVATE_FRAMEWORK_ONLY_ONCE.run do
                  Contrib::Karafka::Framework.setup
                end

                Contrib::WaterDrop::Patcher.add_middleware(::Karafka.producer)
              end
            end
          end
        end
      end
    end
  end
end

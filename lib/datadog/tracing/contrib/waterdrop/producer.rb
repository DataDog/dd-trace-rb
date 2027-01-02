# frozen_string_literal: true

require_relative "ext"
require_relative "../kafka/ext"
require_relative "../karafka/kafka_config"

module Datadog
  module Tracing
    module Contrib
      module WaterDrop
        # Producer integration for WaterDrop
        module Producer
          %i[
            produce_many_sync
            produce_many_async
            produce_sync
            produce_async
          ].each do |method|
            define_method(method) do |messages|
              message_list = messages.is_a?(Hash) ? [messages] : messages
              return super(messages) unless any_topic_enabled?(message_list)

              Datadog::Tracing.trace(Ext::SPAN_PRODUCER, resource: "waterdrop.#{__method__}") do
                extract_span_tags(message_list)
                super(messages)
              end
            end
          end

          private

          def any_topic_enabled?(messages)
            integration = Datadog.configuration.tracing.fetch_integration(:waterdrop)
            messages.any? { |message| integration.topic_configuration(message[:topic])[:enabled] }
          end

          def extract_span_tags(messages)
            span = Datadog::Tracing.active_span
            return unless span

            topics = []
            partitions = []
            messages.each do |message|
              topics << message[:topic]
              partitions << message[:partition] if message.key?(:partition)
            end

            span.set_tag(Tracing::Metadata::Ext::TAG_KIND, Tracing::Metadata::Ext::SpanKind::TAG_PRODUCER)
            span.set_tag(Ext::TAG_PRODUCER, id)
            span.set_tag(Contrib::Karafka::Ext::TAG_MESSAGE_COUNT, messages.size)
            span.set_tag(Contrib::Ext::Messaging::TAG_SYSTEM, Contrib::Karafka::Ext::TAG_SYSTEM)

            span.set_tag(Contrib::Ext::Messaging::TAG_DESTINATION, topics.uniq.sort.join(","))
            span.set_tag(Contrib::Karafka::Ext::TAG_PARTITION, partitions.uniq.sort.join(",")) if partitions.any?

            bootstrap_servers = Contrib::Karafka::KafkaConfig.bootstrap_servers(config&.kafka)
            span.set_tag(Contrib::Kafka::Ext::TAG_KAFKA_BOOTSTRAP_SERVERS, bootstrap_servers) if bootstrap_servers
          end
        end
      end
    end
  end
end

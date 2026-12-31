# frozen_string_literal: true

require_relative "../../../distributed/fetcher"

module Datadog
  module Tracing
    module Contrib
      module Kafka
        module Distributed
          # Retrieves values from Kafka message headers.
          #
          # rdkafka 0.22+ and karafka-rdkafka return the values of a repeated header as an
          # Array (Kafka KIP-82); the last value is used, as with Kafka's Headers#lastHeader.
          class Fetcher < Tracing::Distributed::Fetcher
            def [](key)
              value = super
              value.is_a?(::Array) ? value.last : value
            end
          end
        end
      end
    end
  end
end

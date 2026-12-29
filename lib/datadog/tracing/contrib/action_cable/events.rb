# frozen_string_literal: true

require_relative "event"
require_relative "events/broadcast"
require_relative "events/perform_action"
require_relative "events/transmit"

module Datadog
  module Tracing
    module Contrib
      module ActionCable
        # Defines collection of instrumented ActionCable events
        module Events
          ALL = [
            Events::Broadcast,
            Events::PerformAction,
            Events::Transmit,
          ].freeze

          def self.all
            self::ALL
          end

          def self.subscriptions
            all.flat_map { |event| event.subscriptions.to_a }
          end

          def self.subscribe!
            all.each(&:subscribe!)
          end
        end
      end
    end
  end
end

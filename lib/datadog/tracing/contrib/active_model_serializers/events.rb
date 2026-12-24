# frozen_string_literal: true

require_relative "events/render"
require_relative "events/serialize"

module Datadog
  module Tracing
    module Contrib
      module ActiveModelSerializers
        # Defines collection of instrumented ActiveModelSerializers events
        module Events
          ALL = [
            Events::Render,
            Events::Serialize,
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

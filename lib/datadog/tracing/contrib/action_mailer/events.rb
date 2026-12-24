# frozen_string_literal: true

require_relative "events/process"
require_relative "events/deliver"

module Datadog
  module Tracing
    module Contrib
      module ActionMailer
        # Defines collection of instrumented ActionMailer events
        module Events
          ALL = [
            Events::Process,
            Events::Deliver,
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

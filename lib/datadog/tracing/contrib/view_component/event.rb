# frozen_string_literal: true

require_relative "../active_support/notifications/event"

module Datadog
  module Tracing
    module Contrib
      module ViewComponent
        # Defines basic behavior for a ViewComponent event.
        module Event
          def self.included(base)
            base.include(ActiveSupport::Notifications::Event)
            base.extend(ClassMethods)
          end

          # Class methods for ViewComponent events.
          module ClassMethods
            def configuration
              Datadog.configuration.tracing[:view_component]
            end
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require_relative "../patcher"
require_relative "events"

module Datadog
  module Tracing
    module Contrib
      module ViewComponent
        # Patcher enables patching of ViewComponent module.
        module Patcher
          include Contrib::Patcher

          def self.target_version
            Integration.version
          end

          def self.patch
            patch_renderer
          end

          def self.patch_renderer
            Events.subscribe!
          end
        end
      end
    end
  end
end

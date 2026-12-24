# frozen_string_literal: true

require_relative "../utils/view_path"

module Datadog
  module Tracing
    module Contrib
      module ViewComponent
        # common utilities for ViewComponent
        module Utils
          # in ViewComponent the component identifier includes the component full path
          # and it's better to avoid storing such information. This method
          # returns the relative path from the first `components/` folder or the file name
          # if a `components/` folder is not in the component full path.
          def self.normalize_component_identifier(identifier)
            return if identifier.nil?

            base_path = Datadog.configuration.tracing[:view_component][:component_base_path]
            Contrib::Utils::ViewPath.normalize(identifier, base_path: base_path)
          end
        end
      end
    end
  end
end

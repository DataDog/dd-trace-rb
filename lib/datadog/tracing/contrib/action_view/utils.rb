# frozen_string_literal: true

require_relative "../utils/view_path"

module Datadog
  module Tracing
    module Contrib
      module ActionView
        # common utilities for Rails
        module Utils
          # in Rails the template name includes the template full path
          # and it's better to avoid storing such information. This method
          # returns the relative path from the first `views/` folder or the file name
          # if a `views/` folder is not in the template full path.
          def self.normalize_template_name(name)
            return if name.nil?

            base_path = Datadog.configuration.tracing[:action_view][:template_base_path]
            Contrib::Utils::ViewPath.normalize(name, base_path: base_path)
          end
        end
      end
    end
  end
end

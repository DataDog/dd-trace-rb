# frozen_string_literal: true

module Datadog
  module Tracing
    module Contrib
      module Utils
        # Shortens view and component file paths to the part below the directory
        # that holds the views or components.
        module ViewPath
          # Returns the part of `path` after the first directory that `base_path`
          # names, or the file name when no directory in `path` matches.
          #
          # The Rails application root is removed from `path` before matching, so
          # a deployment directory above the application cannot match `base_path`.
          #
          # @param path [String] file path of a view or component
          # @param base_path [String] directory to cut at, such as `views/`
          # @return [String, nil] the shortened path, or nil when `path` holds no file name
          def self.normalize(path, base_path:)
            application_path = remove_application_root(path)
            index = directory_index(application_path, base_path)
            return application_path.split("/")[-1] unless index

            application_path[(index + base_path.length)..-1]
          end

          # Returns `path` without the Rails application root prefix.
          def self.remove_application_root(path)
            root = application_root
            root ? path.delete_prefix("#{root}/") : path
          end

          # Returns the Rails application root, or nil outside a Rails application.
          def self.application_root
            ::Rails.root if defined?(::Rails) && ::Rails.respond_to?(:root)
          end

          # Returns the index where `base_path` starts in `path`, or nil. `base_path`
          # matches only at the start of a directory name, so `views/` does not
          # match `my_views/`.
          def self.directory_index(path, base_path)
            return 0 if path.start_with?(base_path)

            separated_base_path = base_path.start_with?("/") ? base_path : "/#{base_path}"
            index = path.index(separated_base_path)
            index + separated_base_path.length - base_path.length if index
          end

          private_class_method :remove_application_root, :application_root, :directory_index
        end
      end
    end
  end
end

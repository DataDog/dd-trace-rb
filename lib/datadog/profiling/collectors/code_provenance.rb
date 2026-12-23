# frozen_string_literal: true

require "json"

module Datadog
  module Profiling
    module Collectors
      # This class acts as both a collector and a recorder, gathering and serializing library metadata.
      # This metadata powers grouping and categorization of stack trace data.
      #
      # We report paths for Ruby's standard library and every activated gem so the profiler can
      # identify which library a frame belongs to. Bundler can activate a gem without requiring
      # any of its files, so a gem's presence here doesn't imply the application used it.
      class CodeProvenance
        # @rbs standard_library_path: ::String
        # @rbs ruby_native_filename: ::String?
        # @rbs return: void
        def initialize(
          standard_library_path: RbConfig::CONFIG.fetch("rubylibdir"),
          ruby_native_filename: Datadog::Profiling::Collectors::Stack._native_ruby_native_filename
        )
          standard_library = Library.new(
            kind: "standard library",
            name: "stdlib",
            version: RUBY_VERSION,
            path: standard_library_path,
            extra_paths: [ruby_native_filename],
          )
          @libraries_by_name = {standard_library.name => standard_library}
          @executable_paths = [Gem.bindir, bundler_bin_path].uniq.compact.freeze
          @json_cache = nil
        end

        # @rbs loaded_specs: ::Array[::Gem::BasicSpecification]
        # @rbs return: self
        def refresh(loaded_specs: Gem.loaded_specs.values)
          record_loaded_specs(loaded_specs)

          self
        end

        #: () -> ::String
        def generate_json
          @json_cache ||= JSON.generate(v1: libraries_by_name.values).freeze
        end

        private

        attr_reader :libraries_by_name #: ::Hash[::String, Library]
        attr_reader :json_cache #: ::String?
        attr_reader :executable_paths #: ::Array[::String]

        #: (::Array[::Gem::BasicSpecification]) -> void
        def record_loaded_specs(loaded_specs)
          loaded_specs.each do |spec|
            next if libraries_by_name.key?(spec.name)

            extra_paths = [(spec.extension_dir if spec.extensions.any?)]
            spec.executables&.each do |executable|
              executable_paths.each do |path|
                extra_paths << File.join(path, executable)
              end
            end

            libraries_by_name[spec.name] = Library.new(
              kind: "library",
              name: spec.name,
              version: spec.version,
              path: spec.gem_dir,
              extra_paths: extra_paths,
            )

            # We found a new library, let's bust the cache
            @json_cache = nil
          end
        end

        # This is intended to mirror bundler's `Bundler.bin_path` with one key difference: the bundler version of the
        # method **tries to create the path** if it doesn't exist, whereas our version doesn't.
        #
        # This "try to create the path" is annoying because creating the path can fail if e.g. the app doesn't have
        # permissions to do that, see https://github.com/DataDog/dd-trace-rb/issues/5137.
        # Thus we have our own version that a) Avoids creating the path, and b) Rescues exceptions to avoid any
        # bundler complaints here impacting the application. (Bundler tends to go "something is wrong, raise!" which
        # I think makes a lot of sense given how bundler is intended to be used, but for this our kind of "ask a few
        # questions usage" it's not what we want.)
        #: () -> ::String?
        def bundler_bin_path
          return unless defined?(Bundler)

          path = Bundler.settings[:bin] || "bin"
          root = Bundler.root
          result = Pathname.new(path).expand_path(root).expand_path
          result.to_s
        rescue Exception => e # rubocop:disable Lint/RescueException
          Datadog.logger.debug(
            "CodeProvenance#bundler_bin_path failed. " \
            "Cause: #{e.class}: #{e.message} Location: #{Array(e.backtrace).first}",
          )
          nil
        end

        # Represents metadata we have for a ruby gem
        #
        # Important note: This class gets encoded to JSON with the built-in JSON gem. But, we've found that in some
        # buggy cases, some Ruby gems monkey patch the built-in JSON gem and forget to call #to_json, and instead
        # encode this class instance-field-by-instance-field.
        #
        # Thus, this class was setup to match the JSON output. Take this into consideration if you are adding new
        # fields. (Also, we have a spec for this)
        class Library
          # @rbs @kind: ::String
          # @rbs @name: ::String
          # @rbs @version: ::String
          # @rbs @paths: ::Array[::String]

          attr_reader :kind #: ::String
          attr_reader :name #: ::String
          attr_reader :version #: ::String

          # @rbs kind: ::String
          # @rbs name: ::String
          # @rbs version: ::String | ::Gem::Version
          # @rbs path: ::String
          # @rbs extra_paths: ::Array[::String?]
          # @rbs return: void
          def initialize(kind:, name:, version:, path:, extra_paths:)
            extra_paths = Array(extra_paths).compact.reject(&:empty?).map { |p| p.dup.freeze }
            @kind = kind.freeze
            @name = name.dup.freeze
            @version = version.to_s.dup.freeze
            @paths = [path.dup.freeze, *extra_paths].freeze
            freeze
          end

          #: (?::JSON::State?) -> ::String
          def to_json(arg = nil)
            {kind: @kind, name: @name, version: @version, paths: @paths}.to_json(arg)
          end
        end
      end
    end
  end
end

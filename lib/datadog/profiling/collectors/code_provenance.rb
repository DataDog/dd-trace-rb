# frozen_string_literal: true

require "set"
require "json"

module Datadog
  module Profiling
    module Collectors
      # Collects library metadata for loaded files ($LOADED_FEATURES) in the Ruby VM.
      # The output of this class is a list of libraries which have been require'd (in particular, this is
      # not a list of ALL installed libraries).
      # A library is included in the profile once a required file matches its path.
      #
      # Note that in situations where a library's path is nested inside another library, both of them can be included even
      # if only the nested library was required. This helps make the maching easier, at the cost of perhaps including
      # extra libraries that would not have been included.
      #
      # This metadata powers grouping and categorization of stack trace data.
      #
      # This class acts both as a collector (collecting data) as well as a recorder (records/serializes it)
      class CodeProvenance
        # @rbs standard_library_path: ::String
        # @rbs ruby_native_filename: ::String?
        # @rbs return: void
        def initialize(
          standard_library_path: RbConfig::CONFIG.fetch("rubylibdir"),
          ruby_native_filename: Datadog::Profiling::Collectors::Stack._native_ruby_native_filename
        )
          @recorded_library_names = Set.new
          @unseen_libraries_by_path = {}
          @seen_files = Set.new
          @seen_libraries = [
            Library.new(
              kind: "standard library",
              name: "stdlib",
              version: RUBY_VERSION,
              path: standard_library_path,
              extra_paths: [ruby_native_filename],
            ),
          ]
          @executable_paths = [Gem.bindir, bundler_bin_path].uniq.compact.freeze
        end

        # @rbs loaded_files: ::Array[::String]
        # @rbs loaded_specs: ::Array[::Gem::BasicSpecification]
        # @rbs return: self
        def refresh(loaded_files: $LOADED_FEATURES, loaded_specs: Gem.loaded_specs.values)
          record_loaded_specs(loaded_specs)
          record_loaded_files(loaded_files, common_library_prefix)

          self
        end

        #: () -> ::String
        def generate_json
          JSON.generate(v1: seen_libraries)
        end

        private

        attr_reader :recorded_library_names #: Set[String]
        attr_reader :unseen_libraries_by_path #: ::Hash[::String, Library]
        attr_reader :seen_files #: ::Set[::String]
        attr_reader :seen_libraries #: Array[Library]
        attr_reader :executable_paths #: ::Array[::String]

        #: (Library) -> void
        def record_library(library)
          recorded_library_names << library.name

          # Ensure we have a trailing slash so we don't accidentally match `/home/foo.rb` to a `/home/foo` gem
          path_with_trailing_slash = File.join(library.path, "/")

          unseen_libraries_by_path[path_with_trailing_slash] = library
        end

        # Ruby hash maps are guaranteed to keep the insertion order of keys. Here, we sort @unseen_libraries_by_path so
        # that the hash can be iterated in reverse order of paths.
        #
        # Why we do this: We do this to make sure that if there are libraries with paths that are prefixes of other
        # libraries, e.g. '/home/foo' and '/home/foo/bar', we match to the longest unseen path first.
        # When reverse sorting paths as strings, '/home/foo/bar' will come before '/home/foo'.
        #
        # This way, when we iterate the @unseen_libraries_by_path hash, we know the first hit will also be the longest.
        # (Note that because we remove a library after we've seen it, after matching '/home/foo/bar' it's quite likely
        # that we'll also match '/home/foo', and that's an accepted trade-off to make this matching cheaper -- the
        # backend doesn't particularly mind and will do the correct thing)
        #: () -> void
        def sort_libraries_by_longest_path_first
          @unseen_libraries_by_path = @unseen_libraries_by_path.sort.reverse!.to_h
        end

        #: (::Array[::Gem::BasicSpecification]) -> void
        def record_loaded_specs(loaded_specs)
          recorded_library = false

          loaded_specs.each do |spec|
            next if recorded_library_names.include?(spec.name)

            extra_paths = [(spec.extension_dir if spec.extensions.any?)]
            spec.executables&.each do |executable|
              executable_paths.each do |path|
                extra_paths << File.join(path, executable)
              end
            end

            record_library(
              Library.new(
                kind: "library",
                name: spec.name,
                version: spec.version,
                path: spec.gem_dir,
                extra_paths: extra_paths,
              ),
            )
            recorded_library = true
          end

          sort_libraries_by_longest_path_first if recorded_library
        end

        #: (::Array[::String], String) -> void
        def record_loaded_files(loaded_files, common_prefix)
          unmatched_directories = Set.new #: Set[String]

          loaded_files.each do |file_path|
            next if seen_files.include?(file_path)

            seen_files << file_path

            # Quickly check if the current file is even inside any of the unseen_libraries_by_path
            next unless file_path.start_with?(common_prefix)

            # Cache result of checking the directory
            directory = File.dirname(file_path)
            next if unmatched_directories.include?(directory)

            # NOTE: Don't use .find, it allocates a lot more memory (see commit that added this note for details)
            matched = unseen_libraries_by_path.any? do |library_path, library|
              next unless file_path.start_with?(library_path)

              seen_libraries << library
              # We accept that another file from a nested gem can mark its enclosing gem as seen
              # so that later files only have to be checked against libraries still awaiting a match.
              unseen_libraries_by_path.delete(library_path)
            end

            # After a hit, a sibling file can still match an enclosing gem, hence we don't cache a directory as
            # unmatched in that situation, since it could still match again
            unmatched_directories << directory unless matched
          end
        end

        # @rbs return: String
        def common_library_prefix
          return "" if unseen_libraries_by_path.empty?

          paths = unseen_libraries_by_path.keys
          prefix = paths.first.dup #: String

          # In a sorted collection, a prefix shared by the first and last paths contains every path between them.
          last = paths.last #: String
          prefix.chop! until last.start_with?(prefix)
          prefix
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

          #: () -> ::String
          def path
            @paths.first
          end
        end
      end
    end
  end
end

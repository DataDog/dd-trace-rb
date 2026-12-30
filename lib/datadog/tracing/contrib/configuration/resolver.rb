# frozen_string_literal: true

module Datadog
  module Tracing
    module Contrib
      module Configuration
        # Resolves an integration-specific matcher to an associated
        # object.
        #
        # Integrations that perform any configuration matching
        # based on patterns might want to override this class
        # to provide richer matching. For example, match configuration
        # based on: HTTP request parameters, request headers,
        # async queue name.
        #
        # When overriding this class, for simple use cases, only
        # overriding `#parse_matcher` might suffice. See
        # `#parse_matcher`'s documentation for more information.
        class Resolver
          attr_reader :configurations

          def initialize
            @configurations = {}
          end

          # Adds a new `matcher`, associating with it a `value`.
          #
          # This `value` is returned when `#resolve` is called
          # with a matching value for this matcher. When multiple
          # matchers would match, `#resolve` returns the latest
          # added one.
          #
          # The `matcher` can be transformed internally by the
          # `#parse_matcher` method before being stored.
          #
          # The `value` can also be retrieved by calling `#get`
          # with the same `matcher` added by this method.
          #
          # @param [Object] matcher integration-specific matcher
          # @param [Object] value arbitrary value to be associated with `matcher`
          def add(matcher, value)
            @configurations[parse_matcher(matcher)] = value
          end

          # Adds a new `matcher`, associating with it a `value`, with lower
          # precedence than every matcher already added.
          #
          # When multiple matchers would match, `#resolve` returns `value`
          # only if no matcher added before it matches. Matchers added later
          # by `#add` take precedence over it. When `matcher` is already
          # added, its value is replaced and its precedence is kept.
          #
          # @param [Object] matcher integration-specific matcher
          # @param [Object] value arbitrary value to be associated with `matcher`
          # @return [Object] `value`
          def add_fallback(matcher, value)
            parsed_matcher = parse_matcher(matcher)

            if configurations.key?(parsed_matcher)
              configurations[parsed_matcher] = value
            else
              @configurations = {parsed_matcher => value}.merge!(configurations)
            end

            value
          end

          # Retrieves the stored value for a `matcher`
          # previously stored by `#add`.
          #
          # @param [Object] matcher integration-specific matcher
          # @return [Object] previously stored `value` from `#add`, or `nil` if not found
          def get(matcher)
            @configurations[parse_matcher(matcher)]
          end

          # Matches an arbitrary value against the configured
          # matchers previously set with `#add`.
          #
          # If multiple matchers would match, returns the latest one.
          #
          # @param [Object] value integration-specific value
          # @return [Object] matching `value` configured at `#add`, or `nil` if none match
          def resolve(value)
            @configurations[value]
          end

          protected

          # Converts `matcher` into an appropriate key
          # for the internal Hash storage.
          #
          # It's recommended to override this method,
          # instead of the public methods, if the
          # integration can simply convert both
          # `matcher` (provided to `#add`) and `value`
          # (provided to `#resolve`) to the same value.
          #
          # @param [Object] matcher integration-specific matcher
          # @return [Object] processed matcher
          def parse_matcher(matcher)
            matcher
          end
        end

        # The {CachingResolver} is a mixin that provides caching functionality to the {Resolver} class.
        # This is useful when {Resolver#resolve} values that are expensive to compute.
        # This is a size-limited, FIFO cache.
        #
        # @example
        #   class MyResolver < Datadog::Tracing::Contrib::Configuration::Resolver
        #     prepend Datadog::Tracing::Contrib::Configuration::CachingResolver
        #     # ...
        #   end
        module CachingResolver
          # @param [Integer] cache_limit maximum number of entries to cache
          def initialize(*args, cache_limit: 200)
            super(*args)

            @cache_limit = cache_limit
            # Workaround for Ruby VM < 3.2.8, < 3.3.8 and < 3.4.3 (see https://bugs.ruby-lang.org/issues/21170)
            # We initialize the hash with 10 dummy entries + clear it to force Ruby to use an
            # "st_table" representation for the Hash, not an "ar_table" (since Ruby will not
            # shrink a Hash using an "st_table" back to an "ar_table")
            @cache = Hash[*1..20]
            @cache.clear
            # Workaround for the segfault from https://github.com/DataDog/dd-trace-rb/issues/5718#issuecomment-4421844775.
            # It crashes on a simple {Hash} lookup, {Hash#key?}, called from `@cache.fetch(value)`.
            # Using an identity-based {Hash} avoids {Hash#key?} calls.
            # We should attempt to remove this workaround when we only support Ruby 4+,
            # as large change around the crash site was done in that version (https://github.com/ruby/ruby/pull/14039/changes#diff-884a5a8a369ef1b4c7597e00aa65974cec8c5f54f25f03ad5d24848f64892869R1743),
            # where `RClass.cc_table` (the NULL dereferenced pointer) became a GC-managed object,
            @cache.compare_by_identity
          end

          # (see Resolver#resolve)
          def resolve(value)
            @cache.fetch(value) do
              if @cache.size >= @cache_limit
                @cache.shift # Remove the oldest entry if cache is full
              end

              @cache[value] = super
            end
          end

          # (see Resolver#add)
          def add(matcher, value)
            reset_cache # Bust the cache when a new matcher is added
            super
          end

          # (see Resolver#add_fallback)
          def add_fallback(matcher, value)
            reset_cache
            super
          end

          # Clears the internal cache.
          def reset_cache
            @cache.clear
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

module Datadog
  module Core
    module Utils
      # Coercions of arbitrary values to Ruby core types.
      module Coercion
        # Coerces +value+ to an Integer when it is an Integer or a base-10
        # integer String, returning nil otherwise.
        def self.integer(value)
          case value
          when Integer then value
          when String then value.to_i if value.match?(/\A-?\d+\z/)
          end
        end
      end
    end
  end
end

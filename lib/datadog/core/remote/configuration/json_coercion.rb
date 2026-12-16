# frozen_string_literal: true

module Datadog
  module Core
    module Remote
      class Configuration
        # Coercions from parsed remote-configuration JSON values to Ruby types.
        module JSONCoercion
          class << self
            # Coerces +value+ to an Integer when it is an Integer or a base-10
            # integer String, returning nil otherwise.
            def coerce_integer(value)
              case value
              when Integer then value
              when String then value.to_i if value.match?(/\A-?\d+\z/)
              end
            end
          end
        end
      end
    end
  end
end

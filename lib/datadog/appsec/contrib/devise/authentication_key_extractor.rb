# frozen_string_literal: true

module Datadog
  module AppSec
    module Contrib
      module Devise
        module AuthenticationKeyExtractor
          def self.extract_login_key(resource_class)
            keys = resource_class.authentication_keys

            # NOTE: Devise accepts an Array of required keys, or a Hash where `false`
            #       marks a key as optional, e.g. `{email: false, username: true}`.
            #       The first required key is the login, or the first key if all are optional.
            if keys.is_a?(Hash)
              keys.key(true) || keys.keys.first
            else
              keys.first
            end
          end
        end
      end
    end
  end
end

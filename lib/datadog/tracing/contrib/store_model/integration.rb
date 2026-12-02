# frozen_string_literal: true

require_relative "../integration"
require_relative "configuration/settings"
require_relative "patcher"

module Datadog
  module Tracing
    module Contrib
      module StoreModel
        # Description of StoreModel integration
        class Integration
          include Contrib::Integration

          MINIMUM_VERSION = Gem::Version.new("1.0.0")

          # @public_api Changing the integration name or integration options can cause breaking changes
          register_as :store_model

          def self.version
            Gem.loaded_specs["store_model"]&.version
          end

          def self.loaded?
            !defined?(::StoreModel::Types::One).nil?
          end

          def self.compatible?
            version = self.version
            super && !version.nil? && version >= MINIMUM_VERSION
          end

          # Opt-in only: every StoreModel attribute read or write creates a span.
          def auto_instrument?
            false
          end

          def new_configuration
            Configuration::Settings.new
          end

          def patcher
            Patcher
          end
        end
      end
    end
  end
end

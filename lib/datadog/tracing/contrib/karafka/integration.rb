# frozen_string_literal: true

require_relative "../integration"
require_relative "../configuration/resolvers/pattern_resolver"
require_relative "configuration/settings"
require_relative "patcher"
require_relative "topic_name_matching"

module Datadog
  module Tracing
    module Contrib
      module Karafka
        # Description of Kafka integration
        class Integration
          include Contrib::Integration
          include TopicNameMatching

          # Minimum version of the Karafka library that we support
          # https://karafka.io/docs/Versions-Lifecycle-and-EOL/#versioning-strategy
          MINIMUM_VERSION = Gem::Version.new("2.3.0")

          # @public_api Changing the integration name or integration options can cause breaking changes
          register_as :karafka, auto_patch: false

          def self.version
            Gem.loaded_specs["karafka"]&.version
          end

          def self.loaded?
            !defined?(::Karafka).nil?
          end

          def self.compatible?
            super && version >= MINIMUM_VERSION
          end

          def new_configuration
            Configuration::Settings.new
          end

          def patcher
            Patcher
          end

          def resolver
            @resolver ||= Contrib::Configuration::Resolvers::PatternResolver.new
          end
        end
      end
    end
  end
end

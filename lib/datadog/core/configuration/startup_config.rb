# frozen_string_literal: true

require "json"

module Datadog
  module Core
    module Configuration
      # @api private
      module StartupConfig
        MUTEX = Mutex.new
        MANIFEST_PATH = File.expand_path("../../../../supported-configurations.json", __dir__).freeze
        POLICY = {booleans: "ruby", numbers: "ruby_integer", arrays: "ruby"}.freeze
        private_constant :MUTEX, :MANIFEST_PATH, :POLICY

        def self.resolve(layers)
          sources = MUTEX.synchronize do
            startup_sources(layers) || resolve_layers(layers)
          end
          return unless sources && sources.length == layers.length

          sources.each_with_object({}) do |source, values_by_origin|
            resolved = source["value"]
            next if resolved.nil?

            value = resolved["value"]
            case resolved["kind"]
            when "array"
              value = value.map { |item| item["value"].dup }
            when "map"
              value = value.transform_values(&:dup)
            when "string"
              value = value.dup
            when "number"
              case value
              when "Infinity" then value = Float::INFINITY
              when "-Infinity" then value = -Float::INFINITY
              end
            end
            values_by_origin[source["origin"]] = [value, source["config_id"]&.dup] unless value.nil?
          end
        rescue EncodingError, JSON::GeneratorError, JSON::ParserError, RuntimeError
          nil
        end

        def self.startup_sources(layers)
          return if layers.any? { |layer| layer[:origin] == "code" }

          @startup_sources = capture_startup_sources unless defined?(@startup_sources)
          return unless @startup_sources

          layers.map do |layer|
            entry = layer[:entries].first
            source = @startup_sources[[entry[:name], layer[:origin]]]
            return unless source && source["input"] == entry[:value] && source["config_id"] == entry[:config_id]

            source
          end
        end

        def self.capture_startup_sources
          stable_config = StableConfig.configuration
          entries = [:local, :fleet].flat_map do |source|
            settings = stable_config.fetch(source, {})
            settings.fetch(:config, {}).map do |name, value|
              {name: name, value: value, source: "#{source}_stable_config", config_id: settings[:id]}
            end
          end
          reply = JSON.parse(CoreConfigResolver.new.request(JSON.generate(
            version: 1,
            operation: "resolve_startup",
            resolved_only: true,
            skip_defaults: true,
            report_sources: true,
            policy: POLICY,
            manifest: {kind: "path", value: MANIFEST_PATH},
            environment: DATADOG_ENV.to_h,
            stable_config: {entries: entries, warnings: []},
          )))
          return unless reply["status"] == "complete"

          reply["sources"].each_with_object({}) do |source, result|
            result[[source["name"], source["origin"]]] = source
          end
        rescue EncodingError, JSON::GeneratorError, JSON::ParserError, RuntimeError => error
          Datadog.config_init_logger.debug { "Unable to capture libdatadog startup configuration: #{error.class}" }
          nil
        end

        def self.resolve_layers(layers)
          request = {
            version: 1,
            operation: "resolve",
            resolved_only: true,
            inputs: {skip_defaults: true, report_sources: true, layers: layers},
          }
          resolver = @resolver
          unless resolver
            resolver = CoreConfigResolver.new
            request.merge!(
              operation: "initialize",
              policy: POLICY,
              manifest: {kind: "path", value: MANIFEST_PATH},
            )
          end
          reply = JSON.parse(resolver.request(JSON.generate(request)))
          if reply["status"] == "complete"
            @resolver ||= resolver
            reply["sources"]
          end
        end

        private_class_method :startup_sources, :capture_startup_sources, :resolve_layers
      end
    end
  end
end

# frozen_string_literal: true

require "json"

module Datadog
  module Core
    module Configuration
      # @api private
      module StartupConfig
        MUTEX = Mutex.new
        private_constant :MUTEX

        def self.resolve(layers)
          request = {
            version: 1,
            operation: "resolve",
            resolved_only: true,
            inputs: {skip_defaults: true, report_sources: true, layers: layers},
          }
          reply = MUTEX.synchronize do
            resolver = @resolver
            payload = if resolver
              request
            else
              resolver = CoreConfigResolver.new
              configuration_directory = __dir__ #: String
              request.merge(
                operation: "initialize",
                policy: {booleans: "ruby", numbers: "ruby_integer", arrays: "ruby"},
                manifest: {
                  kind: "path",
                  value: File.expand_path("../../../../supported-configurations.json", configuration_directory),
                },
              )
            end
            response = JSON.parse(resolver.request(JSON.generate(payload)))
            @resolver ||= resolver if response["status"] == "complete"
            response
          end
          return unless reply["status"] == "complete" && reply["sources"].length == layers.length

          reply["sources"].each_with_object({}) do |source, values_by_origin|
            resolved = source["value"]
            next if resolved.nil?

            value = resolved["value"]
            case resolved["kind"]
            when "array"
              value = value.map { |item| item["value"] }
            when "number"
              case value
              when "Infinity" then value = Float::INFINITY
              when "-Infinity" then value = -Float::INFINITY
              end
            end
            values_by_origin[source["origin"]] = [value, source["config_id"]] unless value.nil?
          end
        rescue EncodingError, JSON::GeneratorError, JSON::ParserError, RuntimeError
          nil
        end
      end
    end
  end
end

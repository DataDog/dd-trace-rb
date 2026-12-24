# frozen_string_literal: true

require "uri"

require_relative "flag_selection"
require_relative "../evaluator_capabilities"

module Datadog
  module OpenFeature
    module Configuration
      # Validated endpoint for agentless Feature Flags configuration delivery.
      class AgentlessEndpoint
        DEFAULT_SITE = "datadoghq.com"
        AGENTLESS_SUBDOMAIN = "ufc-server.ff-cdn"
        CONFIGURATION_PATH = "/api/v2/feature-flagging/config/rules-based/server"
        INVALID_SITE_CHARACTERS = /[\s\/?#@:]/
        INTERNAL_WHITESPACE = /\s/

        class << self
          def build(site:, environment:, base_url: nil, logger: Datadog.logger)
            if base_url
              build_custom(base_url, logger)
            else
              build_managed(site, environment, logger)
            end
          end

          private

          def build_custom(base_url, logger)
            unless base_url.ascii_only?
              logger.warn("Feature Flags agentless base URL is invalid; agentless delivery is disabled")
              return
            end

            if base_url.match?(INTERNAL_WHITESPACE)
              logger.warn("Feature Flags agentless base URL contains whitespace; agentless delivery is disabled")
              return
            end

            uri = URI.parse(base_url)
            unless uri.is_a?(URI::HTTP) && uri.absolute? && uri.host
              logger.warn("Feature Flags agentless base URL must be an absolute HTTP or HTTPS URL; agentless delivery is disabled")
              return
            end

            uri.path = CONFIGURATION_PATH if uri.path.to_s.empty? || uri.path == "/"
            new(uri, managed: false)
          rescue URI::InvalidURIError
            logger.warn("Feature Flags agentless base URL is invalid; agentless delivery is disabled")
            nil
          end

          def build_managed(site, environment, logger)
            string_site = site.to_s
            unless string_site.ascii_only?
              logger.warn("Feature Flags site is invalid; agentless delivery is disabled")
              return
            end

            normalized_site = string_site.strip.downcase
            normalized_site = DEFAULT_SITE if normalized_site.empty?
            if normalized_site.match?(INVALID_SITE_CHARACTERS)
              logger.warn("Feature Flags site is invalid; agentless delivery is disabled")
              return
            end

            query = environment.nil? ? nil : URI.encode_www_form(dd_env: environment)
            uri = URI::HTTPS.build(
              host: "#{AGENTLESS_SUBDOMAIN}.#{normalized_site}",
              path: CONFIGURATION_PATH,
              query: query,
            )
            if EvaluatorCapabilities.dependent_flags?
              capable_uri = uri.dup
              capability = "cap_dependent-flags-variant-key=v1"
              capable_uri.query = query ? "#{query}&#{capability}" : capability
              if capable_uri.to_s.bytesize <= FlagSelection::MAX_URL_BYTES
                uri = capable_uri
              else
                logger.warn(
                  "Feature Flags capability negotiation would make the agentless request URL too long; " \
                    "dependent flags are disabled",
                )
              end
            end

            new(uri, managed: true)
          rescue URI::InvalidComponentError
            logger.warn("Feature Flags site is invalid; agentless delivery is disabled")
            nil
          end
        end

        attr_reader :uri

        def initialize(uri, managed:, flag_selection_sent: false)
          @uri = uri
          @managed = managed
          @flag_selection_sent = flag_selection_sent
        end

        def managed?
          @managed
        end

        def flag_selection_sent?
          @flag_selection_sent
        end

        # Returns nil when the selection would make the request URL too long.
        def with_flag_selection(selection)
          selected_uri = uri.dup
          query = uri.query.to_s
          selected_uri.query = query.empty? ? selection.query : "#{query}&#{selection.query}"
          return if selected_uri.to_s.bytesize > FlagSelection::MAX_URL_BYTES

          self.class.new(selected_uri, managed: managed?, flag_selection_sent: true)
        # URI.parse keeps an incomplete percent escape at the end of a custom query, but #query= rejects it once text follows.
        rescue URI::InvalidURIError
          nil
        end

        # Excludes userinfo, path, and query, which may carry credentials.
        def origin
          origin = "#{uri.scheme}://#{uri.host}"
          (uri.port == uri.default_port) ? origin : "#{origin}:#{uri.port}"
        end
      end
    end
  end
end

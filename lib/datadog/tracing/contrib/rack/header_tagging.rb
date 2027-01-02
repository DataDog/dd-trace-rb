# frozen_string_literal: true

require_relative "header_collection"
require_relative "../utils/quantization/http"

module Datadog
  module Tracing
    module Contrib
      module Rack
        # Matches Rack-style headers with a matcher and sets matching headers into a span.
        module HeaderTagging
          DATADOG_REQUEST_ATTRIBUTION_HEADERS = [
            "x-datadog-endpoint-scan",
            "x-datadog-security-test",
          ].freeze

          # Headers whose values are URLs. Their values are quantized before
          # tagging so query-string content (which may carry PII) is stripped.
          HEADERS_WITH_URLS = %w[
            Referer
            Location
          ].freeze

          # Tags +span+ with the configured request headers of +env+.
          #
          # @param span [SpanOperation] the span to tag
          # @param env [Hash, Header::RequestHeaderCollection] the Rack env
          # @param configuration [Contrib::Configuration::Settings] the
          #   integration configuration
          # @return [void]
          def self.tag_request_headers(span, env, configuration)
            # Wrap env in a case-insensitive Rack-style accessor.
            headers = env.is_a?(Header::RequestHeaderCollection) ? env : Header::RequestHeaderCollection.new(env)

            # Use global DD_TRACE_HEADER_TAGS if integration-level configuration is not provided
            tags = if configuration.using_default?(:headers) && !Datadog.configuration.tracing.using_default?(:header_tags)
              Datadog.configuration.tracing.header_tags.request_tags(headers) do |header, header_value|
                header_tag_value(header, header_value, configuration)
              end
            else
              whitelist = configuration[:headers][:request] || []
              whitelist.each_with_object({}) do |header, result|
                header_value = headers.get(header)
                unless header_value.nil?
                  header_tag = Tracing::Metadata::Ext::HTTP::RequestHeaders.to_tag(header)
                  result[header_tag] = header_tag_value(header, header_value, configuration)
                end
              end
            end

            span.set_tags(tags)
            tag_datadog_request_attribution_headers(span, headers)
          end

          # Tags +span+ with the configured headers of a Rack response.
          #
          # @param span [SpanOperation] the span to tag
          # @param headers [Hash] the Rack response headers
          # @param configuration [Contrib::Configuration::Settings] the
          #   integration configuration
          # @return [void]
          def self.tag_response_headers(span, headers, configuration)
            headers = Core::Utils::Hash::CaseInsensitiveWrapper.new(headers) # Make header access case-insensitive

            # Use global DD_TRACE_HEADER_TAGS if integration-level configuration is not provided
            tags = if configuration.using_default?(:headers) && !Datadog.configuration.tracing.using_default?(:header_tags)
              Datadog.configuration.tracing.header_tags.response_tags(headers) do |header, header_value|
                header_tag_value(header, header_value, configuration)
              end
            else
              whitelist = configuration[:headers][:response] || []
              whitelist.each_with_object({}) do |header, result|
                header_value = headers[header]

                next if header_value.nil?

                header_tag = Tracing::Metadata::Ext::HTTP::ResponseHeaders.to_tag(header)
                tag_value = header_tag_value(header, header_value, configuration)

                # Maintain the value format between Rack 2 and 3
                #
                # Rack 2.x => { 'foo' => 'bar,baz' }
                # Rack 3.x => { 'foo' => ['bar', 'baz'] }
                result[header_tag] = if tag_value.is_a? Array
                  tag_value.join(",")
                else
                  tag_value
                end
              end
            end

            span.set_tags(tags)
          end

          # Returns the span tag value of a captured header. The URL in a
          # URL-valued header is quantized; other headers keep their value.
          #
          # @param header [String] the header name as configured
          # @param header_value [String, Array<String>] the header value
          # @param configuration [Contrib::Configuration::Settings] the
          #   integration configuration
          # @return [String, Array<String>] the tag value
          #
          # @api private
          private_class_method def self.header_tag_value(header, header_value, configuration)
            return header_value unless HEADERS_WITH_URLS.any? { |url_header| url_header.casecmp?(header) }

            # HeaderTagging is shared across integrations (Rack, Sinatra, ...).
            # Only Rack defines the :quantize option, so integrations without it
            # fall back to default quantization rather than raising InvalidOptionError.
            quantize_options = (configuration.option_defined?(:quantize) && configuration[:quantize]) || {}

            # A Rack 3 multi-value header is an Array. Each URL is quantized on
            # its own because the URL parser reads joined URLs as a single URL.
            if header_value.is_a?(Array)
              header_value.map { |url| Contrib::Utils::Quantization::HTTP.url(url, quantize_options) }.join(",")
            else
              Contrib::Utils::Quantization::HTTP.url(header_value, quantize_options)
            end
          end

          # Datadog-originated requests use these headers for request attribution.
          # They are tagged independently of user-configured header tagging so
          # downstream systems can distinguish them from regular application traffic.
          #
          # @api private
          private_class_method def self.tag_datadog_request_attribution_headers(span, headers)
            DATADOG_REQUEST_ATTRIBUTION_HEADERS.each do |header|
              header_value = headers.get(header)
              next unless header_value

              header_tag = Tracing::Metadata::Ext::HTTP::RequestHeaders.to_tag(header)
              span.set_tag(header_tag, header_value)
            end
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

module Datadog
  module Tracing
    module Configuration
      module HTTP
        # Datadog tracing supports capturing HTTP request and response headers as span tags.
        #
        # The provided configuration String for this feature has to be pre-processed to
        # allow for ease of utilization by each HTTP integration.
        #
        # This class process configuration, stores the result, and provides methods to
        # utilize this configuration.
        class HeaderTags
          # @param header_tags [Array<String>] The list of strings from DD_TRACE_HEADER_TAGS.
          def initialize(header_tags)
            @request_headers = {}
            @response_headers = {}
            @header_tags = header_tags

            @header_tags.each do |header_tag|
              header, tag = header_tag.split(":", 2)

              next unless header # Empty string guard

              if tag && !tag.empty?
                # When a custom tag name is provided, use that name for both
                # request and response tags.
                normalized_tag = Tracing::Metadata::Ext::HTTP::Headers.to_tag(tag, allow_nested: true)
                request = response = normalized_tag
              else
                # Otherwise, use our internal pattern of
                # "http.{request|response}.headers.{header}" as tag name.
                request = Tracing::Metadata::Ext::HTTP::RequestHeaders.to_tag(header)
                response = Tracing::Metadata::Ext::HTTP::ResponseHeaders.to_tag(header)
              end

              @request_headers[header] = request
              @response_headers[header] = response
            end
          end

          # Receives a case insensitive hash with the request headers and returns
          # a list of tag names and values that can be set in a span.
          #
          # When a block is given, the tag value is the block's return value.
          #
          # @param headers [#[]] the case insensitive request headers
          # @yieldparam header_name [String] the header name as configured
          # @yieldparam header_value [String, Array<String>] the header value
          # @yieldreturn [String, Array<String>] the tag value
          # @return [Array<Array(String, String), Array(String, Array<String>)>]
          def request_tags(headers, &block)
            collect_tags(@request_headers, headers, &block)
          end

          # Receives a case insensitive hash with the response headers and returns
          # a list of tag names and values that can be set in a span.
          #
          # When a block is given, the tag value is the block's return value.
          #
          # @param headers [#[]] the case insensitive response headers
          # @yieldparam header_name [String] the header name as configured
          # @yieldparam header_value [String, Array<String>] the header value
          # @yieldreturn [String, Array<String>] the tag value
          # @return [Array<Array(String, String), Array(String, Array<String>)>]
          def response_tags(headers, &block)
            collect_tags(@response_headers, headers, &block)
          end

          # For easy configuration inspection,
          # print the original configuration setting.
          def to_s
            @header_tags.join(",").to_s
          end

          private

          # Returns the tag name and value pairs of the headers present in
          # +headers+.
          #
          # @param span_tags_by_header [Hash{String => String}] the span tag name
          #   of each configured header
          # @param headers [#[]] the case insensitive headers
          # @yield [header_name, header_value] returns the tag value of a
          #   present header
          # @return [Array<Array(String, String), Array(String, Array<String>)>]
          def collect_tags(span_tags_by_header, headers)
            span_tags_by_header.map do |header_name, span_tag|
              # Case-insensitive search
              header_value = headers[header_name]
              next unless header_value

              [span_tag, block_given? ? yield(header_name, header_value) : header_value] #: [String, header_value]
            end.compact
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require "json"
require "opentelemetry/exporter/otlp_logs"
require_relative "../sdk"

module Datadog
  module OpenTelemetry
    module SDK
      class LogsExporter < ::OpenTelemetry::Exporter::OTLP::Logs::LogsExporter
        METRIC_EXPORT_ATTEMPTS = "otel.logs_export_attempts"
        METRIC_EXPORT_SUCCESSES = "otel.logs_export_successes"
        METRIC_EXPORT_FAILURES = "otel.logs_export_failures"
        METRIC_LOG_RECORDS = "otel.log_records"

        # A third-party bridge, such as the SemanticLogger OpenTelemetry appender, can copy the fields
        # added by Datadog log injection into OTLP attributes. Only values that repeat the record's own
        # trace context or the configured env, service and version are dropped; anything else is
        # application data and is kept.
        INJECTED_TAGS_ATTRIBUTE = "dd"
        INJECTED_TRACE_ID_ATTRIBUTE = "dd.trace_id"
        INJECTED_SPAN_ID_ATTRIBUTE = "dd.span_id"
        INJECTED_SETTINGS_ATTRIBUTES = {"dd.env" => :env, "dd.service" => :service, "dd.version" => :version}.freeze
        INJECTED_TAG_KEYS = %w[env service version trace_id span_id].freeze

        def export(log_records, timeout: nil)
          SDK.telemetry_inc(METRIC_EXPORT_ATTEMPTS, 1)
          SDK.telemetry_inc(METRIC_LOG_RECORDS, log_records.size)
          log_records = strip_injected_correlation(log_records)
          result = super
          metric_name = (result == 0) ? METRIC_EXPORT_SUCCESSES : METRIC_EXPORT_FAILURES
          SDK.telemetry_inc(metric_name, 1)
          result
        rescue => e
          Datadog.logger.warn("Failed to export OpenTelemetry Logs: #{e.class}: #{e.message}")
          SDK.telemetry_inc(METRIC_EXPORT_FAILURES, 1)
          raise
        end

        private

        def strip_injected_correlation(log_records)
          return log_records unless Datadog.configuration.tracing.log_injection

          log_records.map do |log_record|
            attributes = log_record.attributes
            next log_record if attributes.nil? || attributes.empty?

            duplicates = duplicate_correlation_keys(log_record, attributes)
            next log_record if duplicates.empty?

            stripped = log_record.dup
            stripped.attributes = attributes.reject { |key, _| duplicates.include?(key) }
            stripped
          end
        end

        def duplicate_correlation_keys(log_record, attributes)
          settings = Datadog.configuration
          keys = INJECTED_SETTINGS_ATTRIBUTES.select do |key, setting|
            attributes.key?(key) && attributes[key] == settings.public_send(setting).to_s
          end.keys

          # Without trace context on the record, the injected IDs are its only link to the trace.
          context = record_trace_context(log_record)
          return keys if context.nil?

          span_id, trace_ids = context
          if attributes[INJECTED_SPAN_ID_ATTRIBUTE] == span_id && trace_ids.include?(attributes[INJECTED_TRACE_ID_ATTRIBUTE].to_s)
            keys << INJECTED_SPAN_ID_ATTRIBUTE << INJECTED_TRACE_ID_ATTRIBUTE
          end
          keys << INJECTED_TAGS_ATTRIBUTE if injected_tags?(attributes[INJECTED_TAGS_ATTRIBUTE], span_id, trace_ids)
          keys
        end

        # Returns the record's span ID and the forms Datadog log injection writes its trace ID in
        # (low 64 bits in decimal, or all 128 bits in hex), or nil when the record has no trace context.
        def record_trace_context(log_record)
          span_id = log_record.span_id
          trace_id = log_record.trace_id
          return if span_id.nil? || span_id.bytesize != 8 || trace_id.nil? || trace_id.bytesize != 16

          span = span_id.unpack1("Q>").to_i
          return if span.zero?

          high = trace_id.byteslice(0, 8).to_s.unpack1("Q>").to_i
          low = trace_id.byteslice(8, 8).to_s.unpack1("Q>").to_i
          [span.to_s, [low.to_s, Kernel.format("%032x", (high << 64) | low)]]
        end

        # SemanticLogger serializes the injected `dd` named tag as a JSON object. Only an object made of
        # the injected keys, for this record's span and trace and the configured settings, is a duplicate.
        def injected_tags?(value, span_id, trace_ids)
          return false unless value.is_a?(String)

          tags = JSON.parse(value)
          return false unless tags.is_a?(Hash) && (tags.keys - INJECTED_TAG_KEYS).empty?

          return false unless tags["span_id"].to_s == span_id && trace_ids.include?(tags["trace_id"].to_s)

          settings = Datadog.configuration
          INJECTED_SETTINGS_ATTRIBUTES.each_value.all? do |setting|
            key = setting.to_s
            !tags.key?(key) || tags[key].to_s == settings.public_send(setting).to_s
          end
        rescue JSON::ParserError
          false
        end
      end
    end
  end
end

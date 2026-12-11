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
          span_id = record_span_id(log_record)
          return keys if span_id.nil?

          if attributes[INJECTED_SPAN_ID_ATTRIBUTE] == span_id
            keys << INJECTED_SPAN_ID_ATTRIBUTE
            keys << INJECTED_TRACE_ID_ATTRIBUTE if attributes.key?(INJECTED_TRACE_ID_ATTRIBUTE)
          end
          keys << INJECTED_TAGS_ATTRIBUTE if injected_tags?(attributes[INJECTED_TAGS_ATTRIBUTE], span_id)
          keys
        end

        def record_span_id(log_record)
          span_id = log_record.span_id
          return if span_id.nil? || span_id.bytesize != 8

          id = span_id.unpack1("Q>").to_i
          id.to_s unless id.zero?
        end

        # SemanticLogger serializes the injected `dd` named tag as a JSON object.
        def injected_tags?(value, span_id)
          return false unless value.is_a?(String)

          tags = JSON.parse(value)
          tags.is_a?(Hash) && tags["span_id"].to_s == span_id
        rescue JSON::ParserError
          false
        end
      end
    end
  end
end

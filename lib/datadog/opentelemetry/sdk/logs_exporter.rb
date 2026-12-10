# frozen_string_literal: true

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

        # Trace correlation fields added by Datadog log injection. A third-party bridge, such as the
        # SemanticLogger OpenTelemetry appender, can copy them into OTLP attributes, where they repeat
        # the record's own trace context.
        INJECTED_CORRELATION_ATTRIBUTES = %w[dd dd.trace_id dd.span_id dd.env dd.service dd.version].freeze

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
          log_records.map do |log_record|
            attributes = log_record.attributes
            next log_record if attributes.nil?
            next log_record unless attributes.any? { |key, _| INJECTED_CORRELATION_ATTRIBUTES.include?(key) }

            stripped = log_record.dup
            stripped.attributes = attributes.reject { |key, _| INJECTED_CORRELATION_ATTRIBUTES.include?(key) }
            stripped
          end
        end
      end
    end
  end
end

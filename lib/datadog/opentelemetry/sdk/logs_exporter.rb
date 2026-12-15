# frozen_string_literal: true

require "json"
require "opentelemetry/exporter/otlp_logs"
require_relative "../sdk"
require_relative "../../tracing/correlation"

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
            # Before opentelemetry-logs-sdk 0.7, the exporter reports `total_recorded_attributes` minus the
            # attributes it sends as dropped by the SDK limits; keep removed duplicates out of that count.
            if stripped.respond_to?(:total_recorded_attributes=)
              stripped.total_recorded_attributes = log_record.total_recorded_attributes.to_i - duplicates.size
            end
            stripped
          end
        end

        def duplicate_correlation_keys(log_record, attributes)
          settings = Datadog.configuration
          keys = INJECTED_SETTINGS_ATTRIBUTES.select do |key, setting|
            attributes[key] == settings.public_send(setting).to_s
          end.keys

          # Without trace context on the record, the injected IDs are its only link to the trace.
          context = record_trace_context(log_record)
          return keys if context.nil?

          span_id, trace_id = context
          if attributes[INJECTED_SPAN_ID_ATTRIBUTE] == span_id && attributes[INJECTED_TRACE_ID_ATTRIBUTE].to_s == trace_id
            keys << INJECTED_SPAN_ID_ATTRIBUTE << INJECTED_TRACE_ID_ATTRIBUTE
          end
          keys << INJECTED_TAGS_ATTRIBUTE if injected_tags?(attributes[INJECTED_TAGS_ATTRIBUTE], span_id, trace_id)
          keys
        end

        # Returns the record's span ID and its trace ID formatted the way Datadog log injection writes
        # `dd.trace_id`, or nil when the record has no trace context.
        def record_trace_context(log_record)
          span_id = log_record.span_id
          trace_id = log_record.trace_id
          return if span_id.nil? || span_id.bytesize != 8 || trace_id.nil? || trace_id.bytesize != 16

          span = span_id.unpack1("H*").to_s.to_i(16)
          return if span.zero?

          [span.to_s, Tracing::Correlation.format_trace_id(trace_id.unpack1("H*").to_s.to_i(16)).to_s]
        end

        # SemanticLogger serializes the injected `dd` named tag as a JSON object. Only an object made of
        # the injected keys, for this record's span and trace and the configured settings, is a duplicate.
        def injected_tags?(value, span_id, trace_id)
          return false unless value.is_a?(String)

          tags = JSON.parse(value)
          return false unless tags.is_a?(Hash) && (tags.keys - INJECTED_TAG_KEYS).empty?

          return false unless tags["span_id"].to_s == span_id && tags["trace_id"].to_s == trace_id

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

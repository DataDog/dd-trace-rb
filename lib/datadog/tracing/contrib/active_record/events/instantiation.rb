# frozen_string_literal: true

require_relative "../../../metadata/ext"
require_relative "../../analytics"
require_relative "../ext"
require_relative "../event"
require_relative "../../../../core/telemetry/logger"

module Datadog
  module Tracing
    module Contrib
      module ActiveRecord
        module Events
          # Defines instrumentation for instantiation.active_record event
          module Instantiation
            include ActiveRecord::Event

            EVENT_NAME = "instantiation.active_record"

            def self.supported?
              Gem.loaded_specs["activerecord"] \
                && Gem.loaded_specs["activerecord"].version >= Gem::Version.new("4.2")
            end

            def self.event_name
              self::EVENT_NAME
            end

            def self.span_name
              Ext::SPAN_INSTANTIATION
            end

            # Returns whether instantiation is traced. The event carries no connection,
            # so the default configuration decides.
            def self.trace?(_event, _payload)
              Datadog.configuration.tracing.integration_enabled?(:active_record, :default)
            end

            def self.on_start(span, event, _id, payload)
              span.resource = payload.fetch(:class_name)
              span.type = Ext::SPAN_TYPE_INSTANTIATION
              span.set_tag(Tracing::Metadata::Ext::TAG_COMPONENT, Ext::TAG_COMPONENT)
              span.set_tag(Tracing::Metadata::Ext::TAG_OPERATION, Ext::TAG_OPERATION_INSTANTIATION)

              # Set analytics sample rate
              if Contrib::Analytics.enabled?(configuration[:analytics_enabled])
                Contrib::Analytics.set_sample_rate(span, configuration[:analytics_sample_rate])
              end

              # Measure service stats
              Contrib::Analytics.set_measured(span)

              span.set_tag(Ext::TAG_INSTANTIATION_CLASS_NAME, payload.fetch(:class_name))
              span.set_tag(Ext::TAG_INSTANTIATION_RECORD_COUNT, payload.fetch(:record_count))
            rescue => e
              Datadog.logger.error("#{e.class}: #{e.message}")
              Datadog::Core::Telemetry::Logger.report(e)
            end
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require_relative "../../metadata/ext"
require_relative "ext"

module Datadog
  module Tracing
    module Contrib
      module StoreModel
        # Traces JSON decoding, encoding, and dirty checking of StoreModel attribute types.
        module Instrumentation
          SPAN_NAMES = [
            Ext::SPAN_CAST,
            Ext::SPAN_CHANGED_IN_PLACE,
            Ext::SPAN_DESERIALIZE,
            Ext::SPAN_SERIALIZE,
          ].freeze

          # Casting an already-built model or a Hash is cheap; only String casts decode JSON.
          def cast_value(value)
            return super unless value.is_a?(String)

            Instrumentation.trace(self, Ext::SPAN_CAST, Ext::TAG_OPERATION_CAST, value) { super }
          end

          def deserialize(value)
            return super if value.nil?

            Instrumentation.trace(self, Ext::SPAN_DESERIALIZE, Ext::TAG_OPERATION_DESERIALIZE, value) { super }
          end

          def serialize(value)
            return super if value.nil?

            Instrumentation.trace(self, Ext::SPAN_SERIALIZE, Ext::TAG_OPERATION_SERIALIZE, nil) do |span|
              result = super
              span.set_metric(Ext::TAG_PAYLOAD_SIZE, result.bytesize) if span && result.is_a?(String)
              result
            end
          end

          def changed_in_place?(raw_old_value, new_value)
            return super if raw_old_value.nil?

            Instrumentation.trace(
              self,
              Ext::SPAN_CHANGED_IN_PLACE,
              Ext::TAG_OPERATION_CHANGED_IN_PLACE,
              raw_old_value,
            ) { super }
          end

          # Store model types call each other recursively (nested models, polymorphic and
          # collection types delegate to element types), so only the outermost call is traced.
          # Calls outside of an active trace are not traced, to avoid orphan single-span traces.
          def self.trace(type, span_name, operation, payload)
            active_span = Tracing.active_span
            return yield(nil) if active_span.nil? || SPAN_NAMES.include?(active_span.name)
            return yield(nil) unless Datadog.configuration.tracing[:store_model][:enabled]

            Tracing.trace(span_name) do |span|
              model_class_name = type.instance_variable_get(:@model_klass)&.name
              span.resource = model_class_name if model_class_name
              span.set_tag(Tracing::Metadata::Ext::TAG_COMPONENT, Ext::TAG_COMPONENT)
              span.set_tag(Tracing::Metadata::Ext::TAG_OPERATION, operation)
              span.set_tag(Ext::TAG_TYPE, type.type.to_s)
              span.set_metric(Ext::TAG_PAYLOAD_SIZE, payload.bytesize) if payload.is_a?(String)

              yield(span)
            end
          end
        end
      end
    end
  end
end

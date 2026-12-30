# frozen_string_literal: true

require_relative "../../metadata/ext"
require_relative "ext"

module Datadog
  module Tracing
    module Contrib
      module StoreModel
        # Traces JSON decoding, encoding, and dirty checking of StoreModel attribute types.
        module Instrumentation
          # StoreModel cast error messages embed the inspected stored value.
          ON_ERROR = ->(span, error) do
            span.status = Tracing::Metadata::Ext::Errors::STATUS
            span.set_tag(Tracing::Metadata::Ext::Errors::TAG_TYPE, error.class.to_s)
          end

          SPAN_NAMES = [
            Ext::SPAN_CAST,
            Ext::SPAN_CHANGED_IN_PLACE,
            Ext::SPAN_DESERIALIZE,
            Ext::SPAN_SERIALIZE,
          ].freeze

          COLLECTION_ARRAY_TYPES = [:array, :polymorphic_array].freeze
          COLLECTION_HASH_TYPES = [:hash, :polymorphic_hash].freeze

          # Casting an already-built model is cheap; only JSON strings, including the elements
          # of an already-parsed collection, need decoding.
          def cast_value(value)
            return super unless Instrumentation.decodes_json?(type, value)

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

          def self.decodes_json?(type, value)
            case value
            when String
              true
            when Array
              COLLECTION_ARRAY_TYPES.include?(type) && value.any?(String)
            when ::Hash
              COLLECTION_HASH_TYPES.include?(type) && value.each_value.any?(String)
            else
              false
            end
          end

          # Store model types call each other recursively (nested models, polymorphic and
          # collection types delegate to element types), so only the outermost call is traced.
          # Calls are traced only in a trace that has an upstream parent or a started local span,
          # to avoid orphan single-span traces.
          def self.trace(type, span_name, operation, payload)
            active_trace = Tracing.active_trace
            return yield(nil) if active_trace.nil?
            return yield(nil) unless active_trace.started? || active_trace.parent_span_id

            active_span = active_trace.active_span
            return yield(nil) if active_span && SPAN_NAMES.include?(active_span.name)
            return yield(nil) unless Datadog.configuration.tracing[:store_model][:enabled]

            Tracing.trace(span_name, on_error: ON_ERROR) do |span|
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

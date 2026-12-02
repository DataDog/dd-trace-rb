# frozen_string_literal: true

module Datadog
  module Tracing
    module Contrib
      module StoreModel
        # StoreModel integration constants
        # @public_api Changing resource names, tag names, or environment variables creates breaking changes.
        module Ext
          ENV_ENABLED = "DD_TRACE_STORE_MODEL_ENABLED"
          SPAN_CAST = "store_model.cast"
          SPAN_CHANGED_IN_PLACE = "store_model.changed_in_place"
          SPAN_DESERIALIZE = "store_model.deserialize"
          SPAN_SERIALIZE = "store_model.serialize"
          TAG_COMPONENT = "store_model"
          TAG_OPERATION_CAST = "cast"
          TAG_OPERATION_CHANGED_IN_PLACE = "changed_in_place"
          TAG_OPERATION_DESERIALIZE = "deserialize"
          TAG_OPERATION_SERIALIZE = "serialize"
          TAG_PAYLOAD_SIZE = "store_model.payload_size"
          TAG_TYPE = "store_model.type"
        end
      end
    end
  end
end

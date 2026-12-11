# frozen_string_literal: true

require_relative "../patcher"
require_relative "instrumentation"

module Datadog
  module Tracing
    module Contrib
      module StoreModel
        # Patcher enables patching of 'store_model' module.
        module Patcher
          include Contrib::Patcher

          # `Hash` and `HashPolymorphic` were added in store_model 4.0.
          TYPE_CLASS_NAMES = %i[One OnePolymorphic Many ManyPolymorphic Hash HashPolymorphic].freeze

          def self.target_version
            Integration.version
          end

          def self.patch
            TYPE_CLASS_NAMES.each do |name|
              next unless ::StoreModel::Types.const_defined?(name, false)

              ::StoreModel::Types.const_get(name, false).prepend(Instrumentation)
            end
          end
        end
      end
    end
  end
end

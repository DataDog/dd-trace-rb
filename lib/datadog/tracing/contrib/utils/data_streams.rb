# frozen_string_literal: true

require_relative "../../../data_streams/processor"

module Datadog
  module Tracing
    module Contrib
      module Utils
        # Data Streams Monitoring helpers shared by messaging integrations.
        module DataStreams
          # Runs the block, then restores the pathway tag of the active span
          # when the span's name is in `span_names`. Integrations without a
          # produce span pass the names of their message processing spans: a
          # consumer produces inside such a span, whose tag links it to the
          # consume checkpoint and which the produce checkpoint would
          # overwrite. Other spans keep the tag of their latest checkpoint.
          def self.preserving_span_pathway_tag(span_names)
            span = Datadog::Tracing.active_span
            return yield unless span && span_names.include?(span.name)

            pathway_tag = span.get_tag(Datadog::DataStreams::Processor::PATHWAY_HASH_TAG)
            begin
              yield
            ensure
              span.set_tag(Datadog::DataStreams::Processor::PATHWAY_HASH_TAG, pathway_tag) if pathway_tag
            end
          end
        end
      end
    end
  end
end

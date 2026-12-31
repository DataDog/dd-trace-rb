# frozen_string_literal: true

require_relative "../../metadata/ext"
require_relative "../analytics"
require_relative "ext"
require_relative "../ext"
require_relative "../aws/rds_endpoint"
require_relative "../utils/database"
require_relative "../propagation/sql_comment"
require_relative "../propagation/sql_comment/mode"

module Datadog
  module Tracing
    module Contrib
      module Trilogy
        # Trilogy patch module
        module Instrumentation
          def self.included(base)
            base.prepend(InstanceMethods)
          end

          # Trilogy patch instance methods
          module InstanceMethods
            def query(sql)
              return super unless Tracing.enabled? || comment_propagation_enabled?

              service = Datadog.configuration_for(self, :service_name) || datadog_configuration[:service_name]
              on_error = Datadog.configuration_for(self, :on_error) || datadog_configuration[:on_error]

              Tracing.trace(Ext::SPAN_QUERY, service: service, on_error: on_error) do |span, trace_op|
                span.set_tag(Tracing::Metadata::Ext::TAG_SVC_SRC, Ext::TAG_COMPONENT)
                span.resource = sql
                span.type = Tracing::Metadata::Ext::SQL::TYPE

                if datadog_configuration[:peer_service]
                  span.set_tag(
                    Tracing::Metadata::Ext::TAG_PEER_SERVICE,
                    datadog_configuration[:peer_service],
                  )
                end

                span.set_tag(Contrib::Ext::DB::TAG_SYSTEM, Ext::TAG_SYSTEM)
                span.set_tag(Tracing::Metadata::Ext::TAG_KIND, Tracing::Metadata::Ext::SpanKind::TAG_CLIENT)

                span.set_tag(Tracing::Metadata::Ext::TAG_COMPONENT, Ext::TAG_COMPONENT)
                span.set_tag(Tracing::Metadata::Ext::TAG_OPERATION, Ext::TAG_OPERATION_QUERY)

                span.set_tag(Tracing::Metadata::Ext::TAG_PEER_HOSTNAME, connection_options[:host])

                # Set analytics sample rate
                Contrib::Analytics.set_sample_rate(span, analytics_sample_rate) if analytics_enabled?

                span.set_tag(Contrib::Ext::DB::TAG_INSTANCE, connection_options[:database])
                span.set_tag(Ext::TAG_DB_NAME, connection_options[:database])
                span.set_tag(Tracing::Metadata::Ext::NET::TAG_TARGET_HOST, connection_options[:host])
                span.set_tag(Tracing::Metadata::Ext::NET::TAG_TARGET_PORT, connection_options[:port])
                if Datadog.configuration.tracing.rds_tags_enabled
                  Contrib::Utils::Database.set_rds_endpoint_tags(span, Contrib::Aws::RDSEndpoint.parse(connection_options[:host]))
                end

                Contrib::SpanAttributeSchema.set_peer_service!(span, Ext::PEER_SERVICE_SOURCES)

                propagation_mode = Contrib::Propagation::SqlComment::Mode.new(
                  comment_propagation,
                  datadog_configuration[:append_comment],
                  datadog_configuration[:inject_sql_basehash],
                )

                Contrib::Propagation::SqlComment.annotate!(span, propagation_mode)
                sql = Contrib::Propagation::SqlComment.prepend_comment(
                  sql,
                  span,
                  trace_op,
                  propagation_mode,
                )

                super(sql)
              end
            end

            private

            def datadog_configuration
              Datadog.configuration.tracing[:trilogy]
            end

            def analytics_enabled?
              datadog_configuration[:analytics_enabled]
            end

            def analytics_sample_rate
              datadog_configuration[:analytics_sample_rate]
            end

            def comment_propagation
              datadog_configuration[:comment_propagation]
            end

            def comment_propagation_enabled?
              Contrib::Propagation::SqlComment::Mode.new(comment_propagation).enabled?
            end
          end
        end
      end
    end
  end
end

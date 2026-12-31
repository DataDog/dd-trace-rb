# frozen_string_literal: true

require_relative "base"
require_relative "../arn"
require_relative "../ext"

module Datadog
  module Tracing
    module Contrib
      module Aws
        module Service
          # DynamoDB tag handlers.
          class DynamoDB < Base
            SERVICE = "dynamodb"
            # Indexes, streams, backups, exports and imports nest under
            # `table/<name>/`, and none of them is the table itself.
            # @see https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazondynamodb.html
            TABLE_RESOURCE_FORMAT = %r{\Atable/(?<name>[^:/]+)\z}

            # The name tags and `peer.service` keep `table_name` as given, the same
            # as the other Datadog tracers. A table ARN also names the owning account.
            def add_tags(span, params)
              table_name = params[:table_name]
              span.set_tag(Aws::Ext::TAG_TABLE_NAME, table_name)
              return if table_name.nil? || table_name == ""

              span.set_tag(Aws::Ext::TAG_AWS_TABLE_NAME, table_name)

              arn = Aws::Arn.parse(table_name)
              return unless arn&.resource_name(SERVICE, TABLE_RESOURCE_FORMAT)

              span.set_tag(Aws::Ext::TAG_TABLE_ARN, table_name)
              span.set_tag(Aws::Ext::TAG_AWS_ACCOUNT, arn.account_id)
            end
          end
        end
      end
    end
  end
end

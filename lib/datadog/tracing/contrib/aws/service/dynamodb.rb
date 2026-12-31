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
            ENDPOINT_LABEL = /\A(?:dynamodb(?:-fips)?|ddb)\z/
            BARE_TABLE_NAME_FORMAT = /\A[a-zA-Z0-9_.-]{3,255}\z/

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

            # DynamoDB resolves a bare table name in the account of the requestor.
            # @see https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/rbac-cross-account-access.html
            def add_owner_tags(span, params, context)
              table_name = params[:table_name]
              return unless table_name.is_a?(String) && BARE_TABLE_NAME_FORMAT.match?(table_name)
              return unless input_member?(context, :table_name)

              account_id = valid_account_id(context.safely(:assumed_role_account_id))
              return unless account_id && aws_confirmed_response?(context, ENDPOINT_LABEL)

              span.set_tag(Aws::Ext::TAG_AWS_ACCOUNT, account_id)
            end
          end
        end
      end
    end
  end
end

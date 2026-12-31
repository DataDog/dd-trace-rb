# frozen_string_literal: true

require_relative "base"
require_relative "../ext"

module Datadog
  module Tracing
    module Contrib
      module Aws
        module Service
          # S3 tag handlers.
          class S3 < Base
            ENDPOINT_LABEL = /
              \As3(?:
                -fips|-accelerate|-external-1|-accesspoint(?:-fips)?|
                (?:-fips)?-[a-z]{2}(?:-[a-z]+)+-\d+
              )?\z
            /x
            # An Object Lambda Access Point alias goes to the regular S3
            # endpoint, and a Lambda function chooses the response status.
            # @see https://docs.aws.amazon.com/AmazonS3/latest/userguide/olap-use.html
            OBJECT_LAMBDA_ALIAS_SUFFIX = "--ol-s3"

            def add_tags(span, params)
              bucket_name = params[:bucket]
              span.set_tag(Aws::Ext::TAG_BUCKET_NAME, bucket_name)
            end

            # S3 rejects a request whose `expected_bucket_owner` does not match.
            # @see https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucket-owner-condition.html
            def add_owner_tags(span, params, context)
              account_id = valid_account_id(params[:expected_bucket_owner])
              return unless account_id && input_member?(context, :expected_bucket_owner)

              bucket = params[:bucket]
              return if bucket.is_a?(String) && bucket.end_with?(OBJECT_LAMBDA_ALIAS_SUFFIX)
              return unless aws_confirmed_response?(context, ENDPOINT_LABEL)

              span.set_tag(Aws::Ext::TAG_AWS_ACCOUNT, account_id)
            end
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require_relative "../ext"
require_relative "../configuration"
require_relative "../data_extractor"
require_relative "../authentication_key_extractor"
require_relative "../../../trace_keeper"

module Datadog
  module AppSec
    module Contrib
      module Devise
        module Patches
          # A patch for Devise::Authenticatable strategy with tracking functionality
          module SigninTrackingPatch
            def validate(resource, &block)
              result = super

              return result unless AppSec.enabled?
              return result if @_datadog_appsec_skip_track_login_event
              return result unless Configuration.auto_user_instrumentation_enabled?

              context = AppSec.active_context
              return result unless context

              if context.trace.nil? || context.span.nil?
                Datadog.logger.debug { "AppSec: unable to track signin events, due to missing trace or span" }
                return result
              end

              TraceKeeper.keep!(context.trace)

              if result
                record_successful_signin(context, resource)

                return result
              end

              record_failed_signin(context, resource)

              result
            end

            private

            def record_successful_signin(context, resource)
              extractor = DataExtractor.new(
                mode: Configuration.auto_user_instrumentation_mode,
                login_key: AuthenticationKeyExtractor.extract_login_key(mapping.to),
              )

              id = extractor.extract_id(resource)
              login = extractor.extract_login_from_params(authentication_hash) || extractor.extract_login(resource)

              if id
                context.span[Ext::TAG_USR_ID] ||= id
                context.span[Ext::TAG_DD_USR_ID] = id
              end

              context.span[Ext::TAG_LOGIN_SUCCESS_USR_LOGIN] ||= login
              context.span[Ext::TAG_LOGIN_SUCCESS_TRACK] = "true"
              context.span[Ext::TAG_DD_USR_LOGIN] = login
              context.span[Ext::TAG_DD_LOGIN_SUCCESS_MODE] = Configuration.auto_user_instrumentation_mode

              Instrumentation.gateway.push(
                "identity.login_success", {framework: "devise", user_id: id, user_login: login},
              )
            end

            def record_failed_signin(context, resource)
              extractor = DataExtractor.new(
                mode: Configuration.auto_user_instrumentation_mode,
                login_key: AuthenticationKeyExtractor.extract_login_key(mapping.to),
              )

              context.span[Ext::TAG_LOGIN_FAILURE_TRACK] = "true"
              context.span[Ext::TAG_DD_LOGIN_FAILURE_MODE] = Configuration.auto_user_instrumentation_mode

              if resource
                id = extractor.extract_id(resource)
                login = extractor.extract_login_from_params(authentication_hash) || extractor.extract_login(resource)

                if id
                  context.span[Ext::TAG_DD_USR_ID] = id
                  context.span[Ext::TAG_LOGIN_FAILURE_USR_ID] ||= id
                end

                context.span[Ext::TAG_DD_USR_LOGIN] = login
                context.span[Ext::TAG_LOGIN_FAILURE_USR_LOGIN] ||= login
                context.span[Ext::TAG_LOGIN_FAILURE_USR_EXISTS] ||= "true"
              else
                login = extractor.extract_login_from_params(authentication_hash)

                context.span[Ext::TAG_DD_USR_LOGIN] = login
                context.span[Ext::TAG_LOGIN_FAILURE_USR_LOGIN] ||= login
                context.span[Ext::TAG_LOGIN_FAILURE_USR_EXISTS] ||= "false"
              end

              Instrumentation.gateway.push(
                "identity.login_failure", {framework: "devise", user_id: id, user_login: login},
              )
            end
          end
        end
      end
    end
  end
end

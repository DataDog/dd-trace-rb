# frozen_string_literal: true

require_relative "../../event"
require_relative "../../security_event"
require_relative "../../instrumentation/gateway"

module Datadog
  module AppSec
    module Monitor
      module Gateway
        # Watcher for Apssec internal events
        module Watcher
          ARBITRARY_VALUE = "invalid"
          EVENT_LOGIN_SUCCESS = "users.login.success"
          EVENT_LOGIN_FAILURE = "users.login.failure"
          WATCHED_LOGIN_EVENTS = [EVENT_LOGIN_SUCCESS, EVENT_LOGIN_FAILURE].freeze

          IDENTITY_EVENTS = %w[
            identity.login_success
            identity.login_failure
            identity.signup
            identity.authenticated_request
            identity.sdk_set_user
          ].freeze

          BUSINESS_LOGIC_ADDRESSES = {
            "identity.login_success" => "server.business_logic.users.login.success",
            "identity.login_failure" => "server.business_logic.users.login.failure",
          }.freeze

          class << self
            def watch
              gateway = Instrumentation.gateway

              watch_user_id(gateway)
              watch_user_login(gateway)
              watch_identity_events(gateway)
              watch_custom_sdk_event(gateway)
            end

            def watch_custom_sdk_event(gateway = Instrumentation.gateway)
              gateway.watch("identity.custom_sdk_event") do |stack, event_name|
                context = AppSec.active_context
                context.state[:has_identity_event] = true if context

                stack.call(event_name)
              end
            end

            def watch_identity_events(gateway = Instrumentation.gateway)
              IDENTITY_EVENTS.each do |event_name|
                gateway.watch(event_name) do |stack, event|
                  context = AppSec.active_context
                  next stack.call(event) unless context

                  context.state[:has_identity_event] = true

                  evaluation_data = {}
                  evaluation_data["usr.id"] = event.user_id if event.user_id
                  evaluation_data["usr.login"] = event.user_login if event.user_login
                  evaluation_data["usr.session_id"] = event.session_id if event.session_id

                  address = BUSINESS_LOGIC_ADDRESSES[event_name]
                  evaluation_data[address] = ARBITRARY_VALUE if address

                  next stack.call(event) if evaluation_data.empty?

                  result = context.run_waf(evaluation_data, Datadog.configuration.appsec.waf_timeout)

                  if SecurityEvent.record?(result)
                    context.events.push(AppSec::SecurityEvent.new(result, trace: context.trace, span: context.span))
                  end

                  AppSec::Event.tag(context) if result.rule_triggered?
                  AppSec::ActionsHandler.handle(result.actions) if result.match?

                  stack.call(event)
                end
              end
            end

            def watch_user_id(gateway = Instrumentation.gateway)
              gateway.watch("identity.set_user") do |stack, user|
                context = AppSec.active_context
                next stack.call(user) unless context

                context.state[:has_identity_event] = true

                if user.id.nil? && user.login.nil? && user.session_id.nil?
                  Datadog.logger.debug { "AppSec: skipping WAF check because no user information was provided" }
                  next stack.call(user)
                end

                evaluation_data = {}
                evaluation_data["usr.id"] = user.id if user.id
                evaluation_data["usr.login"] = user.login if user.login
                evaluation_data["usr.session_id"] = user.session_id if user.session_id

                result = context.run_waf(evaluation_data, Datadog.configuration.appsec.waf_timeout)

                if SecurityEvent.record?(result)
                  context.events.push(AppSec::SecurityEvent.new(result, trace: context.trace, span: context.span))
                end

                AppSec::Event.tag(context) if result.rule_triggered?
                AppSec::ActionsHandler.handle(result.actions) if result.match?

                stack.call(user)
              end
            end

            def watch_user_login(gateway = Instrumentation.gateway)
              gateway.watch("appsec.events.user_lifecycle") do |stack, kind|
                context = AppSec.active_context
                next stack.call(kind) unless context

                context.state[:has_identity_event] = true

                next stack.call(kind) unless WATCHED_LOGIN_EVENTS.include?(kind)

                evaluation_data = {"server.business_logic.#{kind}" => ARBITRARY_VALUE}
                result = context.run_waf(evaluation_data, Datadog.configuration.appsec.waf_timeout)

                if SecurityEvent.record?(result)
                  context.events.push(AppSec::SecurityEvent.new(result, trace: context.trace, span: context.span))
                end

                AppSec::Event.tag(context) if result.rule_triggered?
                AppSec::ActionsHandler.handle(result.actions) if result.match?

                stack.call(kind)
              end
            end
          end
        end
      end
    end
  end
end

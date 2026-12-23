# frozen_string_literal: true

require_relative "../../event"
require_relative "../../security_event"
require_relative "../../instrumentation/gateway"
require_relative "../user_activity_monitor"

module Datadog
  module AppSec
    module Monitor
      module Gateway
        # Watcher for Apssec internal events
        module Watcher
          ARBITRARY_VALUE = "invalid"

          IDENTITY_EVENTS = %w[
            identity.login_success
            identity.login_failure
            identity.signup
            identity.authenticated_request
          ].freeze

          BUSINESS_LOGIC_ADDRESSES = {
            "identity.login_success" => "server.business_logic.users.login.success",
            "identity.login_failure" => "server.business_logic.users.login.failure",
            "identity.signup" => "server.business_logic.users.signup",
          }.freeze

          class << self
            def watch
              gateway = Instrumentation.gateway

              watch_user_activity_events(gateway)
              watch_identity_events(gateway)
              watch_sdk_custom_event(gateway)
            end

            def watch_user_activity_events(gateway = Instrumentation.gateway)
              gateway.watch("identity.login_success") do |stack, event|
                unless event[:framework] == "sdk"
                  UserActivityMonitor.report_telemetry_for_login_success(
                    framework: event[:framework], login: event[:user_login], id: event[:user_id],
                  )
                end

                stack.call(event)
              end

              gateway.watch("identity.login_failure") do |stack, event|
                unless event[:framework] == "sdk"
                  UserActivityMonitor.report_telemetry_for_login_failure(
                    framework: event[:framework], login: event[:user_login], id: event[:user_id],
                  )
                end

                stack.call(event)
              end

              gateway.watch("identity.signup") do |stack, event|
                unless event[:framework] == "sdk"
                  UserActivityMonitor.report_telemetry_for_signup(
                    framework: event[:framework], login: event[:user_login], id: event[:user_id],
                  )
                end

                stack.call(event)
              end
            end

            def watch_sdk_custom_event(gateway = Instrumentation.gateway)
              gateway.watch("identity.sdk_custom_event") do |stack, event_name|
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
                  # NOTE: The user was not authenticated, so we don't want to pass the ID to WAF
                  evaluation_data["usr.id"] = event[:user_id] if event[:user_id] && event_name != "identity.login_failure"
                  evaluation_data["usr.login"] = event[:user_login] if event[:user_login]
                  evaluation_data["usr.session_id"] = event[:session_id] if event[:session_id]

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
          end
        end
      end
    end
  end
end

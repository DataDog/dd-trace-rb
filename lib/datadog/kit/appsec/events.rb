# frozen_string_literal: true

require_relative "../identity"
require_relative "../../appsec/trace_keeper"

module Datadog
  module Kit
    module AppSec
      # Tracking events
      module Events
        LOGIN_SUCCESS_EVENT = "users.login.success"
        LOGIN_FAILURE_EVENT = "users.login.failure"
        SIGNUP_EVENT = "users.signup"
        USER_LOGIN_KEYS = ["usr.login", :"usr.login"].freeze
        IDENTITY_EVENT_MAPPING = {
          LOGIN_SUCCESS_EVENT => "identity.login_success",
          LOGIN_FAILURE_EVENT => "identity.login_failure",
          SIGNUP_EVENT => "identity.signup",
        }.freeze

        class << self
          # Attach login success event information to the trace
          #
          # This method is experimental and may change in the future.
          #
          # @param trace [TraceOperation] Trace to attach data to. Defaults to
          #   active trace.
          # @param span [SpanOperation] Span to attach data to. Defaults to
          #   active span on trace. Note that this should be a service entry span.
          #   When AppSec is enabled, the expected span and trace are automatically
          #   used as defaults.
          # @param user [Hash<Symbol, String>] User information to pass to
          #   Datadog::Kit::Identity.set_user. Must contain at least :id as key.
          # @param others [Hash<String || Symbol, String>] Additional free-form
          #   event information to attach to the trace.
          def track_login_success(trace = nil, span = nil, user:, **others)
            set_trace_and_span_context("track_login_success", trace, span) do |active_trace, active_span|
              user_options = user.dup
              user_id = user_options.delete(:id)
              user_login = user_options[:login] || others[:"usr.login"] || others["usr.login"] || user_id

              raise ArgumentError, "missing required key: :user => { :id }" if user_id.nil?

              others = others.reject { |key, _| USER_LOGIN_KEYS.include?(key) }
              others[:"usr.login"] = user_login

              active_span.set_tag("appsec.events.#{LOGIN_SUCCESS_EVENT}.track", "true")
              active_span.set_tag("_dd.appsec.events.#{LOGIN_SUCCESS_EVENT}.sdk", "true")

              others.each do |key, value|
                raise ArgumentError, "key cannot be :track" if key.to_sym == :track

                active_span.set_tag("appsec.events.#{LOGIN_SUCCESS_EVENT}.#{key}", value) unless value.nil?
              end

              ::Datadog::AppSec::TraceKeeper.keep!(active_trace)

              user_attributes = {id: user_id, **user_options, login: user_login}
              Kit::Identity.validate_user_attributes(user_attributes)

              user_attributes.each { |key, value| active_span.set_tag("usr.#{key}", value) unless value.nil? }
              active_span.set_tag("_dd.appsec.user.collection_mode", "sdk") if ::Datadog::AppSec.active_context

              ::Datadog::AppSec::Instrumentation.gateway.push(
                "identity.login_success",
                {framework: "sdk", user_id: user_id, user_login: user_login, session_id: user_options[:session_id]},
              )
            end
          end

          # Attach login failure event information to the trace
          #
          # This method is experimental and may change in the future.
          #
          # @param trace [TraceOperation] Trace to attach data to. Defaults to
          #   active trace.
          # @param span [SpanOperation] Span to attach data to. Defaults to
          #   active span on trace. Note that this should be a service entry span.
          #   When AppSec is enabled, the expected span and trace are automatically
          #   used as defaults.
          # @param user_id [String] User id that attempted login
          # @param user_exists [bool] Whether the user id that did a login attempt exists.
          # @param others [Hash<String || Symbol, String>] Additional free-form
          #   event information to attach to the trace.
          def track_login_failure(trace = nil, span = nil, user_exists:, user_id: nil, **others)
            set_trace_and_span_context("track_login_failure", trace, span) do |active_trace, active_span|
              others[:"usr.login"] = user_id if user_id && !others.key?(:"usr.login") && !others.key?("usr.login")

              active_span.set_tag("appsec.events.#{LOGIN_FAILURE_EVENT}.track", "true")
              active_span.set_tag("_dd.appsec.events.#{LOGIN_FAILURE_EVENT}.sdk", "true")

              user_login = nil
              others.each do |key, value|
                raise ArgumentError, "key cannot be :track" if key.to_sym == :track

                user_login = value if USER_LOGIN_KEYS.include?(key) && !value.nil?
                active_span.set_tag("appsec.events.#{LOGIN_FAILURE_EVENT}.#{key}", value) unless value.nil?
              end

              ::Datadog::AppSec::TraceKeeper.keep!(active_trace)

              active_span.set_tag("appsec.events.users.login.failure.usr.id", user_id) if user_id
              active_span.set_tag("appsec.events.users.login.failure.usr.exists", user_exists)

              ::Datadog::AppSec::Instrumentation.gateway.push(
                "identity.login_failure", {framework: "sdk", user_login: user_login},
              )
            end
          end

          # Attach signup event information to the trace
          #
          # This method is experimental and may change in the future.
          #
          # @param trace [TraceOperation] Trace to attach data to. Defaults to
          #   active trace.
          # @param span [SpanOperation] Span to attach data to. Defaults to
          #   active span on trace. Note that this should be a service entry span.
          #   When AppSec is enabled, the expected span and trace are automatically
          #   used as defaults.
          # @param user [Hash<Symbol, String>] User information to pass to
          #   Datadog::Kit::Identity.set_user. Must contain at least :id as key.
          # @param others [Hash<String || Symbol, String>] Additional free-form
          #   event information to attach to the trace.
          def track_signup(trace = nil, span = nil, user:, **others)
            set_trace_and_span_context("track_signup", trace, span) do |active_trace, active_span|
              user_options = user.dup
              user_id = user_options.delete(:id)
              user_login = user_options[:login] || others[:"usr.login"] || others["usr.login"] || user_id

              raise ArgumentError, "missing required key: :user => { :id }" if user_id.nil?

              others = others.reject { |key, _| USER_LOGIN_KEYS.include?(key) }
              others[:"usr.login"] = user_login

              active_span.set_tag("appsec.events.#{SIGNUP_EVENT}.track", "true")
              active_span.set_tag("_dd.appsec.events.#{SIGNUP_EVENT}.sdk", "true")

              others.each do |key, value|
                raise ArgumentError, "key cannot be :track" if key.to_sym == :track

                active_span.set_tag("appsec.events.#{SIGNUP_EVENT}.#{key}", value) unless value.nil?
              end

              ::Datadog::AppSec::TraceKeeper.keep!(active_trace)

              user_attributes = {id: user_id, **user_options, login: user_login}
              Kit::Identity.validate_user_attributes(user_attributes)

              user_attributes.each { |key, value| active_span.set_tag("usr.#{key}", value) unless value.nil? }
              active_span.set_tag("_dd.appsec.user.collection_mode", "sdk") if ::Datadog::AppSec.active_context

              ::Datadog::AppSec::Instrumentation.gateway.push(
                "identity.signup",
                {framework: "sdk", user_id: user_id, user_login: user_login, session_id: user_options[:session_id]},
              )
            end
          end

          # Attach custom event information to the trace
          #
          # This method is experimental and may change in the future.
          #
          # @param event [String] Mandatory. Event code.
          # @param trace [TraceOperation] Trace to attach data to. Defaults to
          #   active trace.
          # @param span [SpanOperation] Span to attach data to. Defaults to
          #   active span on trace. Note that this should be a service entry span.
          #   When AppSec is enabled, the expected span and trace are automatically
          #   used as defaults.
          # @param others [Hash<Symbol, String>] Additional free-form
          #   event information to attach to the trace. Key must not
          #   be :track.
          def track(event, trace = nil, span = nil, **others)
            if trace && span
              check_trace_span_integrity(trace, span)

              span.set_tag("appsec.events.#{event}.track", "true")
              span.set_tag("_dd.appsec.events.#{event}.sdk", "true")

              others.each do |k, v|
                raise ArgumentError, "key cannot be :track" if k.to_sym == :track

                span.set_tag("appsec.events.#{event}.#{k}", v) unless v.nil?
              end

              ::Datadog::AppSec::TraceKeeper.keep!(trace)
            else
              set_trace_and_span_context("track", trace, span) do |active_trace, active_span|
                active_span.set_tag("appsec.events.#{event}.track", "true")
                active_span.set_tag("_dd.appsec.events.#{event}.sdk", "true")

                others.each do |k, v|
                  raise ArgumentError, "key cannot be :track" if k.to_sym == :track

                  active_span.set_tag("appsec.events.#{event}.#{k}", v) unless v.nil?
                end

                ::Datadog::AppSec::TraceKeeper.keep!(active_trace)
              end
            end

            if (identity_event = IDENTITY_EVENT_MAPPING[event])
              ::Datadog::AppSec::Instrumentation.gateway.push(identity_event, {framework: "sdk"})
            else
              ::Datadog::AppSec::Instrumentation.gateway.push("identity.sdk_custom_event", event)
            end
          end

          private

          def set_trace_and_span_context(method, trace = nil, span = nil)
            if (appsec_context = Datadog::AppSec.active_context)
              trace = appsec_context.trace
              span = appsec_context.span
            end

            trace ||= Datadog::Tracing.active_trace
            span ||= trace&.active_span || Datadog::Tracing.active_span

            unless trace && span
              Datadog.logger.debug(
                "Tracing not enabled. Method ##{method} is a no-op. Please enable tracing if you want ##{method}" \
                " to track this events",
              )
              return
            end

            check_trace_span_integrity(trace, span)

            yield(trace, span)
          end

          def check_trace_span_integrity(trace, span)
            raise ArgumentError, "span #{span.id} does not belong to trace #{trace.id}" if trace.id != span.trace_id
          end
        end
      end
    end
  end
end

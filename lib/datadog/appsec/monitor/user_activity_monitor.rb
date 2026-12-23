# frozen_string_literal: true

require_relative "../ext"

module Datadog
  module AppSec
    module Monitor
      # Reports telemetry about user activity events from automated instrumentation
      module UserActivityMonitor
        class << self
          def report_telemetry_for_login_success(framework:, login:, id:)
            return if login

            tags = {framework: framework, event_type: "login_success"}

            AppSec.telemetry.inc(Ext::TELEMETRY_METRICS_NAMESPACE, "instrum.user_auth.missing_user_login", 1, tags: tags)
            AppSec.telemetry.inc(Ext::TELEMETRY_METRICS_NAMESPACE, "instrum.user_auth.missing_user_id", 1, tags: tags) unless id
          end

          def report_telemetry_for_login_failure(framework:, login:, id:)
            return if login

            tags = {framework: framework, event_type: "login_failure"}

            AppSec.telemetry.inc(Ext::TELEMETRY_METRICS_NAMESPACE, "instrum.user_auth.missing_user_login", 1, tags: tags)
            AppSec.telemetry.inc(Ext::TELEMETRY_METRICS_NAMESPACE, "instrum.user_auth.missing_user_id", 1, tags: tags) unless id
          end

          def report_telemetry_for_signup(framework:, login:, id:)
            return if login

            tags = {framework: framework, event_type: "signup"}

            AppSec.telemetry.inc(Ext::TELEMETRY_METRICS_NAMESPACE, "instrum.user_auth.missing_user_login", 1, tags: tags)
            AppSec.telemetry.inc(Ext::TELEMETRY_METRICS_NAMESPACE, "instrum.user_auth.missing_user_id", 1, tags: tags) unless id
          end
        end
      end
    end
  end
end

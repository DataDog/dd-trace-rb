# frozen_string_literal: true

require "datadog/appsec/spec_helper"
require "datadog/appsec/monitor/gateway/watcher"

RSpec.describe Datadog::AppSec::Monitor::Gateway::Watcher do
  let(:gateway) { Datadog::AppSec::Instrumentation::Gateway.new }

  let(:context) do
    instance_double(
      Datadog::AppSec::Context,
      run_waf: waf_result,
      events: [],
      state: {},
      trace: instance_double(Datadog::Tracing::TraceOperation),
      span: instance_double(Datadog::Tracing::SpanOperation),
    )
  end

  let(:waf_result) do
    instance_double(
      Datadog::AppSec::SecurityEngine::Result::Ok,
      match?: false,
      rule_triggered?: false,
      keep?: false,
      attributes: [],
      actions: {},
    )
  end

  before do
    allow(Datadog::AppSec).to receive(:active_context).and_return(context)
  end

  describe ".watch_identity_events" do
    before { described_class.watch_identity_events(gateway) }

    it "evaluates user data and the business logic address in a single WAF call on login success" do
      event = Datadog::AppSec::Instrumentation::Gateway::IdentityEvent.new(
        framework: "devise", user_id: "42", user_login: "alice",
      )
      gateway.push("identity.login_success", event)

      expect(context).to have_received(:run_waf).once.with(
        {
          "usr.id" => "42",
          "usr.login" => "alice",
          "server.business_logic.users.login.success" => "invalid",
        },
        anything,
      )
    end

    it "evaluates the business logic address alone on login failure without user data" do
      event = Datadog::AppSec::Instrumentation::Gateway::IdentityEvent.new(framework: "devise")
      gateway.push("identity.login_failure", event)

      expect(context).to have_received(:run_waf).once.with(
        {"server.business_logic.users.login.failure" => "invalid"}, anything,
      )
    end

    it "evaluates only user data on signup" do
      event = Datadog::AppSec::Instrumentation::Gateway::IdentityEvent.new(
        framework: "devise", user_id: "42", user_login: "alice",
      )
      gateway.push("identity.signup", event)

      expect(context).to have_received(:run_waf).once.with({"usr.id" => "42", "usr.login" => "alice"}, anything)
    end

    it "evaluates only user data on authenticated request" do
      event = Datadog::AppSec::Instrumentation::Gateway::IdentityEvent.new(
        framework: "devise", user_id: "42", session_id: "abc",
      )
      gateway.push("identity.authenticated_request", event)

      expect(context).to have_received(:run_waf).once.with({"usr.id" => "42", "usr.session_id" => "abc"}, anything)
    end

    it "does not run WAF on authenticated request without user data" do
      event = Datadog::AppSec::Instrumentation::Gateway::IdentityEvent.new(framework: "devise")
      gateway.push("identity.authenticated_request", event)

      expect(context).not_to have_received(:run_waf)
    end

    context "when WAF result matches" do
      let(:waf_result) do
        instance_double(
          Datadog::AppSec::SecurityEngine::Result::Match,
          match?: true,
          rule_triggered?: true,
          keep?: true,
          attributes: [],
          actions: {"block_request" => {"status_code" => "403"}},
        )
      end

      let(:security_event) { instance_double(Datadog::AppSec::SecurityEvent) }

      let(:event) do
        Datadog::AppSec::Instrumentation::Gateway::IdentityEvent.new(framework: "devise", user_id: "42")
      end

      before do
        allow(Datadog::AppSec::SecurityEvent).to receive(:new).and_return(security_event)
        allow(Datadog::AppSec::Event).to receive(:tag)
        allow(Datadog::AppSec::ActionsHandler).to receive(:handle)
      end

      it "records a security event" do
        gateway.push("identity.login_success", event)

        expect(Datadog::AppSec::SecurityEvent).to have_received(:new)
          .with(waf_result, trace: context.trace, span: context.span)
        expect(context.events).to eq([security_event])
      end

      it "tags the request" do
        gateway.push("identity.login_success", event)

        expect(Datadog::AppSec::Event).to have_received(:tag).with(context)
      end

      it "handles WAF actions" do
        gateway.push("identity.login_success", event)

        expect(Datadog::AppSec::ActionsHandler).to have_received(:handle)
          .with({"block_request" => {"status_code" => "403"}})
      end
    end

    context "when there is no active AppSec context" do
      before { allow(Datadog::AppSec).to receive(:active_context).and_return(nil) }

      it "does not run WAF" do
        event = Datadog::AppSec::Instrumentation::Gateway::IdentityEvent.new(framework: "devise", user_id: "42")
        gateway.push("identity.login_success", event)

        expect(context).not_to have_received(:run_waf)
      end
    end
  end
end

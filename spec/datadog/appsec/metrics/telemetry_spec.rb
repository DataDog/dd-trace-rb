# frozen_string_literal: true

require "datadog/appsec/spec_helper"

RSpec.describe Datadog::AppSec::Metrics::Telemetry do
  before do
    stub_const("Datadog::AppSec::Ext::TELEMETRY_METRICS_NAMESPACE", "specsec")
    stub_const("Datadog::AppSec::WAF::VERSION::BASE_STRING", "1.42.99")

    allow(Datadog::AppSec).to receive(:telemetry).and_return(telemetry)
    allow(Datadog::AppSec).to receive(:active_context).and_return(nil)
  end

  let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component) }

  describe ".report_rasp" do
    context "when result matches without blocking actions" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [{"rule" => {"id" => "test-rule"}}], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 0, duration_ext_ns: 0,
          input_truncated: false,
        )
      end

      it "reports rasp.rule.match with irrelevant block tag" do
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.eval", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.match", 1, tags: {rule_type: "my-type", waf_version: "1.42.99", block: "irrelevant"})

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when result matches with block_request action" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [], actions: {"block_request" => {}}, attributes: {}, keep: false, timeout: false,
          duration_ns: 0, duration_ext_ns: 0, input_truncated: false,
        )
      end

      it "reports rasp.rule.match with success block tag" do
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.eval", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.match", 1, tags: {rule_type: "my-type", waf_version: "1.42.99", block: "success"})

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when result matches with redirect_request action" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [], actions: {"redirect_request" => {}}, attributes: {}, keep: false, timeout: false,
          duration_ns: 0, duration_ext_ns: 0, input_truncated: false,
        )
      end

      it "reports rasp.rule.match with success block tag" do
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.eval", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.match", 1, tags: {rule_type: "my-type", waf_version: "1.42.99", block: "success"})

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when result matches with timeout" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [{"rule" => {"id" => "test-rule"}}], actions: {}, attributes: {}, keep: false, timeout: true,
          duration_ns: 0, duration_ext_ns: 0,
          input_truncated: false,
        )
      end

      it "reports rasp.rule.match with block irrelevant and rasp.timeout" do
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.eval", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.match", 1, tags: {rule_type: "my-type", waf_version: "1.42.99", block: "irrelevant"})
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.timeout", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when an attribute-only match times out" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [], actions: {}, attributes: {"appsec.api.redirection.move_target" => "/redirect"},
          keep: false, timeout: true, duration_ns: 0, duration_ext_ns: 0, input_truncated: false,
        )
      end

      it "reports evaluation and timeout metrics without a rule match" do
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.eval", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.timeout", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})
        expect(telemetry).not_to receive(:inc).with("specsec", "rasp.rule.match", anything, anything)

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when reporting a ok run result" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false, duration_ns: 0, duration_ext_ns: 0,
          input_truncated: false,
        )
      end

      it "does not set WAF metrics on the span" do
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.eval", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when reporting a ok run result with timeout" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: true, duration_ns: 0, duration_ext_ns: 0,
          input_truncated: false,
        )
      end

      it "does not set WAF metrics on the span" do
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.rule.eval", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})
        expect(telemetry).to receive(:inc)
          .with("specsec", "rasp.timeout", 1, tags: {rule_type: "my-type", waf_version: "1.42.99"})

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when reporting a ok run result with active context" do
      before { allow(Datadog::AppSec).to receive(:active_context).and_return(context) }

      let(:context) { instance_double(Datadog::AppSec::Context, waf_runner_ruleset_version: "1.2.3") }
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 0, duration_ext_ns: 0, input_truncated: false,
        )
      end

      it "does not set WAF metrics on the span" do
        tags = {rule_type: "my-type", waf_version: "1.42.99", event_rules_version: "1.2.3"}
        expect(telemetry).to receive(:inc).with("specsec", "rasp.rule.eval", 1, tags: tags)

        described_class.report_rasp("my-type", run_result)
      end
    end

    context "when reporting a error run result" do
      let(:run_result) do
        Datadog::AppSec::SecurityEngine::Result::Error.new(error_code: -1, duration_ext_ns: 0, input_truncated: false)
      end

      it "does not set WAF metrics on the span" do
        expect(telemetry).not_to receive(:inc)

        described_class.report_rasp("my-type", run_result)
      end
    end
  end

  describe ".report_waf_error" do
    it "reports waf.error with the WAF error code" do
      expect(telemetry).to receive(:inc).with(
        "specsec", "waf.error", 1,
        tags: {waf_version: "1.42.99", event_rules_version: "1.2.3", waf_error: "-3"},
      )

      described_class.report_waf_error(
        Datadog::AppSec::SecurityEngine::Result::Error.new(error_code: -3, duration_ext_ns: 0, input_truncated: false),
        ruleset_version: "1.2.3",
      )
    end

    it "does not report waf.error when result is ok" do
      expect(telemetry).not_to receive(:inc)

      described_class.report_waf_error(
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 0, duration_ext_ns: 0, input_truncated: false,
        ),
        ruleset_version: "1.2.3",
      )
    end
  end

  describe ".report_rasp_error" do
    it "reports rasp.error with the WAF error code and rule tags" do
      expect(telemetry).to receive(:inc).with(
        "specsec", "rasp.error", 1,
        tags: {
          waf_version: "1.42.99",
          event_rules_version: "1.2.3",
          waf_error: "-127",
          rule_type: "ssrf",
          rule_variant: "request",
        },
      )

      described_class.report_rasp_error(
        "ssrf",
        Datadog::AppSec::SecurityEngine::Result::Error.new(error_code: -127, duration_ext_ns: 0, input_truncated: false),
        ruleset_version: "1.2.3",
        phase: "request",
      )
    end

    it "does not report rasp.error when result is ok" do
      expect(telemetry).not_to receive(:inc)

      described_class.report_rasp_error(
        "ssrf",
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 0, duration_ext_ns: 0, input_truncated: false,
        ),
        ruleset_version: "1.2.3",
      )
    end
  end

  describe ".report_user_auth" do
    it "does not report anything when the login is present" do
      expect(telemetry).not_to receive(:inc)

      described_class.report_user_auth("login_success", framework: "devise", login: "alice", id: nil)
    end

    it "reports only the missing login when the ID is present" do
      expect(telemetry).to receive(:inc).with(
        "specsec", "instrum.user_auth.missing_user_login", 1, tags: {framework: "devise", event_type: "login_success"},
      )

      described_class.report_user_auth("login_success", framework: "devise", login: nil, id: "42")
    end

    it "reports the missing login and ID when both are missing" do
      expect(telemetry).to receive(:inc).with(
        "specsec", "instrum.user_auth.missing_user_login", 1, tags: {framework: "devise", event_type: "login_success"},
      )
      expect(telemetry).to receive(:inc).with(
        "specsec", "instrum.user_auth.missing_user_id", 1, tags: {framework: "devise", event_type: "login_success"},
      )

      described_class.report_user_auth("login_success", framework: "devise", login: nil, id: nil)
    end

    it "treats an empty login and ID as missing" do
      expect(telemetry).to receive(:inc).with(
        "specsec", "instrum.user_auth.missing_user_login", 1, tags: {framework: "devise", event_type: "login_success"},
      )
      expect(telemetry).to receive(:inc).with(
        "specsec", "instrum.user_auth.missing_user_id", 1, tags: {framework: "devise", event_type: "login_success"},
      )

      described_class.report_user_auth("login_success", framework: "devise", login: "", id: "")
    end
  end
end

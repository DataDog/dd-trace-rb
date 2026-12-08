# frozen_string_literal: true

require "datadog/appsec/spec_helper"

RSpec.describe Datadog::AppSec::Metrics::Collector do
  subject(:collector) { described_class.new }

  describe "#record_waf" do
    it "counts attribute-only WAF matches" do
      result = Datadog::AppSec::SecurityEngine::Result::Match.new(
        events: [], actions: {}, attributes: {"_dd.appsec.fp.http.endpoint" => "fingerprint"},
        keep: false, timeout: false, duration_ns: 100, duration_ext_ns: 200, input_truncated: false,
      )

      collector.record_waf(result)

      expect(collector.waf.evals).to eq(1)
      expect(collector.waf.matches).to eq(1)
      expect(collector.waf.rule_triggers).to eq(0)
      expect(collector.waf.duration_ns).to eq(100)
    end

    it "counts matches with actions and no events as rule triggers" do
      result = Datadog::AppSec::SecurityEngine::Result::Match.new(
        events: [], actions: {"block_request" => {"status_code" => 403, "type" => "auto"}}, attributes: {},
        keep: false, timeout: false, duration_ns: 100, duration_ext_ns: 200, input_truncated: false,
      )

      collector.record_waf(result)

      expect(collector.waf.matches).to eq(1)
      expect(collector.waf.rule_triggers).to eq(1)
    end

    context "when no results were recorded" do
      it "contains all metrics in initial state" do
        expect(collector.waf.evals).to eq(0)
        expect(collector.waf.matches).to eq(0)
        expect(collector.waf.rule_triggers).to eq(0)
        expect(collector.waf.errors).to eq(0)
        expect(collector.waf.timeouts).to eq(0)
        expect(collector.waf.duration_ns).to eq(0)
        expect(collector.waf.duration_ext_ns).to eq(0)
        expect(collector.waf.inputs_truncated).to eq(0)
      end
    end

    context "when a single result was recorded" do
      before { collector.record_waf(result) }

      let(:result) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false, duration_ns: 100, duration_ext_ns: 200,
          input_truncated: false,
        )
      end

      it "contains metrics of a single result" do
        expect(collector.waf.evals).to eq(1)
        expect(collector.waf.matches).to eq(0)
        expect(collector.waf.rule_triggers).to eq(0)
        expect(collector.waf.errors).to eq(0)
        expect(collector.waf.timeouts).to eq(0)
        expect(collector.waf.duration_ns).to eq(100)
        expect(collector.waf.duration_ext_ns).to eq(200)
        expect(collector.waf.inputs_truncated).to eq(0)
      end
    end

    context "when multiple results were recorded" do
      before do
        collector.record_waf(result_1)
        collector.record_waf(result_2)
      end

      let(:result_1) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false, duration_ns: 100, duration_ext_ns: 200,
          input_truncated: false,
        )
      end

      let(:result_2) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [{"rule" => {"id" => "test-rule"}}], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 1000, duration_ext_ns: 1200,
          input_truncated: false,
        )
      end

      it "contains cumulative metrics of both results" do
        expect(collector.waf.timeouts).to eq(0)
        expect(collector.waf.matches).to eq(1)
        expect(collector.waf.rule_triggers).to eq(1)
        expect(collector.waf.errors).to eq(0)
        expect(collector.waf.duration_ns).to eq(1100)
        expect(collector.waf.duration_ext_ns).to eq(1400)
        expect(collector.waf.inputs_truncated).to eq(0)
      end
    end

    context "when multiple recorded results contain timeout" do
      before do
        collector.record_waf(result_1)
        collector.record_waf(result_2)
        collector.record_waf(result_3)
      end

      let(:result_1) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: true, duration_ns: 100, duration_ext_ns: 500,
          input_truncated: false,
        )
      end

      let(:result_2) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [{"rule" => {"id" => "test-rule"}}], actions: {}, attributes: {}, keep: false, timeout: true,
          duration_ns: 400, duration_ext_ns: 1200,
          input_truncated: false,
        )
      end

      let(:result_3) do
        Datadog::AppSec::SecurityEngine::Result::Error.new(waf_error_code: -1, duration_ext_ns: 300, input_truncated: false)
      end

      it "accumulates timeouts in addition to other metics" do
        expect(collector.waf.evals).to eq(3)
        expect(collector.waf.matches).to eq(1)
        expect(collector.waf.rule_triggers).to eq(1)
        expect(collector.waf.errors).to eq(1)
        expect(collector.waf.timeouts).to eq(2)
        expect(collector.waf.duration_ns).to eq(500)
        expect(collector.waf.duration_ext_ns).to eq(2000)
        expect(collector.waf.inputs_truncated).to eq(0)
      end
    end
  end

  describe "#record_rasp" do
    it "counts attribute-only RASP matches" do
      result = Datadog::AppSec::SecurityEngine::Result::Match.new(
        events: [], actions: {}, attributes: {"appsec.api.redirection.move_target" => "/redirect"},
        keep: true, timeout: false, duration_ns: 100, duration_ext_ns: 200, input_truncated: false,
      )

      collector.record_rasp(result, type: "ssrf", phase: "response")

      expect(collector.rasp.evals).to eq(1)
      expect(collector.rasp.matches).to eq(1)
      expect(collector.rasp.rule_triggers).to eq(0)
      expect(collector.rasp.duration_ns).to eq(100)
      expect(collector.waf.matches).to eq(0)
    end

    it "counts blocking detections as RASP rule triggers without touching WAF counters" do
      result = Datadog::AppSec::SecurityEngine::Result::Match.new(
        events: [], actions: {"block_request" => {"status_code" => 403, "type" => "auto"}}, attributes: {},
        keep: true, timeout: false, duration_ns: 100, duration_ext_ns: 200, input_truncated: false,
      )

      collector.record_rasp(result, type: "ssrf", phase: "response")

      expect(collector.rasp.matches).to eq(1)
      expect(collector.rasp.rule_triggers).to eq(1)
      expect(collector.waf.evals).to eq(0)
      expect(collector.waf.matches).to eq(0)
      expect(collector.waf.rule_triggers).to eq(0)
    end

    context "when no results were recorded" do
      it "contains all metrics in initial state" do
        expect(collector.rasp.evals).to eq(0)
        expect(collector.rasp.matches).to eq(0)
        expect(collector.rasp.rule_triggers).to eq(0)
        expect(collector.rasp.errors).to eq(0)
        expect(collector.rasp.timeouts).to eq(0)
        expect(collector.rasp.duration_ns).to eq(0)
        expect(collector.rasp.duration_ext_ns).to eq(0)
        expect(collector.rasp.inputs_truncated).to eq(0)
        expect(collector.rasp.downstream_requests).to eq(0)
      end
    end

    context "when a single result was recorded" do
      before { collector.record_rasp(result, type: "sql_injection") }

      let(:result) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false, duration_ns: 100, duration_ext_ns: 200,
          input_truncated: false,
        )
      end

      it "contains metrics of a single result" do
        expect(collector.rasp.evals).to eq(1)
        expect(collector.rasp.matches).to eq(0)
        expect(collector.rasp.errors).to eq(0)
        expect(collector.rasp.timeouts).to eq(0)
        expect(collector.rasp.duration_ns).to eq(100)
        expect(collector.rasp.duration_ext_ns).to eq(200)
        expect(collector.rasp.inputs_truncated).to eq(0)
        expect(collector.rasp.downstream_requests).to eq(0)
      end
    end

    context "when multiple calls were made" do
      before do
        collector.record_rasp(result_1, type: "sql_injection")
        collector.record_rasp(result_2, type: "sql_injection")
      end

      let(:result_1) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false, duration_ns: 100, duration_ext_ns: 200,
          input_truncated: false,
        )
      end

      let(:result_2) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [{"rule" => {"id" => "test-rule"}}], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 1000, duration_ext_ns: 1200,
          input_truncated: false,
        )
      end

      it "contains cumulative metrics of both results" do
        expect(collector.rasp.evals).to eq(2)
        expect(collector.rasp.matches).to eq(1)
        expect(collector.rasp.rule_triggers).to eq(1)
        expect(collector.rasp.errors).to eq(0)
        expect(collector.waf.matches).to eq(0)
        expect(collector.waf.rule_triggers).to eq(0)
        expect(collector.rasp.timeouts).to eq(0)
        expect(collector.rasp.duration_ns).to eq(1100)
        expect(collector.rasp.duration_ext_ns).to eq(1400)
        expect(collector.rasp.inputs_truncated).to eq(0)
        expect(collector.rasp.downstream_requests).to eq(0)
      end
    end

    context "when multiple calls contain timeout" do
      before do
        collector.record_rasp(result_1, type: "sql_injection")
        collector.record_rasp(result_2, type: "sql_injection")
        collector.record_rasp(result_3, type: "sql_injection")
      end

      let(:result_1) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: true, duration_ns: 100, duration_ext_ns: 500,
          input_truncated: false,
        )
      end

      let(:result_2) do
        Datadog::AppSec::SecurityEngine::Result::Match.new(
          events: [{"rule" => {"id" => "test-rule"}}], actions: {}, attributes: {}, keep: false, timeout: true,
          duration_ns: 400, duration_ext_ns: 1200, input_truncated: false,
        )
      end

      let(:result_3) do
        Datadog::AppSec::SecurityEngine::Result::Error.new(waf_error_code: -1, duration_ext_ns: 300, input_truncated: false)
      end

      it "accumulates timeouts in addition to other metics" do
        expect(collector.rasp.evals).to eq(3)
        expect(collector.rasp.matches).to eq(1)
        expect(collector.rasp.errors).to eq(1)
        expect(collector.waf.matches).to eq(0)
        expect(collector.waf.errors).to eq(0)
        expect(collector.rasp.timeouts).to eq(2)
        expect(collector.rasp.duration_ns).to eq(500)
        expect(collector.rasp.duration_ext_ns).to eq(2000)
        expect(collector.rasp.inputs_truncated).to eq(0)
        expect(collector.rasp.downstream_requests).to eq(0)
      end
    end

    context "when ssrf was recorded for request and response phases" do
      before do
        collector.record_rasp(result_1, type: "ssrf", phase: "request")
        collector.record_rasp(result_2, type: "ssrf", phase: "response")
      end

      let(:result_1) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 100, duration_ext_ns: 200, input_truncated: false,
        )
      end

      let(:result_2) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 1000, duration_ext_ns: 1200, input_truncated: false,
        )
      end

      it { expect(collector.rasp.downstream_requests).to eq(1) }
    end

    context "when ssrf was recorded for two request phases" do
      before do
        collector.record_rasp(result_1, type: "ssrf", phase: "request")
        collector.record_rasp(result_2, type: "ssrf", phase: "request")
      end

      let(:result_1) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 100, duration_ext_ns: 200, input_truncated: false,
        )
      end

      let(:result_2) do
        Datadog::AppSec::SecurityEngine::Result::Ok.new(
          events: [], actions: {}, attributes: {}, keep: false, timeout: false,
          duration_ns: 1000, duration_ext_ns: 1200, input_truncated: false,
        )
      end

      it { expect(collector.rasp.downstream_requests).to eq(2) }
    end
  end

  describe "#record_ignored_downstream_response_body" do
    context "when no ignored response bodies were recorded" do
      it "contains all metrics in initial state" do
        expect(collector.downstream_responses.content_type_invalid).to eq(0)
        expect(collector.downstream_responses.content_length_missing).to eq(0)
        expect(collector.downstream_responses.content_length_too_big).to eq(0)
        expect(collector.downstream_responses.content_exceed_content_length).to eq(0)
      end
    end

    context "when ignored response bodies were recorded" do
      before do
        collector.record_ignored_downstream_response_body(:content_type_invalid)
        collector.record_ignored_downstream_response_body(:content_length_too_big)
        collector.record_ignored_downstream_response_body(:content_length_too_big)
        collector.record_ignored_downstream_response_body(:content_exceed_content_length)
      end

      it "contains cumulative response body metrics" do
        expect(collector.downstream_responses.content_type_invalid).to eq(1)
        expect(collector.downstream_responses.content_length_missing).to eq(0)
        expect(collector.downstream_responses.content_length_too_big).to eq(2)
        expect(collector.downstream_responses.content_exceed_content_length).to eq(1)
      end
    end

    context "when reason is unknown" do
      it do
        expect { collector.record_ignored_downstream_response_body(:unknown_reason) }.to raise_error(NameError)
      end
    end
  end
end

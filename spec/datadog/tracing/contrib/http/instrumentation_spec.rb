require "datadog/tracing/contrib/support/spec_helper"

require "datadog"
require "net/http"

RSpec.describe Datadog::Tracing::Contrib::HTTP::Instrumentation do
  before do
    Datadog.registry[:http].reset_configuration!
    WebMock.enable!(allow: agent_url)
    Datadog.configure { |c| c.tracing.instrument :http }
    stub_request(:get, "http://127.0.0.1:1234/my/path").to_return(status: 200, body: "{}")
  end

  after do
    Datadog.registry[:http].reset_configuration!
    WebMock.reset!
    WebMock.disable!
  end

  describe "#request" do
    subject(:span_names) do
      Net::HTTP.new("127.0.0.1", 1234).get("/my/path")
      spans.map(&:name)
    end

    context "when tracing is disabled" do
      before do
        Datadog.configure { |c| c.tracing.enabled = false }
      end

      it("does not trace the request") { is_expected.to be_empty }
    end

    context "when the http integration is disabled after patching" do
      before do
        Datadog.configure { |c| c.tracing.instrument :http, enabled: false }
      end

      it("does not trace the request") { is_expected.to be_empty }
    end

    context "when the http integration is disabled after patching and the host has a describes override" do
      before do
        Datadog.configure do |c|
          c.tracing.instrument :http, describes: /127\.0\.0\.1/, service_name: "override-service"
          c.tracing.instrument :http, enabled: false
        end
      end

      it("does not trace the request") { is_expected.to be_empty }
    end

    context "when DD_TRACE_HTTP_ENABLED is true, the host has a describes override without enabled, " \
            "and the http integration is disabled in code" do
      around do |example|
        ClimateControl.modify("DD_TRACE_HTTP_ENABLED" => "true") { example.run }
      end

      before do
        Datadog.configure do |c|
          c.tracing.instrument :http, describes: /127\.0\.0\.1/, service_name: "override-service"
          c.tracing.instrument :http, enabled: false
        end
      end

      it("does not trace the request") { is_expected.to be_empty }
    end

    context "when the host has a describes override with enabled: false" do
      before do
        Datadog.configure { |c| c.tracing.instrument :http, describes: /127\.0\.0\.1/, enabled: false }
      end

      it("does not trace the request") { is_expected.to be_empty }
    end

    context "when another host has a describes override with enabled: false" do
      before do
        Datadog.configure { |c| c.tracing.instrument :http, describes: /other\.example/, enabled: false }
      end

      it("traces the request") { is_expected.to eq(["http.request"]) }
    end

    context "when the host has a describes override with enabled: true and the http integration is disabled afterwards" do
      before do
        Datadog.configure do |c|
          c.tracing.instrument :http, describes: /127\.0\.0\.1/, enabled: true
          c.tracing.instrument :http, enabled: false
        end
      end

      it("traces the request") { is_expected.to eq(["http.request"]) }
    end

    context "when the http integration is re-enabled after being disabled" do
      before do
        Datadog.configure { |c| c.tracing.instrument :http, enabled: false }
        Datadog.configure { |c| c.tracing.instrument :http, enabled: true }
      end

      it("traces the request") { is_expected.to eq(["http.request"]) }
    end
  end
end

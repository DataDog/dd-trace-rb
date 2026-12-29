require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/describes_enabled_examples"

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

    let(:traced_span_name) { "http.request" }
    let(:matching_describes) { /127\.0\.0\.1/ }
    let(:other_describes) { /other\.example/ }

    it_behaves_like "enabled setting of describes configurations", :http

    context "when tracing is disabled" do
      before do
        Datadog.configure { |c| c.tracing.enabled = false }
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

    context "when the http integration is re-enabled after being disabled" do
      before do
        Datadog.configure { |c| c.tracing.instrument :http, enabled: false }
        Datadog.configure { |c| c.tracing.instrument :http, enabled: true }
      end

      it("traces the request") { is_expected.to eq(["http.request"]) }
    end
  end
end

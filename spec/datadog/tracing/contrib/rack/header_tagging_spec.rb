require "rack"

require "datadog/tracing/contrib/rack/header_tagging"

RSpec.describe Datadog::Tracing::Contrib::Rack::HeaderTagging do
  describe ".tag_request_headers" do
    # Reset rack config before each test: HeaderTagging reads the shared
    # rack :quantize option, and other specs in the same batch can leave it
    # set to e.g. {base: :exclude}, which would strip the host from quantized
    # URL header tags and make these assertions order-dependent.
    before { Datadog.registry[:rack].reset_configuration! }

    after do
      Datadog.configuration.tracing.header_tags = []
      Datadog.registry[:rack].reset_configuration!
    end

    let(:span_op) { Datadog::Tracing::SpanOperation.new("rack.request") }
    let(:configuration) { Datadog.configuration.tracing[:rack] }
    let(:env) do
      {
        "HTTP_X_DATADOG_ENDPOINT_SCAN" => "scan-uuid",
        "HTTP_X_DATADOG_SECURITY_TEST" => "test-uuid",
        "HTTP_X_OTHER_HEADER" => "ignored",
      }
    end

    context "when no request headers are configured" do
      before { described_class.tag_request_headers(span_op, env, configuration) }

      it "tags Datadog request attribution headers" do
        aggregate_failures "Datadog request attribution header tags" do
          expect(span_op.get_tag("http.request.headers.x-datadog-endpoint-scan")).to eq("scan-uuid")
          expect(span_op.get_tag("http.request.headers.x-datadog-security-test")).to eq("test-uuid")
          expect(span_op.get_tag("http.request.headers.x-other-header")).to be_nil
        end
      end

      context "when Datadog request attribution headers are absent" do
        let(:env) { {"HTTP_X_OTHER_HEADER" => "ignored"} }

        it "does not tag Datadog request attribution headers" do
          aggregate_failures "Datadog request attribution header tags" do
            expect(span_op.get_tag("http.request.headers.x-datadog-endpoint-scan")).to be_nil
            expect(span_op.get_tag("http.request.headers.x-datadog-security-test")).to be_nil
          end
        end
      end

      context "when Datadog request attribution headers have empty values" do
        let(:env) do
          {
            "HTTP_X_DATADOG_ENDPOINT_SCAN" => "",
            "HTTP_X_DATADOG_SECURITY_TEST" => "",
          }
        end

        it "tags Datadog request attribution headers" do
          aggregate_failures "Datadog request attribution header tags" do
            expect(span_op.get_tag("http.request.headers.x-datadog-endpoint-scan")).to eq("")
            expect(span_op.get_tag("http.request.headers.x-datadog-security-test")).to eq("")
          end
        end
      end
    end

    context "when global header tags are configured for unrelated headers" do
      before do
        Datadog.configuration.tracing.header_tags = ["x-other-header"]
        described_class.tag_request_headers(span_op, env, configuration)
      end

      it "tags Datadog request attribution headers" do
        aggregate_failures "request header tags" do
          expect(span_op.get_tag("http.request.headers.x-datadog-endpoint-scan")).to eq("scan-uuid")
          expect(span_op.get_tag("http.request.headers.x-datadog-security-test")).to eq("test-uuid")
          expect(span_op.get_tag("http.request.headers.x-other-header")).to eq("ignored")
        end
      end
    end

    context "when integration header tags are configured for unrelated headers" do
      before do
        Datadog.configure do |c|
          c.tracing.instrument :rack, headers: {request: ["x-other-header"]}
        end

        described_class.tag_request_headers(span_op, env, configuration)
      end

      it "tags Datadog request attribution headers" do
        aggregate_failures "request header tags" do
          expect(span_op.get_tag("http.request.headers.x-datadog-endpoint-scan")).to eq("scan-uuid")
          expect(span_op.get_tag("http.request.headers.x-datadog-security-test")).to eq("test-uuid")
          expect(span_op.get_tag("http.request.headers.x-other-header")).to eq("ignored")
        end
      end
    end

    context "when a URL-bearing request header is tagged" do
      let(:env) { {"HTTP_REFERER" => "http://example.com/search?q=secret"} }

      context "via integration header tags" do
        before do
          Datadog.configure do |c|
            c.tracing.instrument :rack, headers: {request: ["Referer"]}
          end

          described_class.tag_request_headers(span_op, env, configuration)
        end

        it "quantizes the URL query string" do
          expect(span_op.get_tag("http.request.headers.referer")).to eq("http://example.com/search?q")
        end
      end

      context "via global header tags" do
        before do
          Datadog.configuration.tracing.header_tags = ["Referer"]
          described_class.tag_request_headers(span_op, env, configuration)
        end

        it "quantizes the URL query string" do
          expect(span_op.get_tag("http.request.headers.referer")).to eq("http://example.com/search?q")
        end
      end

      context "via global header tags with a custom tag name" do
        before do
          Datadog.configuration.tracing.header_tags = ["Referer:referer_url"]
          described_class.tag_request_headers(span_op, env, configuration)
        end

        it "quantizes the URL query string under the custom tag name" do
          expect(span_op.get_tag("referer_url")).to eq("http://example.com/search?q")
        end
      end

      context "when the integration configuration does not define :quantize (e.g. Sinatra)" do
        # HeaderTagging is shared; only Rack defines :quantize. Reading it on an
        # integration that doesn't define it raised InvalidOptionError and 500'd
        # every traced request.
        let(:configuration) do
          settings = Class.new(Datadog::Tracing::Contrib::Configuration::Settings) do
            option :headers, default: {}, type: :hash
          end.new
          settings[:headers] = {request: ["Referer"]}
          settings
        end

        it "quantizes with default options instead of raising InvalidOptionError" do
          expect { described_class.tag_request_headers(span_op, env, configuration) }.not_to raise_error
          expect(span_op.get_tag("http.request.headers.referer")).to eq("http://example.com/search?q")
        end
      end

      context "when the global header tags change while the request headers are tagged" do
        before do
          Datadog.configuration.tracing.header_tags = ["Referer:referer_url"]
          renamed_header_tags = Datadog::Tracing::Configuration::HTTP::HeaderTags.new(["Referer:renamed_referer_url"])
          allow(Datadog.configuration.tracing).to receive(:header_tags)
            .and_return(Datadog.configuration.tracing.header_tags, renamed_header_tags)

          described_class.tag_request_headers(span_op, env, configuration)
        end

        it "quantizes the URL query string under the tag name of the header tags used for extraction" do
          expect(span_op.get_tag("referer_url")).to eq("http://example.com/search?q")
        end
      end
    end

    context "when global header tags map a header without a URL to the tag name of a URL-bearing header" do
      let(:env) { {"HTTP_USER_AGENT" => "Example Browser/1.0"} }

      before do
        Datadog.configuration.tracing.header_tags = ["User-Agent:http.request.headers.referer"]
        described_class.tag_request_headers(span_op, env, configuration)
      end

      it "tags the header value unchanged" do
        expect(span_op.get_tag("http.request.headers.referer")).to eq("Example Browser/1.0")
      end
    end

    context "when integration header tags capture a header whose tag name global header tags assign to a URL-bearing header" do
      let(:env) { {"HTTP_X_REQUEST_ID" => "id 123"} }

      before do
        Datadog.configure do |c|
          c.tracing.header_tags = ["Referer:http.request.headers.x-request-id"]
          c.tracing.instrument :rack, headers: {request: ["X-Request-ID"]}
        end

        described_class.tag_request_headers(span_op, env, configuration)
      end

      it "tags the header value unchanged" do
        expect(span_op.get_tag("http.request.headers.x-request-id")).to eq("id 123")
      end
    end
  end

  describe ".tag_response_headers" do
    before do
      # See the note in .tag_request_headers: clear any leaked :quantize
      # option before configuring, so quantized URL header tags are deterministic.
      Datadog.registry[:rack].reset_configuration!
      Datadog.configure do |c|
        c.tracing.instrument :rack, headers: {response: ["foo"]}
      end
    end

    after { Datadog.registry[:rack].reset_configuration! }

    let(:span_op) { Datadog::Tracing::SpanOperation.new("rack.request") }
    let(:configuration) { Datadog.configuration.tracing[:rack] }

    subject(:tag_response_headers) do
      described_class.tag_response_headers(span_op, headers, configuration)
    end

    context "when given a header with a single value from response headers" do
      let(:headers) do
        Rack::Response.new("", 200, {"foo" => "bar"}).headers
      end

      it do
        expect { tag_response_headers }.to change {
          span_op.get_tag("http.response.headers.foo")
        }.to("bar")
      end
    end

    context "when given a header with a multiple values from response headers" do
      context "when given headers object from response" do
        before do
          skip "Rack 1.x does not support multiple header value" unless Rack::Response.new.respond_to?(:add_header)
        end

        # Rack 3.x breaking changes: Response header values can be an Array to handle multiple values
        # (and no longer supports \n encoded headers).
        #
        # Achieve compatibility by using Rack::Response#add_header
        # which provides an interface for adding headers without concern for the underlying format.
        let(:headers) do
          Rack::Response.new.tap do |r|
            r.add_header("foo", "bar")
            r.add_header("foo", "baz")
          end.headers
        end

        it do
          expect { tag_response_headers }.to change {
            span_op.get_tag("http.response.headers.foo")
          }.to("bar,baz")
        end
      end

      context "when given a concatentated string" do
        # Rack 2.x returns a concatentated string for multiple values
        let(:headers) do
          {"foo" => "bar,baz"}
        end

        it do
          expect { tag_response_headers }.to change {
            span_op.get_tag("http.response.headers.foo")
          }.to("bar,baz")
        end
      end

      context "when given an array of strings" do
        # Rack 3.x returns an array of strings for multiple values
        let(:headers) do
          {"foo" => ["bar", "baz"]}
        end

        it do
          expect { tag_response_headers }.to change {
            span_op.get_tag("http.response.headers.foo")
          }.to("bar,baz")
        end
      end
    end

    context "when a URL-bearing response header is tagged" do
      before do
        Datadog.configure do |c|
          c.tracing.instrument :rack, headers: {response: ["Location"]}
        end
      end

      let(:headers) do
        {"Location" => "http://example.com/callback?token=abc123"}
      end

      it "quantizes the URL query string" do
        expect { tag_response_headers }.to change {
          span_op.get_tag("http.response.headers.location")
        }.to("http://example.com/callback?token")
      end

      context "when the URL contains an invalid UTF-8 byte sequence" do
        let(:headers) do
          {"Location" => "http://example.com/callback?token=\xFF"}
        end

        it "tags the quantization placeholder" do
          expect { tag_response_headers }.to change {
            span_op.get_tag("http.response.headers.location")
          }.to("/?")
        end
      end

      context "when the URL is an opaque URI with a query" do
        let(:headers) do
          {"Location" => "myapp:callback?token=abc123"}
        end

        it "quantizes the URL query string" do
          expect { tag_response_headers }.to change {
            span_op.get_tag("http.response.headers.location")
          }.to("myapp:callback?token")
        end
      end

      context "when the header has multiple values" do
        let(:headers) do
          {"Location" => ["http://example.com/first?one=1", "http://example.com/second?two=2"]}
        end

        it "quantizes the URL query string of each value and joins the values" do
          expect { tag_response_headers }.to change {
            span_op.get_tag("http.response.headers.location")
          }.to("http://example.com/first?one,http://example.com/second?two")
        end
      end
    end

    context "when a URL-bearing response header is tagged via global header tags" do
      before do
        Datadog.registry[:rack].reset_configuration!
        Datadog.configuration.tracing.header_tags = ["Location"]
      end

      after { Datadog.configuration.tracing.header_tags = [] }

      let(:headers) do
        {"Location" => ["http://example.com/first?one=1", "http://example.com/second?two=2"]}
      end

      it "quantizes the URL query string of each value of a multi-value header and joins the values" do
        expect { tag_response_headers }.to change {
          span_op.get_tag("http.response.headers.location")
        }.to("http://example.com/first?one,http://example.com/second?two")
      end
    end
  end
end

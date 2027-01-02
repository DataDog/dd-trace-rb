require "spec_helper"

require "stringio"

require "datadog/core/vendor/multipart-post/net/http/post/multipart"

RSpec.describe Datadog::Core::Vendor::Net::HTTP::Post::Multipart do
  subject(:request) { described_class.new("/path", params, headers, "boundary") }

  let(:params) { {"name" => "value", "file" => upload_io} }
  let(:headers) { {} }
  let(:upload_io) do
    Datadog::Core::Vendor::Multipart::Post::UploadIO.new(StringIO.new("{}"), "application/json", "event.json")
  end
  let(:body) { request.body_stream.read }

  it "builds a POST request" do
    expect(request.method).to eq("POST")
  end

  it "renders every parameter as a part followed by the closing boundary" do
    expect(body).to eq(
      "--boundary\r\n" \
      "Content-Disposition: form-data; name=\"name\"\r\n" \
      "\r\n" \
      "value\r\n" \
      "--boundary\r\n" \
      "Content-Disposition: form-data; name=\"file\"; filename=\"event.json\"\r\n" \
      "Content-Length: 2\r\n" \
      "Content-Type: application/json\r\n" \
      "Content-Transfer-Encoding: binary\r\n" \
      "\r\n" \
      "{}\r\n" \
      "--boundary--\r\n",
    )
  end

  it "sets the content type to multipart/form-data with the boundary" do
    expect(request["Content-Type"]).to eq("multipart/form-data; boundary=boundary")
  end

  it "sets the content length to the size of the body in bytes" do
    expect(request.content_length).to eq(body.bytesize)
  end

  context "without a boundary argument" do
    subject(:request) { described_class.new("/path", params) }

    it "uses a random UUID-based boundary in the content type and the body" do
      expect(request.boundary).to match(/\A--\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
      expect(request["Content-Type"]).to eq("multipart/form-data; boundary=#{request.boundary}")
      expect(body).to start_with("--#{request.boundary}\r\n").and end_with("--#{request.boundary}--\r\n")
    end
  end

  context "with a Content-Type header" do
    let(:headers) { {"Content-Type" => "multipart/related"} }

    it "sets the content type to the given media type with the boundary" do
      expect(request["Content-Type"]).to eq("multipart/related; boundary=boundary")
    end
  end

  context "with per-part headers keyed by parameter name strings" do
    let(:headers) { {parts: {"name" => {"Content-Type" => "text/plain"}}} }

    it "renders the per-part headers in the matching part" do
      expect(body).to include("Content-Disposition: form-data; name=\"name\"\r\nContent-Type: text/plain\r\n\r\nvalue\r\n")
    end

    it "leaves the headers argument unchanged" do
      expect { request }.not_to(change { headers })
    end
  end

  context "with an Array parameter value" do
    let(:params) { {"name" => ["first", "second"]} }

    it "renders a part with the parameter name for every element" do
      expect(body).to eq(
        "--boundary\r\n" \
        "Content-Disposition: form-data; name=\"name\"\r\n" \
        "\r\n" \
        "first\r\n" \
        "--boundary\r\n" \
        "Content-Disposition: form-data; name=\"name\"\r\n" \
        "\r\n" \
        "second\r\n" \
        "--boundary--\r\n",
      )
    end
  end
end

RSpec.describe Datadog::Core::Vendor::Net::HTTP::Put::Multipart do
  subject(:request) { described_class.new("/path", {"name" => "value"}, {}, "boundary") }

  it "builds a PUT request with a multipart body" do
    expect(request.method).to eq("PUT")
    expect(request.body_stream.read).to eq(
      "--boundary\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nvalue\r\n--boundary--\r\n",
    )
  end
end

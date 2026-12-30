# frozen_string_literal: true

require "spec_helper"

require "datadog/core/vendor/multipart-post/net/http/post/multipart"

RSpec.describe Datadog::Core::Vendor::Net::HTTP::Post::Multipart do
  subject(:body) { described_class.new("/", params, {}, "boundary").body_stream.read }

  let(:params) { {"name" => "value", "file" => file} }
  let(:file) do
    Datadog::Core::Vendor::Multipart::Post::UploadIO.new(StringIO.new("{}"), "application/json", "event.json")
  end

  it "encodes parameters and files" do
    expect(body).to eq(<<~BODY.gsub("\n", "\r\n"))
      --boundary
      Content-Disposition: form-data; name="name"

      value
      --boundary
      Content-Disposition: form-data; name="file"; filename="event.json"
      Content-Length: 2
      Content-Type: application/json
      Content-Transfer-Encoding: binary

      {}
      --boundary--
    BODY
  end

  context "with deprecation warnings enabled", if: RUBY_VERSION >= "3.4" do
    around do |example|
      deprecated = Warning[:deprecated]
      Warning[:deprecated] = true
      example.run
    ensure
      Warning[:deprecated] = deprecated
    end

    it "does not mutate string literals" do
      expect { body }.not_to output.to_stderr
    end
  end
end

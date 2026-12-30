require "spec_helper"

require "stringio"
require "tempfile"

require "datadog/core/vendor/multipart-post/multipart/post/parts"
require "datadog/core/vendor/multipart-post/multipart/post/composite_read_io"
require "datadog/core/vendor/multipart-post/multipart/post/upload_io"

RSpec.describe Datadog::Core::Vendor::Multipart::Post::Parts::Part do
  describe ".new" do
    context "with a value that has a content type and an original filename" do
      let(:upload_io) do
        Datadog::Core::Vendor::Multipart::Post::UploadIO.new(StringIO.new("contents"), "text/plain", "file.txt")
      end

      it "returns a file part" do
        expect(described_class.new("boundary", "file", upload_io))
          .to be_a(Datadog::Core::Vendor::Multipart::Post::Parts::FilePart)
      end
    end

    context "with a String value and nil headers" do
      subject(:part) { described_class.new("boundary", "name", "value", nil) }

      it "returns a parameter part without additional headers" do
        expect(part).to be_a(Datadog::Core::Vendor::Multipart::Post::Parts::ParamPart)
        expect(part.to_io.read).to eq("--boundary\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nvalue\r\n")
      end
    end
  end
end

RSpec.describe Datadog::Core::Vendor::Multipart::Post::Parts::ParamPart do
  subject(:part) { described_class.new("boundary", :name, value, headers) }

  let(:value) { "value" }
  let(:headers) { {} }

  it "renders the boundary, the disposition with the parameter name and the value" do
    expect(part.to_io.read).to eq("--boundary\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nvalue\r\n")
  end

  context "with Content-ID and Content-Type headers" do
    let(:headers) { {"Content-ID" => "id", "Content-Type" => "application/json"} }

    it "renders both headers" do
      expect(part.to_io.read).to eq(
        "--boundary\r\n" \
        "Content-ID: id\r\n" \
        "Content-Disposition: form-data; name=\"name\"\r\n" \
        "Content-Type: application/json\r\n" \
        "\r\n" \
        "value\r\n",
      )
    end
  end

  context "with a multibyte value" do
    let(:value) { "\u30D5\u30A1\u30A4\u30EB" }

    it "reports the length of the rendered part in bytes" do
      expect(part.length).to eq(73)
    end
  end
end

RSpec.describe Datadog::Core::Vendor::Multipart::Post::Parts::FilePart do
  subject(:part) { described_class.new("boundary", "file", upload_io, headers) }

  let(:upload_io) do
    Datadog::Core::Vendor::Multipart::Post::UploadIO.new(StringIO.new("1234567890"), "text/plain", "file.txt")
  end
  let(:headers) { {} }

  it "renders the head, the IO contents and the trailing line break" do
    expect(part.to_io.read).to eq(
      "--boundary\r\n" \
      "Content-Disposition: form-data; name=\"file\"; filename=\"file.txt\"\r\n" \
      "Content-Length: 10\r\n" \
      "Content-Type: text/plain\r\n" \
      "Content-Transfer-Encoding: binary\r\n" \
      "\r\n" \
      "1234567890\r\n",
    )
  end

  it "reports the length of the rendered part in bytes" do
    expect(part.length).to eq(173)
  end

  context "with headers replacing the defaults and adding new ones" do
    let(:headers) do
      {
        "Content-Disposition" => "attachment",
        "Content-Transfer-Encoding" => "base64",
        "Content-Type" => "application/pdf",
        "Content-ID" => "id",
        "X-Custom" => "custom",
      }
    end

    it "renders the given headers" do
      expect(part.to_io.read).to include(
        "Content-Disposition: attachment; name=\"file\"; filename=\"file.txt\"\r\n",
        "Content-ID: id\r\n",
        "Content-Type: application/pdf\r\n",
        "Content-Transfer-Encoding: base64\r\n",
        "X-Custom: custom\r\n",
      )
    end
  end

  context "with an upload IO backed by a file" do
    let(:upload_io) { Datadog::Core::Vendor::Multipart::Post::UploadIO.new(file.path, "text/plain") }
    let(:file) do
      Tempfile.new("multipart-post-file-part").tap do |tempfile|
        tempfile.write("1234567890")
        tempfile.flush
      end
    end

    after do
      upload_io.io.close
      file.close!
    end

    it "takes the content length from the file size" do
      expect(part.to_io.read).to include("Content-Length: 10\r\n", "\r\n\r\n1234567890\r\n")
    end
  end
end

RSpec.describe Datadog::Core::Vendor::Multipart::Post::Parts::EpiloguePart do
  subject(:part) { described_class.new("boundary") }

  it "renders the closing boundary" do
    expect(part.to_io.read).to eq("--boundary--\r\n")
  end

  it "reports the length of the closing boundary" do
    expect(part.length).to eq(14)
  end
end

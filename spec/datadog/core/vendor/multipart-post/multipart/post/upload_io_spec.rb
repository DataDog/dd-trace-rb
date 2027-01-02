require "spec_helper"

require "stringio"
require "tempfile"

require "datadog/core/vendor/multipart-post/multipart/post/upload_io"

RSpec.describe Datadog::Core::Vendor::Multipart::Post::UploadIO do
  describe "#initialize" do
    context "with an IO that responds to #path" do
      subject(:upload_io) { described_class.new(file, "text/plain") }

      let(:file) { Tempfile.new("multipart-post-upload-io") }

      after { file.close! }

      it "takes the local path and the original filename from the IO path" do
        expect(upload_io).to have_attributes(
          io: file,
          content_type: "text/plain",
          local_path: file.path,
          original_filename: File.basename(file.path),
          opts: {},
        )
      end
    end

    context "with an IO that does not respond to #path, a filename and options" do
      subject(:upload_io) { described_class.new(io, "application/json", "directory/event.json", {"Content-ID" => "id"}) }

      let(:io) { StringIO.new("{}") }

      it "takes the original filename from the basename of the filename and uses a placeholder local path" do
        expect(upload_io).to have_attributes(
          io: io,
          content_type: "application/json",
          local_path: "local.path",
          original_filename: "event.json",
          opts: {"Content-ID" => "id"},
        )
      end
    end

    context "with a file path" do
      subject(:upload_io) { described_class.new(file.path, "text/plain") }

      let(:file) do
        Tempfile.new("multipart-post-upload-io").tap do |tempfile|
          tempfile.write("file contents")
          tempfile.flush
        end
      end

      after do
        upload_io.io.close
        file.close!
      end

      it "opens the file and takes the local path and the original filename from the file path" do
        expect(upload_io).to have_attributes(
          local_path: file.path,
          original_filename: File.basename(file.path),
        )
        expect(upload_io.io.read).to eq("file contents")
      end
    end
  end

  context "when wrapping an IO" do
    subject(:upload_io) { described_class.new(StringIO.new("contents"), "text/plain", "file.txt") }

    it "forwards methods it does not define to the IO" do
      expect(upload_io.read).to eq("contents")
    end

    it "responds to the methods of the IO" do
      expect(upload_io).to respond_to(:rewind)
    end

    it "responds to its own methods" do
      expect(upload_io).to respond_to(:original_filename)
    end
  end

  describe ".convert!" do
    it "raises ArgumentError" do
      expect { described_class.convert!(StringIO.new, "text/plain", "file.txt", "file.txt") }
        .to raise_error(ArgumentError, /convert! has been removed/)
    end
  end
end

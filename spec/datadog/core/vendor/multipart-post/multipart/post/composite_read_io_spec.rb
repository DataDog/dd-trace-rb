require "spec_helper"

require "stringio"

require "datadog/core/vendor/multipart-post/multipart/post/composite_read_io"

RSpec.describe Datadog::Core::Vendor::Multipart::Post::CompositeReadIO do
  subject(:composite_io) { described_class.new(*component_ios) }

  let(:component_ios) { [StringIO.new("the "), StringIO.new("quick "), StringIO.new("brown "), StringIO.new("fox")] }

  describe "#read" do
    context "without a length" do
      it "returns the contents of every component IO in order" do
        expect(composite_io.read).to eq("the quick brown fox")
      end
    end

    context "with a length smaller than the combined contents" do
      it "returns that many bytes, continuing across component IOs" do
        expect(composite_io.read(9)).to eq("the quick")
      end
    end

    context "with successive reads of a fixed length" do
      it "returns consecutive chunks of the combined contents" do
        expect(Array.new(5) { composite_io.read(4) }).to eq(["the ", "quic", "k br", "own ", "fox"])
      end
    end

    context "with a length larger than the combined contents" do
      it "returns all of the combined contents" do
        expect(composite_io.read(32)).to eq("the quick brown fox")
      end
    end

    context "when the combined contents were consumed" do
      before { composite_io.read }

      context "without a length" do
        it "returns an empty string" do
          expect(composite_io.read).to eq("")
        end
      end

      context "with a length" do
        it "returns nil" do
          expect(composite_io.read(1)).to be_nil
        end
      end
    end

    context "with an output buffer" do
      let(:outbuf) { +"previous contents" }

      it "returns the buffer with its contents replaced by the combined contents" do
        expect(composite_io.read(nil, outbuf)).to be(outbuf).and eq("the quick brown fox")
      end
    end

    context "with empty component IOs between non-empty ones" do
      let(:component_ios) { [StringIO.new, StringIO.new("the "), StringIO.new, StringIO.new("quick")] }

      it "returns the contents of the non-empty component IOs" do
        expect(Array.new(3) { composite_io.read(3) }).to eq(["the", " qu", "ick"])
      end
    end

    context "with a nested composite IO" do
      let(:component_ios) { [described_class.new(StringIO.new("the "), StringIO.new("quick ")), StringIO.new("fox")] }

      it "returns the contents of the nested composite IO in place" do
        expect(composite_io.read).to eq("the quick fox")
      end
    end

    context "with component IOs in different encodings" do
      let(:component_ios) { [StringIO.new("\x86".b), StringIO.new("\u30D5\u30A1")] }

      it "returns the bytes of every component IO as a binary string" do
        expect(composite_io.read).to eq("\x86\xE3\x83\x95\xE3\x82\xA1".b).and have_attributes(encoding: Encoding::BINARY)
      end
    end

    context "when the composite IO is closed" do
      before { composite_io.close }

      it "raises IOError" do
        expect { composite_io.read }.to raise_error(IOError, "CompositeReadIO is closed!")
      end
    end
  end

  describe "#rewind" do
    before { composite_io.read }

    it "makes the next read return the combined contents from the start" do
      composite_io.rewind

      expect(composite_io.read).to eq("the quick brown fox")
    end
  end

  describe "#close" do
    it "closes every component IO" do
      composite_io.close

      expect(component_ios).to all(be_closed)
    end

    it "marks the composite IO as closed" do
      expect { composite_io.close }.to change(composite_io, :closed?).from(false).to(true)
    end
  end

  context "when used as the source of IO.copy_stream" do
    let(:destination) { StringIO.new }

    it "copies the combined contents to the destination" do
      IO.copy_stream(composite_io, destination)

      expect(destination.string).to eq("the quick brown fox")
    end
  end
end

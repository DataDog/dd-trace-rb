# frozen_string_literal: true

require "datadog/tracing/transport/native"
require "datadog/tracing/span"
require "datadog/tracing/span_link"
require "datadog/tracing/trace_digest"
require "datadog/tracing/trace_segment"
require "datadog/tracing/transport/trace_formatter"
require "datadog/appsec"
require "datadog/appsec/actions_handler/serializable_backtrace"
require "socket"
require "msgpack"
require_relative "../provenance_shared_examples"

# Verifies that span data put into traces arrives on the wire (at the
# mock agent) with the correct field values after going through the
# full native transport path:
#
#   Ruby Span -> C extension -> Rust serialization -> msgpack -> HTTP -> mock agent
#
RSpec.describe "Native transport wire-level conformance" do
  before do
    skip_if_libdatadog_not_supported
  end

  # ---------------------------------------------------------------------------
  # Capturing mock agent: runs in a fork, writes captured request bodies
  # to a pipe so the parent can read and deserialize them.
  # ---------------------------------------------------------------------------

  class CapturingMockAgent # rubocop:disable Lint/ConstantDefinitionInBlock
    attr_reader :port

    def initialize
      @read_io, @write_io = IO.pipe
      server = TCPServer.new("127.0.0.1", 0)
      @port = server.addr[1]

      @pid = fork do
        @read_io.close

        body = '{"rate_by_service":{"service:,env:":1.0}}'
        http_response = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n" \
                        "Content-Type: application/json\r\n\r\n#{body}"
        pipe_mutex = Mutex.new

        loop do
          client = begin
            server.accept
          rescue
            break
          end
          Thread.new(client) do |c|
            request_line = c.gets
            next c.close if request_line.nil?

            # Read headers
            content_length = 0
            headers = {}
            path = request_line.split(" ")[1]
            while (line = c.gets) && line != "\r\n"
              key, value = line.split(":", 2)
              headers[key.downcase] = value.strip
            end
            content_length = headers.fetch("content-length", "0").to_i

            # Read body
            request_body = (content_length > 0) ? c.read(content_length) : ""
            c.print http_response

            # Write captured trace payloads (skip /info requests)
            if path&.include?("/traces") && !request_body.empty?
              payload = Marshal.dump(body: request_body, headers: headers)
              pipe_mutex.synchronize do
                @write_io.write([payload.bytesize].pack("N"))
                @write_io.write(payload)
                @write_io.flush
              end
            end
          rescue # rubocop:disable Lint/SuppressedException
          ensure
            begin
              c.close
            rescue
              nil
            end
          end
        end
      end

      server.close
      @write_io.close
    end

    def read_request(timeout: 5)
      ready = IO.select([@read_io], nil, nil, timeout)
      raise "Timeout waiting for agent to receive a trace payload" unless ready

      len_bytes = @read_io.read(4)
      raise "Agent pipe closed" if len_bytes.nil? || len_bytes.bytesize < 4

      len = len_bytes.unpack1("N")
      Marshal.load(@read_io.read(len)) # rubocop:disable Security/MarshalLoad
    end

    def read_payload(timeout: 5)
      read_request(timeout: timeout).fetch(:body)
    end

    def stop
      NativeTransportForkIsolation.reap_process(@pid)
    ensure
      begin
        @read_io.close unless @read_io.closed?
      rescue IOError
        nil
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  around do |example|
    Datadog.configuration.apm.tracing.enabled = apm_tracing_enabled
    @mock_agent = CapturingMockAgent.new
    agent_settings = Struct.new(:url, :timeout_seconds).new("http://127.0.0.1:#{@mock_agent.port}", 30)
    @transport = Datadog::Tracing::Transport::Native::Transport.new(
      agent_settings: agent_settings,
      logger: Logger.new(File::NULL),
    )

    example.run
  ensure
    begin
      NativeTransportForkIsolation.dispose(@transport)
    ensure
      @transport = nil
      begin
        GC.start
      ensure
        begin
          @mock_agent&.stop
        ensure
          @mock_agent = nil
        end
      end
    end
  end

  let(:mock_agent) { @mock_agent }
  let(:native_module) { Datadog::Tracing::Transport::Native }
  let(:transport) { @transport }
  let(:apm_tracing_enabled) { true }

  describe "client-computed stats header" do
    [true, false].each do |enabled|
      context "with APM tracing #{enabled ? "enabled" : "disabled"}" do
        let(:apm_tracing_enabled) { enabled }

        it "disables Agent stats only when APM tracing is disabled" do
          expect(transport.send_traces([make_trace([{name: "request"}])])).to all(be_ok)
          headers = mock_agent.read_request.fetch(:headers)

          if enabled
            expect(headers).not_to have_key("datadog-client-computed-stats")
          else
            expect(headers.fetch("datadog-client-computed-stats")).to match(/\A(?:true|yes)\z/)
          end
        end
      end
    end
  end

  describe "client-computed top-level header" do
    it "tells the Agent to use the tracer's top-level markings" do
      trace = make_trace([
        {name: "service.entry", id: 1, parent_id: 99, service_entry: true},
        {name: "partially.flushed.child", id: 2, parent_id: 98},
      ])
      expect(transport.send_traces([trace])).to all(be_ok)
      request = mock_agent.read_request

      expect(request.fetch(:headers).fetch("datadog-client-computed-top-level")).to eq("true")
      spans = MessagePack.unpack(request.fetch(:body)).fetch(0)
      expect(spans[0]["metrics"]).to include("_dd.top_level" => 1.0)
      expect(spans[1]).to include("name" => "partially.flushed.child", "span_id" => 2, "parent_id" => 98)
      expect(spans[1].fetch("metrics")).not_to have_key("_dd.top_level")
    end
  end

  def make_trace(spans_attrs)
    trace_id = rand(1 << 62)
    spans = spans_attrs.map do |attrs|
      Datadog::Tracing::Span.new(
        attrs[:name],
        service: attrs[:service] || "conformance-svc",
        resource: attrs[:resource] || attrs[:name],
        type: attrs[:type],
        id: attrs[:id] || rand(1 << 62),
        parent_id: attrs[:parent_id] || 0,
        trace_id: attrs[:trace_id] || trace_id,
        status: attrs[:error] || 0,
        service_entry: attrs[:service_entry] || false,
      ).tap do |span|
        (attrs[:meta] || {}).each { |k, v| span.set_tag(k, v) }
        (attrs[:metrics] || {}).each { |k, v| span.set_metric(k, v) }
        span.links.concat(attrs[:links] || [])
        (attrs[:metastruct] || {}).each { |k, v| span.set_metastruct_tag(k, v) }
      end
    end
    Datadog::Tracing::TraceSegment.new(
      spans,
      id: trace_id,
      root_span_id: spans.first.id,
      apm_tracing_enabled: apm_tracing_enabled,
    )
  end

  def send_and_decode(traces)
    responses = transport.send_traces(traces)
    expect(responses.first.ok?).to be(true), "send failed: #{responses.first.inspect}"

    raw = mock_agent.read_payload
    MessagePack.unpack(raw)
  end

  # ---------------------------------------------------------------------------
  # Tests
  # ---------------------------------------------------------------------------

  describe "transport provenance" do
    it_behaves_like "transport provenance on the wire", "native"
  end

  describe "single span" do
    it "preserves scalar fields on the wire" do
      trace = make_trace([{
        name: "web.request",
        service: "my-service",
        resource: "GET /users",
        type: "web",
        id: 12345,
        parent_id: 67890,
        error: 1,
      }])

      decoded = send_and_decode([trace])

      # v0.4 format: Array<Array<SpanHash>>
      expect(decoded).to be_an(Array)
      expect(decoded.length).to eq(1) # one trace chunk

      chunk = decoded.first
      expect(chunk.length).to eq(1) # one span

      span = chunk.first
      expect(span["name"]).to eq("web.request")
      expect(span["service"]).to eq("my-service")
      expect(span["resource"]).to eq("GET /users")
      expect(span["type"]).to eq("web")
      expect(span["span_id"]).to eq(12345)
      expect(span["parent_id"]).to eq(67890)
      expect(span["error"]).to eq(1)
    end
  end

  describe "meta and metrics" do
    it "preserves string tags on the wire" do
      trace = make_trace([{
        name: "op",
        meta: {
          "http.method" => "POST",
          "http.url" => "/api/v1/traces",
          "component" => "rack",
        },
      }])

      decoded = send_and_decode([trace])
      meta = decoded.first.first["meta"]

      expect(meta["http.method"]).to eq("POST")
      expect(meta["http.url"]).to eq("/api/v1/traces")
      expect(meta["component"]).to eq("rack")
    end

    it "preserves numeric metrics on the wire" do
      trace = make_trace([{
        name: "op",
        metrics: {
          "_dd.measured" => 1.0,
          "_sampling_priority_v1" => 2.0,
          "custom.metric" => 42.5,
        },
      }])

      decoded = send_and_decode([trace])
      metrics = decoded.first.first["metrics"]

      expect(metrics["_dd.measured"]).to eq(1.0)
      expect(metrics["_sampling_priority_v1"]).to eq(2.0)
      expect(metrics["custom.metric"]).to eq(42.5)
    end

    it "preserves structured metadata as per-key MessagePack blobs" do
      trace = make_trace([{
        name: "op",
        metastruct: {
          :"_dd.stack" => {
            "frames" => [{"file" => "app.rb", "line" => 42}],
            "enabled" => true,
          },
          "ai_guard" => {
            "messages" => ["hello", nil],
            "score" => 0.75,
            :enabled => false,
            "negative" => -9_223_372_036_854_775_808,
            "unsigned" => 18_446_744_073_709_551_615,
            "binary" => "\x00\xff".b,
            "transcoded" => (+"caf\xe9").force_encoding(Encoding::ISO_8859_1),
          },
        },
      }])

      decoded = send_and_decode([trace])
      metastruct = decoded.first.first["meta_struct"]

      expect(MessagePack.unpack(metastruct["_dd.stack"])).to eq(
        "frames" => [{"file" => "app.rb", "line" => 42}],
        "enabled" => true,
      )
      expect(MessagePack.unpack(metastruct["ai_guard"])).to eq(
        "messages" => ["hello", nil],
        "score" => 0.75,
        "enabled" => false,
        "negative" => -9_223_372_036_854_775_808,
        "unsigned" => 18_446_744_073_709_551_615,
        "binary" => "\x00\xff".b,
        "transcoded" => "café",
      )
    end

    it "preserves AppSec serializable backtraces" do
      backtrace = Datadog::AppSec::ActionsHandler::SerializableBacktrace.new(
        locations: caller_locations(0, 1),
        stack_id: "stack-1",
      )
      trace = make_trace([{
        name: "op",
        metastruct: {"_dd.stack" => {"exploit" => [backtrace]}},
      }])

      decoded = send_and_decode([trace])
      stack = MessagePack.unpack(decoded.first.first["meta_struct"]["_dd.stack"])
      serialized_backtrace = stack.fetch("exploit").first

      expect(serialized_backtrace).to include(
        "id" => "stack-1",
        "language" => "ruby",
      )
      expect(serialized_backtrace.fetch("frames")).to contain_exactly(
        include("file" => __FILE__, "line" => an_instance_of(Integer)),
      )
    end

    it "snapshots string bytes before later Ruby normalisation mutates or relocates them" do
      text = +"original text"
      binary = +"\x00\xff".b
      relocated = +"short"
      backtrace = Datadog::AppSec::ActionsHandler::SerializableBacktrace.new(
        locations: [],
        stack_id: "stack-1",
      )
      backtrace.define_singleton_method(:to_h) do
        text.setbyte(0, "X".ord)
        binary.setbyte(0, 0x7f)
        relocated.replace("relocated " * 100)
        {"id" => "stack-1", "language" => "ruby", "frames" => []}
      end
      trace = make_trace([{
        name: "op",
        metastruct: {"mutation" => [text, binary, relocated, backtrace]},
      }])

      decoded = send_and_decode([trace])
      values = MessagePack.unpack(decoded.first.first["meta_struct"]["mutation"])

      expect(values).to eq([
        "original text",
        "\x00\xff".b,
        "short",
        {"id" => "stack-1", "language" => "ruby", "frames" => []},
      ])
    end
  end

  describe "trace ID" do
    it "preserves 64-bit trace IDs" do
      tid = 0x00000000deadbeef
      trace = make_trace([{name: "op", trace_id: tid}])
      decoded = send_and_decode([trace])
      expect(decoded.first.first["trace_id"]).to eq(tid)
    end

    it "preserves the low 64 bits of 128-bit trace IDs" do
      low = 0xdeadbeef12345678
      high = 0x00000001
      tid = (high << 64) | low
      trace = make_trace([{name: "op", trace_id: tid}])
      decoded = send_and_decode([trace])

      # The wire format trace_id field is 64-bit (low half only);
      # high bits go into meta as _dd.p.tid
      expect(decoded.first.first["trace_id"]).to eq(low)
    end
  end

  describe "span links" do
    # dropped_attributes_count remains deferred until the Agent protocol
    # allocates a span-link field for it.
    it "preserves supported canonical values and link order on the wire" do
      first = Datadog::Tracing::SpanLink.new(
        Datadog::Tracing::TraceDigest.new(
          trace_id: (0x1234 << 64) | 0x5678,
          span_id: 0x9abc,
          trace_sampling_priority: 1,
          trace_state: "vendor=value",
        ),
        attributes: {"operation" => "receive", "batch" => [1, true]},
      )
      second = Datadog::Tracing::SpanLink.new(
        Datadog::Tracing::TraceDigest.new(
          trace_id: 22,
          span_id: 33,
          trace_sampling_priority: 0,
        ),
      )
      trace = make_trace([{name: "consumer", links: [first, second]}])

      links = send_and_decode([trace]).first.first["span_links"]

      expect(links).to eq(
        [
          {
            "trace_id" => 0x5678,
            "trace_id_high" => 0x1234,
            "span_id" => 0x9abc,
            "attributes" => {
              "operation" => "receive",
              "batch.0" => "1",
              "batch.1" => "true",
            },
            "tracestate" => "vendor=value",
            "flags" => 0x8000_0001,
          },
          {
            "trace_id" => 22,
            "trace_id_high" => 0,
            "span_id" => 33,
            "flags" => 0x8000_0000,
          },
        ],
      )
    end

    it "snapshots stateful canonical hashes exactly once" do
      calls = []
      attributes = {"operation" => +"receive"}
      canonical = {
        trace_id: 1,
        span_id: 2,
        flags: 0,
      }
      canonical.default_proc = proc do |hash, key|
        calls << key
        case key
        when :trace_id_high
          hash[:trace_id] = 10
          3
        when :attributes
          hash[:span_id] = 20
          attributes
        when :tracestate
          attributes["operation"].replace("mutated")
          hash[:flags] = 0x8000_0001
          "vendor=value"
        else
          raise "unexpected default key: #{key}"
        end
      end
      stateful_link = instance_double(Datadog::Tracing::SpanLink, to_hash: canonical)
      trace = make_trace([{name: "consumer", links: [stateful_link]}])

      link = send_and_decode([trace]).first.first["span_links"].first

      expect(calls).to eq([:trace_id_high, :attributes, :tracestate])
      expect(link).to eq(
        "trace_id" => 1,
        "trace_id_high" => 3,
        "span_id" => 2,
        "attributes" => {"operation" => "receive"},
        "tracestate" => "vendor=value",
        "flags" => 0x8000_0001,
      )
    end

    it "normalizes links before borrowing scalar string pointers" do
      trace = nil
      stateful_link = instance_double(Datadog::Tracing::SpanLink)
      allow(stateful_link).to receive(:to_hash) do
        span = trace.spans.first
        span.name.replace("n" * 512)
        span.service.replace("s" * 512)
        span.resource.replace("r" * 512)
        span.type.replace("t" * 512)
        {trace_id: 1, span_id: 2, flags: 0}
      end
      trace = make_trace([{
        name: +"name",
        service: +"service",
        resource: +"resource",
        type: +"type",
        links: [stateful_link],
      }])

      span = send_and_decode([trace]).first.first

      expect(span).to include(
        "name" => "n" * 512,
        "service" => "s" * 512,
        "resource" => "r" * 512,
        "type" => "t" * 512,
      )
    end

    it "preserves empty attribute values on the wire" do
      link = Datadog::Tracing::SpanLink.new(
        Datadog::Tracing::TraceDigest.new(
          trace_id: 5,
          span_id: 6,
          trace_sampling_priority: 0,
        ),
        attributes: {"empty" => ""},
      )
      trace = make_trace([{name: "consumer", links: [link]}])

      decoded = send_and_decode([trace]).first.first["span_links"].first

      expect(decoded).to eq(
        "trace_id" => 5,
        "trace_id_high" => 0,
        "span_id" => 6,
        "attributes" => {"empty" => ""},
        "flags" => 0x8000_0000,
      )
    end
  end

  describe "multiple spans in one trace" do
    it "preserves all spans in a single chunk" do
      trace = make_trace([
        {name: "parent.op", id: 100, parent_id: 0},
        {name: "child.op", id: 200, parent_id: 100},
        {name: "sibling.op", id: 300, parent_id: 100},
      ])

      decoded = send_and_decode([trace])

      expect(decoded.length).to eq(1)
      names = decoded.first.map { |s| s["name"] }.sort
      expect(names).to eq(["child.op", "parent.op", "sibling.op"])
    end
  end

  describe "multiple trace chunks" do
    it "sends all chunks in one payload" do
      trace1 = make_trace([{name: "trace1.op"}])
      trace2 = make_trace([{name: "trace2.op"}])

      decoded = send_and_decode([trace1, trace2])

      expect(decoded.length).to eq(2)
      names = decoded.map { |chunk| chunk.first["name"] }.sort
      expect(names).to eq(["trace1.op", "trace2.op"])
    end
  end

  describe "APM tracing marker" do
    let(:trace) do
      make_trace([
        {name: "parent.op", id: 100, parent_id: 0},
        {name: "child.op", id: 200, parent_id: 100},
      ])
    end

    context "with APM tracing enabled" do
      let(:apm_tracing_enabled) { true }

      it "sends every span without the _dd.apm.enabled metric" do
        metrics = send_and_decode([trace]).first.map { |span| span.fetch("metrics", {}) }

        expect(metrics).not_to include(have_key("_dd.apm.enabled"))
      end
    end

    context "with APM tracing disabled" do
      let(:apm_tracing_enabled) { false }

      it "sends every span with the _dd.apm.enabled metric set to 0" do
        metrics = send_and_decode([trace]).first.map { |span| span.fetch("metrics") }

        expect(metrics.map { |span_metrics| span_metrics["_dd.apm.enabled"] }).to eq([0, 0])
      end
    end
  end
end

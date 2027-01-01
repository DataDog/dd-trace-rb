# frozen_string_literal: true

require "datadog/tracing/transport/native"
require "datadog/tracing/span"
require "datadog/tracing/span_event"
require "datadog/tracing/span_link"
require "datadog/tracing/trace_digest"
require "datadog/tracing/trace_segment"
require "socket"
require "json"
require "msgpack"
require "securerandom"

# End-to-end checks of the native V1 trace protocol:
#
#   Ruby Span -> C extension -> native V1 chunks -> libdatadog -> HTTP -> mock agent
#
# libdatadog picks the wire format from the agent's /info, so each scenario
# uses an agent that either advertises /v1.0/traces or not.
RSpec.describe "Native transport V1 trace protocol" do
  before do
    skip_if_libdatadog_not_supported
    # Otherwise negotiated with whichever agent the global components target.
    allow(Datadog.configuration.tracing).to receive(:native_span_events).and_return(true)
  end

  # Runs in a fork and reports each trace and stats request (path, headers,
  # body) through a pipe.
  class V1CapturingAgent # rubocop:disable Lint/ConstantDefinitionInBlock
    V1_PATH = "/v1.0/traces"
    V04_PATH = "/v0.4/traces"
    STATS_PATH = "/v0.6/stats"

    attr_reader :port, :history

    # +client_drop_p0s+ advertises that the Agent expects client-computed
    # stats, which is what lets a tracer compute and send them.
    def initialize(v1:, client_drop_p0s: false)
      @history = []
      @read_io, @write_io = IO.pipe
      server = TCPServer.new("127.0.0.1", 0)
      @port = server.addr[1]
      # A distinct state makes libdatadog refresh its process-global /info
      # cache, which a previous example's agent may have populated.
      state = SecureRandom.hex(8)
      endpoints = [V04_PATH, "/v0.5/traces", STATS_PATH]
      endpoints << V1_PATH if v1
      info = JSON.generate(
        version: "7.99.0", endpoints: endpoints, span_events: true, client_drop_p0s: client_drop_p0s,
      )

      @pid = fork do
        @read_io.close
        pipe_mutex = Mutex.new
        loop do
          client = begin
            server.accept
          rescue
            break
          end
          Thread.new(client) do |c|
            request_line = c.gets
            next if request_line.nil?

            path = request_line.split(" ")[1]
            headers = {}
            while (line = c.gets) && line != "\r\n"
              key, value = line.split(":", 2)
              headers[key.downcase] = value.strip
            end
            body = c.read(headers.fetch("content-length", "0").to_i)

            status, response = if path == "/info"
              [200, info]
            elsif path == V1_PATH && !v1
              [404, "404 page not found"]
            else
              [200, '{"rate_by_service":{"service:,env:":1.0}}']
            end
            # Reported before responding, so every request of a completed send
            # is already in the pipe.
            if path&.include?("/traces") || path == STATS_PATH
              payload = Marshal.dump(path: path, headers: headers, body: body)
              pipe_mutex.synchronize do
                @write_io.write([payload.bytesize].pack("N"))
                @write_io.write(payload)
                @write_io.flush
              end
            end

            c.print "HTTP/1.1 #{status} OK\r\nContent-Length: #{response.bytesize}\r\n" \
                    "Content-Type: application/json\r\nDatadog-Agent-State: #{state}\r\n\r\n#{response}"
          rescue # rubocop:disable Lint/SuppressedException
          ensure
            c&.close
          end
        end
      end

      server.close
      @write_io.close
    end

    def read_request(timeout: 5)
      raise "Timeout waiting for a trace request" unless IO.select([@read_io], nil, nil, timeout)

      len_bytes = @read_io.read(4)
      raise "Agent pipe closed" if len_bytes.nil? || len_bytes.bytesize < 4

      request = Marshal.load(@read_io.read(len_bytes.unpack1("N"))) # rubocop:disable Security/MarshalLoad
      @history << request
      request
    end

    # Every request reported so far; libdatadog may retry a failed one.
    def drain_requests
      requests = []
      requests << read_request while IO.select([@read_io], nil, nil, 0)
      requests
    end

    def stop
      NativeTransportForkIsolation.reap_process(@pid)
    ensure
      @read_io.close unless @read_io.closed?
    end
  end

  # Decodes the V1 msgpack payload, resolving its streaming string table.
  # Attribute values keep their wire type: String, Float, Integer, boolean, or
  # a binary String for bytes.
  class V1PayloadDecoder # rubocop:disable Lint/ConstantDefinitionInBlock
    def self.decode(body)
      new(body).payload
    end

    def initialize(body)
      @unpacker = MessagePack::Unpacker.new
      @unpacker.feed(body)
      @strings = [""]
    end

    def payload
      read_map do |key, payload|
        case key
        when 2..9 then payload[key] = string
        when 10 then payload[:attributes] = attributes
        when 11 then payload[:chunks] = read_array { chunk }
        else raise "unknown payload key #{key}"
        end
      end
    end

    private

    PAYLOAD_KEYS = {2 => :container_id, 3 => :language_name, 4 => :language_version, 5 => :tracer_version,
                    6 => :runtime_id, 7 => :env, 8 => :hostname, 9 => :app_version}.freeze

    def read_map
      result = {}
      @unpacker.read_map_header.times { yield @unpacker.read, result }
      result.transform_keys { |key| PAYLOAD_KEYS.fetch(key, key) }
    end

    def read_array(count = @unpacker.read_array_header)
      Array.new(count) { yield }
    end

    def trace_id(bytes)
      high, low = bytes.unpack("Q>Q>")
      (high << 64) | low
    end

    def string
      value = @unpacker.read
      return @strings.fetch(value) if value.is_a?(Integer)

      @strings << value
      value
    end

    def attributes
      read_array(@unpacker.read_array_header / 3) { [string, typed_value] }.to_h
    end

    def typed_value
      case (type = @unpacker.read)
      when 1 then string
      when 2, 3, 4, 5 then @unpacker.read
      when 6 then read_array(@unpacker.read_array_header / 2) { typed_value }
      when 7 then attributes
      else raise "unknown attribute type #{type}"
      end
    end

    def chunk
      read_map do |key, chunk|
        case key
        when 1 then chunk[:priority] = @unpacker.read
        when 2 then chunk[:origin] = string
        when 3 then chunk[:attributes] = attributes
        when 4 then chunk[:spans] = read_array { span }
        when 6 then chunk[:trace_id] = trace_id(@unpacker.read)
        when 7 then chunk[:sampling_mechanism] = @unpacker.read
        else raise "unknown chunk key #{key}"
        end
      end
    end

    SPAN_KEYS = {1 => :service, 2 => :name, 3 => :resource, 4 => :span_id, 5 => :parent_id, 6 => :start,
                 7 => :duration, 8 => :error, 9 => :attributes, 10 => :type, 11 => :links, 12 => :events,
                 13 => :env, 14 => :version, 15 => :component, 16 => :kind}.freeze

    def span
      read_map do |key, span|
        name = SPAN_KEYS.fetch(key)
        span[name] = case name
        when :service, :name, :resource, :type, :env, :version, :component then string
        when :attributes then attributes
        when :links then read_array { link }
        when :events then read_array { event }
        else @unpacker.read
        end
      end
    end

    def link
      read_map do |key, link|
        case key
        when 1 then link[:trace_id] = trace_id(@unpacker.read)
        when 2 then link[:span_id] = @unpacker.read
        when 3 then link[:attributes] = attributes
        when 4 then link[:tracestate] = string
        when 5 then link[:flags] = @unpacker.read
        end
      end
    end

    def event
      read_map do |key, event|
        case key
        when 1 then event[:time_unix_nano] = @unpacker.read
        when 2 then event[:name] = string
        when 3 then event[:attributes] = attributes
        end
      end
    end
  end

  def build_transport(agent, v1_protocol:)
    agent_settings = Struct.new(:url, :timeout_seconds).new("http://127.0.0.1:#{agent.port}", 30)
    Datadog::Tracing::Transport::Native::Transport.new(
      agent_settings: agent_settings,
      logger: Logger.new(File::NULL),
      v1_protocol: v1_protocol,
    )
  end

  def with_agent(v1:, client_drop_p0s: false)
    agent = V1CapturingAgent.new(v1: v1, client_drop_p0s: client_drop_p0s)
    yield agent
  ensure
    agent&.stop
  end

  def with_transport(agent, v1_protocol:)
    transport = build_transport(agent, v1_protocol: v1_protocol)
    yield transport
  ensure
    NativeTransportForkIsolation.dispose(transport)
  end

  # The exporter learns the agent's endpoints asynchronously from /info, and a
  # 404 on /v1.0/traces only switches the next send to v0.4, so an early send
  # can still use the previous format. Sends fresh traces until one reaches +path+.
  def send_until(transport, agent, path, attempts: 5)
    attempts.times do
      responses = transport.send_traces(yield)
      request = agent.drain_requests.find { |r| r.fetch(:path) == path }
      next unless request

      expect(responses).to all(be_ok)
      return request
    end
    raise "No trace request reached #{path} after #{attempts} attempts"
  end

  let(:start_time) { Time.at(1_700_000_000, 123_456_789, :nsec) }
  let(:trace_id_128) { (0x6789abcd00000000 << 64) | 0x1234 }

  def span(name, id:, parent_id:, trace_id:, service: "svc", **options)
    meta = options.fetch(:meta, {})
    metrics = options.fetch(:metrics, {})
    Datadog::Tracing::Span.new(
      name,
      service: service,
      resource: options.fetch(:resource, name),
      type: options[:type],
      id: id,
      parent_id: parent_id,
      trace_id: trace_id,
      start_time: start_time,
      duration: options.fetch(:duration, 0.25),
      status: options.fetch(:status, 0),
      service_entry: options.fetch(:service_entry, false),
      links: options.fetch(:links, []),
      events: options.fetch(:events, []),
    ).tap do |s|
      meta.each { |k, v| s.set_tag(k, v) }
      metrics.each { |k, v| s.set_metric(k, v) }
      options.fetch(:metastruct, {}).each { |k, v| s.set_metastruct_tag(k, v) }
    end
  end

  def segment(spans, root_span_id:, **options)
    Datadog::Tracing::TraceSegment.new(spans, id: spans.first.trace_id, root_span_id: root_span_id, **options)
  end

  # A complete trace with a local root, exercising every mapped field. Built
  # fresh on each call: formatting and legacy event handling mutate spans.
  def rich_trace(trace_id: trace_id_128)
    link_digest = Datadog::Tracing::TraceDigest.new(trace_id: (7 << 64) | 8, span_id: 9, trace_sampling_priority: 0)
    unset_flags_digest = Datadog::Tracing::TraceDigest.new(trace_id: 10, span_id: 11)
    root = span(
      "web.request", id: 1, parent_id: 0, trace_id: trace_id, type: "web", service_entry: true,
      meta: {"env" => "prod", "version" => "1.2.3", "component" => "rack", "span.kind" => "server",
             "http.method" => "GET"},
      metrics: {"_dd.measured" => 1, "custom.ratio" => 0.5},
      events: [Datadog::Tracing::SpanEvent.new(
        "exception",
        time_unix_nano: 1_700_000_000_500_000_000,
        attributes: {"message" => "boom", "count" => 3, "ratio" => 0.5, "handled" => false,
                     "lines" => [1, 2], "tags" => %w[a b]},
      )],
      links: [Datadog::Tracing::SpanLink.new(link_digest, attributes: {"kind" => "follows"}),
        Datadog::Tracing::SpanLink.new(unset_flags_digest)],
      metastruct: {"_dd.stack" => {"frames" => [{"line" => 42}]}},
    )
    child = span(
      "db.query", id: 2, parent_id: 1, trace_id: trace_id, service: "db", status: 1,
      meta: {"env" => "prod", "component" => "pg", "span.kind" => "process", "db.system" => "postgresql"},
    )
    segment(
      [child, root], root_span_id: 1,
      sampling_priority: 2, origin: "synthetics", tags: {"_dd.p.dm" => "-4"}, sample_rate: 0.5,
    )
  end

  # Sends fresh traces until one reaches the endpoint the exporter should
  # settle on, then closes the transport, which flushes any client stats.
  #
  # @return [Array] the trace request and every request the agent received
  def exchange(traces_factory, agent_v1:, v1_protocol:, client_drop_p0s: false)
    path = (agent_v1 && v1_protocol) ? V1CapturingAgent::V1_PATH : V1CapturingAgent::V04_PATH
    with_agent(v1: agent_v1, client_drop_p0s: client_drop_p0s) do |agent|
      request = with_transport(agent, v1_protocol: v1_protocol) do |transport|
        send_until(transport, agent, path) { traces_factory.call }
      end
      agent.drain_requests
      [request, agent.history]
    end
  end

  def send_v1(traces_factory)
    request, = exchange(traces_factory, agent_v1: true, v1_protocol: true)
    V1PayloadDecoder.decode(request.fetch(:body))
  end

  def send_v04(traces_factory, v1_protocol:)
    request, = exchange(traces_factory, agent_v1: false, v1_protocol: v1_protocol)
    MessagePack.unpack(request.fetch(:body))
  end

  describe "with the V1 protocol disabled" do
    it "builds v0.4 chunks and sends v0.4 even to an agent supporting V1" do
      with_agent(v1: true) do |agent|
        with_transport(agent, v1_protocol: false) do |transport|
          exporter = transport.instance_variable_get(:@exporter)
          expect(exporter).to receive(:_native_send_traces).at_least(:once).and_call_original
          expect(exporter).not_to receive(:_native_send_traces_v1)

          expect(transport.send_traces([rich_trace])).to all(be_ok)
          # Later sends prove the format does not switch once /info is known.
          expect(transport.send_traces([rich_trace])).to all(be_ok)

          expect(agent.read_request.fetch(:path)).to eq(V1CapturingAgent::V04_PATH)
          expect(agent.read_request.fetch(:path)).to eq(V1CapturingAgent::V04_PATH)
        end
      end
    end
  end

  describe "with the V1 protocol enabled and an agent supporting V1" do
    it "builds native V1 chunks and sends them to the V1 endpoint" do
      with_agent(v1: true) do |agent|
        with_transport(agent, v1_protocol: true) do |transport|
          exporter = transport.instance_variable_get(:@exporter)
          expect(exporter).to receive(:_native_send_traces_v1).at_least(:once).and_call_original
          expect(exporter).not_to receive(:_native_send_traces)

          request = send_until(transport, agent, V1CapturingAgent::V1_PATH) { [rich_trace] }
          expect(request.fetch(:headers)).to include("datadog-client-computed-top-level" => "true")
        end
      end
    end

    it "maps span fields, attributes, links, events and meta_struct" do
      payload = send_v1(-> { [rich_trace] })
      chunk = payload.fetch(:chunks).first

      expect(chunk).to include(trace_id: trace_id_128, priority: 2, origin: "synthetics", sampling_mechanism: 4)
      expect(chunk).not_to have_key(:attributes)

      child, root = chunk.fetch(:spans)
      expect(root).to include(
        name: "web.request", service: "svc", resource: "web.request", type: "web",
        span_id: 1, start: 1_700_000_000_123_456_789, duration: 250_000_000,
        env: "prod", version: "1.2.3", component: "rack", kind: 2,
      )
      expect(root).not_to have_key(:parent_id)
      expect(root).not_to have_key(:error)

      root_attributes = root.fetch(:attributes)
      expect(root_attributes).not_to include("env", "version", "component", "span.kind", "_dd.p.tid")
      expect(root_attributes).to include(
        "http.method" => "GET",
        "_dd.measured" => 1.0,
        "custom.ratio" => 0.5,
        # Trace-level decorations stay on the span the formatter picked.
        "_sampling_priority_v1" => 2.0,
        "_dd.origin" => "synthetics",
        "_dd.p.dm" => "-4",
        "_sample_rate" => 0.5,
        "_dd.top_level" => 1.0,
      )
      expect(root_attributes.fetch("_dd.measured")).to be_a(Float)
      expect(MessagePack.unpack(root_attributes.fetch("_dd.stack"))).to eq("frames" => [{"line" => 42}])
      expect(root_attributes.fetch("_dd.stack").encoding).to eq(Encoding::BINARY)

      expect(root.fetch(:links)).to eq([
        {trace_id: (7 << 64) | 8, span_id: 9, attributes: {"kind" => "follows"}, flags: 0x8000_0000},
        {trace_id: 10, span_id: 11},
      ])
      expect(root.fetch(:events)).to eq([{
        time_unix_nano: 1_700_000_000_500_000_000,
        name: "exception",
        attributes: {"message" => "boom", "count" => 3, "ratio" => 0.5, "handled" => false,
                     "lines" => [1, 2], "tags" => %w[a b]},
      }])

      expect(child).to include(name: "db.query", service: "db", span_id: 2, parent_id: 1, error: true,
        env: "prod", component: "pg", kind: 0)
      expect(child).not_to have_key(:version)
      expect(child.fetch(:attributes)).to include("span.kind" => "process", "db.system" => "postgresql")
      expect(child.fetch(:attributes)).not_to include("_sampling_priority_v1", "_dd.origin", "_dd.p.dm")
    end

    it "keeps 64-bit trace IDs and isolates the metadata of each trace" do
      payload = send_v1(lambda do
        [
          segment([span("a", id: 1, parent_id: 0, trace_id: 0x1111)], root_span_id: 1,
            sampling_priority: 1, tags: {"_dd.p.dm" => "-0"}),
          segment([span("b", id: 2, parent_id: 0, trace_id: 0x2222)], root_span_id: 2,
            sampling_priority: -1, origin: "rum", tags: {"_dd.p.dm" => "-3"}),
          segment([span("c", id: 3, parent_id: 0, trace_id: 0x3333)], root_span_id: 3,
            sampling_priority: 0),
          segment([span("d", id: 4, parent_id: 0, trace_id: 0x4444)], root_span_id: 4),
        ]
      end)

      chunks = payload.fetch(:chunks).map { |c| c.slice(:trace_id, :priority, :origin, :sampling_mechanism) }
      expect(chunks).to eq([
        {trace_id: 0x1111, priority: 1, sampling_mechanism: 0},
        {trace_id: 0x2222, priority: -1, origin: "rum", sampling_mechanism: 3},
        {trace_id: 0x3333, priority: 0},
        {trace_id: 0x4444},
      ])
    end

    it "reads chunk metadata from the remote-parented local root, not the first top-level span" do
      # The child changes service, so it is top-level too, but it does not
      # carry the trace decorations, and it comes first in the chunk.
      payload = send_v1(lambda do
        child = span("client", id: 2, parent_id: 1, trace_id: 0x55, service: "other", service_entry: true)
        root = span("server", id: 1, parent_id: 0x999, trace_id: 0x55, service_entry: true)
        [segment([child, root], root_span_id: 1, sampling_priority: 2, origin: "lambda",
          tags: {"_dd.p.dm" => "-8"})]
      end)

      chunk = payload.fetch(:chunks).first
      expect(chunk).to include(priority: 2, origin: "lambda", sampling_mechanism: 8)
      child, root = chunk.fetch(:spans)
      expect(child.fetch(:attributes)).to include("_dd.top_level" => 1.0)
      expect(child.fetch(:attributes)).not_to include("_sampling_priority_v1")
      expect(root.fetch(:attributes)).to include("_sampling_priority_v1" => 2.0)
    end

    it "reads chunk metadata from the last span of a partial flush, then from the root" do
      payload = send_v1(lambda do
        partial = segment(
          [span("child.a", id: 3, parent_id: 1, trace_id: 0x66, service: "other", service_entry: true),
            span("child.b", id: 2, parent_id: 1, trace_id: 0x66)],
          root_span_id: 1, sampling_priority: 1, tags: {"_dd.p.dm" => "-1"},
        )
        final = segment([span("root", id: 1, parent_id: 0, trace_id: 0x66)],
          root_span_id: 1, sampling_priority: 1, tags: {"_dd.p.dm" => "-1"})
        [partial, final]
      end)

      partial, final = payload.fetch(:chunks)
      expect(partial).to include(trace_id: 0x66, priority: 1, sampling_mechanism: 1)
      first, last = partial.fetch(:spans)
      expect(first.fetch(:attributes)).not_to include("_sampling_priority_v1", "_dd.tracing.transport")
      expect(last.fetch(:attributes)).to include("_sampling_priority_v1" => 1.0, "_dd.p.dm" => "-1")
      expect(last.fetch(:attributes)).not_to include("_dd.tracing.transport")

      expect(final).to include(trace_id: 0x66, priority: 1, sampling_mechanism: 1)
      expect(final.fetch(:spans).first.fetch(:attributes)).to include("_dd.tracing.transport" => "native")
    end

    it "rejects a chunk mixing spans of different traces without sending it" do
      with_agent(v1: true) do |agent|
        with_transport(agent, v1_protocol: true) do |transport|
          mixed = segment(
            [span("a", id: 1, parent_id: 0, trace_id: 0x1), span("b", id: 2, parent_id: 1, trace_id: 0x2)],
            root_span_id: 1,
          )

          responses = transport.send_traces([mixed])

          expect(responses).to match([be_a(Datadog::Tracing::Transport::Native::InternalErrorResponse)])
          expect(responses.first.error).to be_a(ArgumentError)
          expect(responses.first.error.message).to include("does not match the trace_id of its V1 trace chunk")
          expect(agent.drain_requests).to be_empty
          send_until(transport, agent, V1CapturingAgent::V1_PATH) { [rich_trace] }
        end
      end
    end
  end

  describe "with the V1 protocol enabled and an agent without V1" do
    it "builds native V1 chunks and downgrades them to v0.4" do
      with_agent(v1: false) do |agent|
        with_transport(agent, v1_protocol: true) do |transport|
          exporter = transport.instance_variable_get(:@exporter)
          expect(exporter).to receive(:_native_send_traces_v1).at_least(:once).and_call_original
          expect(exporter).not_to receive(:_native_send_traces)

          send_until(transport, agent, V1CapturingAgent::V04_PATH) { [rich_trace] }
        end
      end
    end

    # Both payloads are v0.4, so the only expected differences are the
    # documented normalizations listed below.
    it "sends the same v0.4 payload as the v0.4 path" do
      factory = lambda do
        [
          rich_trace,
          segment(
            [span("partial.a", id: 22, parent_id: 20, trace_id: 0x77, service: "other", service_entry: true),
              span("partial.b", id: 21, parent_id: 20, trace_id: 0x77)],
            root_span_id: 20, sampling_priority: 1, tags: {"_dd.p.dm" => "-1"},
          ),
        ]
      end

      v04 = send_v04(factory, v1_protocol: false)
      downgraded = send_v04(factory, v1_protocol: true)

      expect(normalize_v04(downgraded)).to eq(normalize_v04(v04))
    end

    it "keeps span events in the legacy format when the agent does not support native events" do
      allow(Datadog.configuration.tracing).to receive(:native_span_events).and_return(false)

      v04 = send_v04(-> { [rich_trace] }, v1_protocol: false)
      downgraded = send_v04(-> { [rich_trace] }, v1_protocol: true)

      root = downgraded.first.find { |s| s["span_id"] == 1 }
      expect(root).not_to have_key("span_events")
      expect(JSON.parse(root.fetch("meta").fetch("events"))).to eq(
        JSON.parse(v04.first.find { |s| s["span_id"] == 1 }.fetch("meta").fetch("events")),
      )
    end
  end

  # A trace flushed by a real tracer, so trace-level fields such as the
  # hostname come from the configuration like in production.
  def traced_segment(**tracer_options)
    traces = []
    writer = double("writer")
    allow(writer).to receive(:write) { |trace| traces << trace }
    tracer = Datadog::Tracing::Tracer.new(writer: writer, **tracer_options)
    tracer.trace("op") {}
    traces.fetch(0)
  end

  def v04_root_meta(payload)
    payload.first.find { |s| s["parent_id"].to_i.zero? }.fetch("meta")
  end

  describe "sampling priority" do
    # The first trace is kept by a custom sampler that never decides a
    # priority; the others carry an explicit one.
    let(:priority_traces) do
      lambda do
        explicit = [0, 1, 2, -1].each_with_index.map do |priority, i|
          segment([span("p#{i}", id: 10 + i, parent_id: 0, trace_id: 0x100 + i)],
            root_span_id: 10 + i, sampling_priority: priority)
        end
        [traced_segment(sampler: Datadog::Tracing::Sampling::AllSampler.new)] + explicit
      end
    end

    def v04_priorities(payload)
      payload.map do |chunk|
        chunk.map { |s| s.fetch("metrics", {})["_sampling_priority_v1"] }.compact.first&.to_f
      end
    end

    it "is left unset for traces a custom sampler keeps" do
      trace = traced_segment(sampler: Datadog::Tracing::Sampling::AllSampler.new)

      expect(trace.spans.map(&:name)).to eq(["op"])
      expect(trace.sampling_priority).to be_nil
    end

    it "keeps an unset priority absent on the v0.4 path" do
      expect(v04_priorities(send_v04(priority_traces, v1_protocol: false))).to eq([nil, 0.0, 1.0, 2.0, -1.0])
    end

    it "keeps an unset priority absent when V1 chunks are downgraded to v0.4" do
      expect(v04_priorities(send_v04(priority_traces, v1_protocol: true))).to eq([nil, 0.0, 1.0, 2.0, -1.0])
    end

    # In v0.4 the Agent reads a missing priority as "no decision". The V1
    # chunk priority is a plain int32, and the Agent decodes a missing one as
    # 0 (auto reject), so these traces are sampled differently once on V1.
    it "omits an unset priority from the V1 chunk, unlike an explicit zero" do
      chunks = send_v1(priority_traces).fetch(:chunks)

      expect(chunks.map { |c| c.fetch(:priority, :absent) }).to eq([:absent, 0, 1, 2, -1])
    end
  end

  describe "hostname and client stats" do
    {
      "hostname reporting disabled" => [false, nil],
      "hostname reporting enabled" => [true, nil],
      "a custom hostname" => [true, "custom-host"],
    }.each do |description, (report_hostname, custom_hostname)|
      context "with #{description}" do
        before do
          allow(Datadog.configuration.tracing).to receive(:report_hostname).and_return(report_hostname)
          allow(Datadog.configuration).to receive(:hostname).and_return(custom_hostname)
        end

        let(:expected_hostname) { custom_hostname || Datadog::Core::Environment::Socket.hostname if report_hostname }

        # The agent asks for client-computed stats, and closing the transport
        # flushes any stats the exporter computed.
        it "reports the same hostname on every path and sends the same client stats" do
          factory = -> { [traced_segment] }
          v04_request, v04_history = exchange(factory, agent_v1: false, v1_protocol: false, client_drop_p0s: true)
          v1_request, v1_history = exchange(factory, agent_v1: true, v1_protocol: true, client_drop_p0s: true)
          downgraded_request, downgraded_history =
            exchange(factory, agent_v1: false, v1_protocol: true, client_drop_p0s: true)

          v1 = V1PayloadDecoder.decode(v1_request.fetch(:body))
          v1_root = v1.fetch(:chunks).first.fetch(:spans).first
          expect(
            v04: v04_root_meta(MessagePack.unpack(v04_request.fetch(:body)))["_dd.hostname"],
            v1_payload: v1[:hostname],
            v1_span: v1_root.fetch(:attributes)["_dd.hostname"],
            downgraded: v04_root_meta(MessagePack.unpack(downgraded_request.fetch(:body)))["_dd.hostname"],
          ).to eq(v04: expected_hostname, v1_payload: expected_hostname, v1_span: expected_hostname,
            downgraded: expected_hostname)

          stats = [v04_history, v1_history, downgraded_history].map do |history|
            history.select { |r| r.fetch(:path) == V1CapturingAgent::STATS_PATH }.map { |r| r.fetch(:body) }
          end
          expect(stats).to eq([[], [], []])
        end
      end
    end
  end

  describe "span versions" do
    before { allow(Datadog.configuration).to receive(:version).and_return("1.2.3") }

    let(:versioned_trace) do
      lambda do
        root = span("web", id: 1, parent_id: 0, trace_id: 0x88, meta: {"version" => "1.2.3"})
        other = span("db", id: 2, parent_id: 1, trace_id: 0x88, service: "db")
        versioned = span("cache", id: 3, parent_id: 1, trace_id: 0x88, service: "cache", meta: {"version" => "7.0"})
        [segment([other, versioned, root], root_span_id: 1, sampling_priority: 1)]
      end
    end

    def v04_versions(payload)
      payload.first.map { |s| [s.fetch("service"), s.fetch("meta", {})["version"]] }.to_h
    end

    it "keeps each span's own version on the v0.4 path" do
      expect(v04_versions(send_v04(versioned_trace, v1_protocol: false)))
        .to eq("svc" => "1.2.3", "db" => nil, "cache" => "7.0")
    end

    it "keeps each span's own version in V1 chunks" do
      spans = send_v1(versioned_trace).fetch(:chunks).first.fetch(:spans)

      expect(spans.map { |s| [s.fetch(:service), s[:version]] }.to_h)
        .to eq("svc" => "1.2.3", "db" => nil, "cache" => "7.0")
    end

    it "keeps explicit span versions when V1 chunks are downgraded to v0.4" do
      versions = v04_versions(send_v04(versioned_trace, v1_protocol: true))

      expect(versions.slice("svc", "cache")).to eq("svc" => "1.2.3", "cache" => "7.0")
    end

    it "leaves spans of other services without a version when V1 chunks are downgraded to v0.4" do
      versions = v04_versions(send_v04(versioned_trace, v1_protocol: true))

      pending "libdatadog's V1 to v0.4 downgrade fills an unset span version from the payload app_version"
      expect(versions.fetch("db")).to be_nil
    end
  end

  # Normalizes what legitimately differs between two v0.4 encoders: map order,
  # integer vs float encoding of integral metrics, meta_struct blobs (compared
  # decoded), and a zero span link trace_id_high, which the agent decodes the
  # same as an omitted one.
  def normalize_v04(payload)
    payload.map do |chunk|
      chunk.map do |span|
        links = span["span_links"]&.map { |link| link.reject { |k, v| k == "trace_id_high" && v.zero? } }
        span.merge(
          "metrics" => span.fetch("metrics", {}).transform_values(&:to_f).sort.to_h,
          "meta" => span.fetch("meta", {}).sort.to_h,
          "meta_struct" => span.fetch("meta_struct", {}).transform_values { |v| MessagePack.unpack(v) },
        ).merge(links ? {"span_links" => links} : {}).sort.to_h
      end.sort_by { |span| span["span_id"] }
    end
  end
end

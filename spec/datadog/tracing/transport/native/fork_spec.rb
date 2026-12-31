# frozen_string_literal: true

require "datadog/tracing/transport/native"
require "datadog/tracing/span"
require "datadog/tracing/trace_segment"
require "datadog/core/utils/at_fork_monkey_patch"
require "socket"
require "json"
require "timeout"

# Integration tests for the native trace exporter's fork-safety and
# cooperative cancellation behaviour.
#
# The native transport speaks HTTP from Rust and bypasses WebMock, so these
# tests stand up real local TCP mock agents (forked processes, to avoid
# leaking Ruby acceptor threads into the parent) and exercise the full path:
#
#   Ruby Span -> C extension -> Rust pipeline -> HTTP -> mock agent
#
RSpec.describe "Native transport fork safety and cancellation" do
  before { skip_if_libdatadog_not_supported }

  before(:all) do
    skip "Fork not supported on this platform" unless ::Process.respond_to?(:fork)
  end

  # ---------------------------------------------------------------------------
  # Mock agents (run in forked processes; no Ruby threads leak into the parent)
  # ---------------------------------------------------------------------------

  # Accepts connections and answers every request with `200 OK` plus a small
  # JSON body shaped like the agent's `rate_by_service` response.
  class RespondingMockAgent # rubocop:disable Lint/ConstantDefinitionInBlock
    attr_reader :port

    def initialize
      server = TCPServer.new("127.0.0.1", 0)
      @port = server.addr[1]

      @pid = fork do
        body = '{"rate_by_service":{"service:,env:":1.0}}'
        response = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Content-Type: application/json\r\n\r\n#{body}"

        loop do
          client = begin
            server.accept
          rescue
            break
          end
          Thread.new(client) do |c|
            request_line = c.gets
            next c.close if request_line.nil?

            content_length = 0
            while (line = c.gets) && line != "\r\n"
              content_length = line.split(": ", 2).last.to_i if line.downcase.start_with?("content-length")
            end
            c.read(content_length) if content_length > 0

            c.print response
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
    end

    def stop
      NativeTransportForkIsolation.reap_process(@pid)
    end
  end

  # Accepts connections and holds them open WITHOUT ever responding, so any
  # in-flight send blocks waiting for the HTTP response. Each accepted
  # connection writes one byte to a pipe so the parent can observe that a
  # send actually reached the agent (is in-flight) before interrupting it.
  class SilentMockAgent # rubocop:disable Lint/ConstantDefinitionInBlock
    attr_reader :port

    def initialize
      @read_io, @write_io = IO.pipe
      server = TCPServer.new("127.0.0.1", 0)
      @port = server.addr[1]

      @pid = fork do
        @read_io.close
        held = [] # keep accepted sockets open (never respond)
        loop do
          client = begin
            server.accept
          rescue
            break
          end
          held << client
          begin
            @write_io.write("x")
          rescue
            nil
          end
        end
      end

      server.close
      @write_io.close
    end

    # Block until the agent has accepted at least one connection.
    def wait_for_connection(timeout: 5)
      ready = IO.select([@read_io], nil, nil, timeout)
      raise "Timed out waiting for the native send to reach the mock agent" unless ready

      @read_io.read(1)
    end

    def stop
      NativeTransportForkIsolation.reap_process(@pid)
      begin
        @read_io.close
      rescue
        nil
      end
    end
  end

  # Holds the first trace request until the parent explicitly releases it. This
  # gives the tests a deterministic in-flight send without timing sleeps.
  class BlockingMockAgent # rubocop:disable Lint/ConstantDefinitionInBlock
    attr_reader :port

    def initialize
      @request_read, @request_write = IO.pipe
      @release_read, @release_write = IO.pipe
      server = TCPServer.new("127.0.0.1", 0)
      @port = server.addr[1]

      @pid = fork do
        @request_read.close
        @release_write.close
        body = '{"rate_by_service":{"service:,env:":1.0}}'
        response = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Content-Type: application/json\r\n\r\n#{body}"
        blocked_trace = false

        loop do
          client = begin
            server.accept
          rescue
            break
          end
          Thread.new(client) do |c|
            request_line = c.gets
            next c.close if request_line.nil?

            content_length = 0
            while (line = c.gets) && line != "\r\n"
              content_length = line.split(": ", 2).last.to_i if line.downcase.start_with?("content-length")
            end
            c.read(content_length) if content_length > 0

            if !blocked_trace && request_line.include?("/v0.")
              blocked_trace = true
              @request_write.write("x")
              @release_read.read(1)
            end

            c.print response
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
      @request_write.close
      @release_read.close
    end

    # Block until the agent has received at least one request (send in-flight).
    def wait_for_connection(timeout: 5)
      ready = IO.select([@request_read], nil, nil, timeout)
      raise "Timed out waiting for the native send to reach the mock agent" unless ready

      @request_read.read(1)
    end

    def release
      @release_write.write("x")
    end

    def stop
      NativeTransportForkIsolation.reap_process(@pid)
      @request_read.close unless @request_read.closed?
      @release_write.close unless @release_write.closed?
    end
  end

  # ---------------------------------------------------------------------------
  # Shared helpers
  # ---------------------------------------------------------------------------

  # Save/restore the global AtForkMonkeyPatch registries.
  module AtForkRegistryHelpers # rubocop:disable Lint/ConstantDefinitionInBlock
    module_function

    def snapshot_and_clear
      registry = Datadog::Core::Utils::AtForkMonkeyPatch
      snapshot = registry.snapshot_at_fork_blocks
      registry.send(
        :replace_at_fork_blocks,
        {before: [].freeze, parent: [].freeze, child: [].freeze}.freeze,
      )
      snapshot
    end

    def restore(saved)
      Datadog::Core::Utils::AtForkMonkeyPatch.send(:replace_at_fork_blocks, saved)
    end
  end

  def build_trace(name: "fork.op")
    trace_id = rand(1 << 62)
    span = Datadog::Tracing::Span.new(
      name,
      service: "fork-svc",
      resource: name,
      type: "web",
      id: rand(1 << 62),
      parent_id: 0,
      trace_id: trace_id,
    )
    Datadog::Tracing::TraceSegment.new([span], id: trace_id, root_span_id: span.id)
  end

  def run_with_transport(example, fork_hooks: false, stop_agent_first: false)
    saved_at_fork = AtForkRegistryHelpers.snapshot_and_clear
    Datadog::Core::Utils::AtForkMonkeyPatch.apply! if fork_hooks

    @mock_agent = yield
    agent_settings = Struct.new(:url, :timeout_seconds).new("http://127.0.0.1:#{@mock_agent.port}", timeout_seconds)
    @transport = Datadog::Tracing::Transport::Native::Transport.new(
      agent_settings: agent_settings,
      logger: Logger.new(File::NULL),
    )

    example.run
  ensure
    begin
      @mock_agent&.stop if stop_agent_first
    ensure
      begin
        NativeTransportForkIsolation.dispose(@transport)
      ensure
        begin
          AtForkRegistryHelpers.restore(saved_at_fork)
        ensure
          @transport = nil
          begin
            GC.start
          ensure
            begin
              @mock_agent&.stop unless stop_agent_first
            ensure
              @mock_agent = nil
            end
          end
        end
      end
    end
  end

  let(:timeout_seconds) { 30 }

  # Waits until the thread parks on its blocking operation, then asserts it
  # stayed alive. A thread parked on a blocking operation reports its status
  # as "sleep".
  def wait_until_blocked(thread, timeout: 5)
    try_wait_until(seconds: timeout) { thread.status == "sleep" || !thread.alive? }
    expect(thread).to be_alive
  end

  # ===========================================================================
  # 1. Fork lifecycle
  # ===========================================================================
  describe "fork lifecycle" do
    around do |example|
      run_with_transport(example, fork_hooks: true) { RespondingMockAgent.new }
    end

    let(:transport) { @transport }
    let(:exporter) { transport.instance_variable_get(:@exporter) }

    [:_native_after_fork_in_parent, :_native_after_fork_in_child].each do |restore|
      it "resumes sends after a transient #{restore} failure" do
        skip "File descriptor limits are unavailable" unless defined?(::Process::RLIMIT_NOFILE)

        expect_in_fork do
          exporter._native_before_fork
          soft, hard = Process.getrlimit(:NOFILE)
          begin
            Process.setrlimit(:NOFILE, 0, hard)
            expect { exporter.public_send(restore) }.to raise_error(RuntimeError, /Failed to restore after fork/)
          ensure
            Process.setrlimit(:NOFILE, soft, hard)
          end

          expect(transport.send_traces([build_trace(name: "recovered.op")]).first).to be_ok
          exporter.public_send(restore)
          expect(transport.send_traces([build_trace(name: "restored.op")]).first).to be_ok
        end
      end
    end

    it "reports failed setup as unsent API errors rather than cancellation" do
      skip "File descriptor limits are unavailable" unless defined?(::Process::RLIMIT_NOFILE)

      expect_in_fork do
        exporter._native_before_fork
        spans = build_trace(name: "failed.setup").spans
        reports = []
        soft, hard = Process.getrlimit(:NOFILE)
        begin
          Process.setrlimit(:NOFILE, 0, hard)
          expect { exporter._native_after_fork_in_child }.to raise_error(RuntimeError, /Failed to restore after fork/)
          responses = exporter._native_send_traces([spans], false) { |report| reports << report }
          expect(responses.first).to be_internal_error
        ensure
          Process.setrlimit(:NOFILE, soft, hard)
        end
        expect(reports).to eq([{chunks_dropped_send_failure: 1, spans_dropped_api_error: 1, spans_enqueued_for_serialization: 1}])
        exporter._native_after_fork_in_child
      end
    end

    context "after resetting component fork hooks" do
      reset_at_fork_monkey_patch_for_components!

      it "can fork again and send from the grandchild" do
        expect_in_fork do
          expect_in_fork do
            expect(transport.send_traces([build_trace(name: "grandchild.op")]).first.ok?).to be(true)
          end
        end

        expect(transport.send_traces([build_trace(name: "parent.op")]).first.ok?).to be(true)
      end
    end

    it "can collect a closed exporter after forking without a parent GC" do
      gc_disabled = GC.disable
      retired = Datadog::Tracing::Transport::Native::Transport.new(
        agent_settings: Struct.new(:url, :timeout_seconds).new("http://127.0.0.1:#{@mock_agent.port}", timeout_seconds),
        logger: Logger.new(File::NULL),
      )
      retired.close
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        GC.enable
        GC.start
        writer.write("collected")
        writer.close
        exit! 0
      end
      writer.close

      expect(IO.select([reader], nil, nil, 5)).not_to be_nil
      expect(reader.read).to eq("collected")
    ensure
      GC.enable unless gc_disabled
      reader&.close unless reader&.closed?
      writer&.close unless writer&.closed?
      NativeTransportForkIsolation.reap_process(pid) if pid
      retired&.close
    end

    it "allows snapshotted fork hooks to finish after close" do
      hooks = Datadog::Core::Utils::AtForkMonkeyPatch.snapshot_at_fork_blocks
      transport.close

      [:before, :parent].each do |stage|
        expect {
          Datadog::Core::Utils::AtForkMonkeyPatch.run_at_fork_blocks(stage, snapshot: hooks)
        }.not_to raise_error
      end
    end

    it "sends successfully from both the parent and a forked child, and fires the parent-side hooks" do
      # Spy on the lifecycle hooks but keep their real behaviour, so we can
      # assert the registered :before/:parent stages fired in the parent
      # around the fork without breaking the runtime.
      allow(exporter).to receive(:_native_before_fork).and_call_original
      allow(exporter).to receive(:_native_after_fork_in_parent).and_call_original

      # Parent works before forking.
      expect(transport.send_traces([build_trace]).first.ok?).to be(true)

      read_io, write_io = IO.pipe
      pid = fork do
        read_io.close
        # The :child hook (_native_after_fork_in_child) has already run inside
        # `_fork`, rebuilding the runtime that the inherited copy left dead.
        result =
          begin
            response = transport.send_traces([build_trace(name: "child.op")]).first
            response.ok? ? "OK" : "NOT_OK:#{response.inspect}"
          rescue => e
            "RAISED:#{e.class}:#{e.message}"
          end
        write_io.write(result)
        write_io.close
        exit!(0)
      end
      write_io.close

      child_result =
        begin
          Timeout.timeout(15) { read_io.read }
        ensure
          read_io.close
        end
      _, status = Process.wait2(pid)

      expect(child_result).to eq("OK")
      expect(status.success?).to be(true)

      # The parent-side stages fired around the fork.
      expect(exporter).to have_received(:_native_before_fork).at_least(:once)
      expect(exporter).to have_received(:_native_after_fork_in_parent).at_least(:once)

      # Parent still works after the fork.
      expect(transport.send_traces([build_trace]).first.ok?).to be(true)
    end

    it "restores the parent and unlocks sends when fork fails" do
      hooks = transport.instance_variable_get(:@fork_hooks)
      saved_at_fork = AtForkRegistryHelpers.snapshot_and_clear
      Datadog::Core::Utils::AtForkMonkeyPatch.at_fork_blocks(**hooks)

      allow(exporter).to receive(:_native_before_fork).and_call_original
      allow(exporter).to receive(:_native_after_fork_in_parent).and_call_original
      allow(exporter).to receive(:_native_after_fork_in_child).and_call_original

      failing_process = Module.new do
        define_singleton_method(:_fork) { raise Errno::EAGAIN }
      end
      failing_process.singleton_class.prepend(
        Datadog::Core::Utils::AtForkMonkeyPatch::ProcessMonkeyPatch,
      )

      expect { failing_process._fork }.to raise_error(Errno::EAGAIN)
      expect(exporter).to have_received(:_native_before_fork).once
      expect(exporter).to have_received(:_native_after_fork_in_parent).once
      expect(exporter).to_not have_received(:_native_after_fork_in_child)
      expect(transport.send_traces([build_trace(name: "after-failed-fork.op")]).first.ok?).to be(true)
    ensure
      AtForkRegistryHelpers.restore(saved_at_fork) if saved_at_fork
    end

    it "keeps send observations local across a fork" do
      send_report = lambda do
        report = nil
        responses = exporter._native_send_traces([build_trace.spans], false) { |value| report = value }
        raise "native send failed" unless responses.first.ok?
        report
      end
      before_fork = send_report.call
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        writer.write(JSON.generate(send_report.call))
        writer.close
        transport.close
        exit! 0
      end
      writer.close
      child_report = Timeout.timeout(15) { JSON.parse(reader.read, symbolize_names: true) }
      status = Timeout.timeout(15) { Process.wait2(pid).last }
      pid = nil
      expect(status).to be_success

      [before_fork, child_report, send_report.call].each do |report|
        expect(report).to include(requests_count: 1, responses_count: 1, status_code: 200,
          chunks_sent: 1, spans_enqueued_for_serialization: 1)
        expect(report.fetch(:bytes_sent)).to be > 0
      end
    ensure
      reader&.close unless reader&.closed?
      writer&.close unless writer&.closed?
      NativeTransportForkIsolation.reap_process(pid)
    end

    it "restores the parent when a later global before-fork hook raises" do
      error = RuntimeError.new("later before-fork hook failed")
      fork_called = Queue.new
      Datadog::Core::Utils::AtForkMonkeyPatch.at_fork_blocks(
        before: proc { raise error },
        parent: proc {},
        child: proc {},
      )

      allow(exporter).to receive(:_native_before_fork).and_call_original
      allow(exporter).to receive(:_native_after_fork_in_parent).and_call_original

      process_module = Module.new do
        define_singleton_method(:_fork) do
          fork_called << true
          1234
        end
      end
      process_module.singleton_class.prepend(
        Datadog::Core::Utils::AtForkMonkeyPatch::ProcessMonkeyPatch,
      )

      expect { process_module._fork }.to raise_error(error)
      expect(fork_called).to be_empty
      expect(exporter).to have_received(:_native_before_fork).once
      expect(exporter).to have_received(:_native_after_fork_in_parent).once
      expect(transport.send_traces([build_trace(name: "after-before-failure.op")]).first.ok?).to be(true)
    end
  end

  # ===========================================================================
  # 2. Cooperative cancellation / interrupt propagation
  # ===========================================================================
  describe "configured request timeout" do
    let(:timeout_seconds) { 1 }

    around do |example|
      run_with_transport(example, stop_agent_first: true) { SilentMockAgent.new }
    end

    it "times out against an Agent that accepts connections without responding" do
      sender = Thread.new { @transport.send_traces([build_trace(name: "timeout.op")]) }
      @mock_agent.wait_for_connection

      # Allow all retry attempts and backoff, but not the native default of 3s per attempt.
      expect(sender.join(15)).to be(sender)
      expect(sender.value.first.internal_error?).to be(true)
    ensure
      sender&.kill
      sender&.join
    end
  end

  describe "cooperative cancellation" do
    around do |example|
      run_with_transport(example, stop_agent_first: true) { SilentMockAgent.new }
    end

    let(:transport) { @transport }
    let(:mock_agent) { @mock_agent }

    it "returns promptly when the sending thread is killed mid-flight, without masking the interrupt" do
      # A queue that only receives a value if `send_traces` *returns* (either a
      # success or an error response). If the kill is masked by an ordinary
      # response, this queue ends up non-empty.
      returned = Queue.new

      sender = Thread.new do
        Thread.current.report_on_exception = false
        response = transport.send_traces([build_trace(name: "blocking.op")])
        # Only reached if the blocking send returned instead of being killed.
        returned.push(response)
      end

      # Wait until the send has actually reached the agent and is blocked
      # waiting for a response that never comes.
      mock_agent.wait_for_connection(timeout: 10)
      wait_until_blocked(sender)

      kill_started = Datadog::Core::Utils::Time.get_time
      sender.kill

      # The cooperative cancellation token must abort the in-flight request so
      # the thread terminates promptly instead of hanging until a timeout.
      joined = sender.join(10)
      elapsed = Datadog::Core::Utils::Time.get_time - kill_started

      expect(joined).to_not be_nil, "sending thread did not terminate promptly after kill (it hung)"
      expect(sender.alive?).to be(false)
      expect(elapsed).to be < 5

      # The interrupt must propagate: the killed send must NOT have returned a
      # normal/error response that swallows the kill.
      expect(returned).to be_empty,
        "expected the killed send to propagate the interrupt, but it returned: #{returned.pop unless returned.empty?}"
    end
  end

  # ===========================================================================
  # 3. Fork while a send is in-flight
  # ===========================================================================
  #
  # A libdatadog Rust send must not be interrupted by `fork()`: the native send
  # releases the GVL, and `_native_before_fork` tears down/replaces the runtime,
  # so forking mid-send would leave the child with a half-completed send and
  # Rust-internal locks (deadlock/crash). The transport guards this with a
  # per-transport mutex held across the fork: the `:before` hook pauses the
  # shared runtime, then blocks until any in-flight send drains.
  describe "fork while a send is in-flight" do
    around do |example|
      run_with_transport(example, fork_hooks: true) { BlockingMockAgent.new }
    end

    let(:transport) { @transport }
    let(:mock_agent) { @mock_agent }

    it "cancels the in-flight send before the fork, and both processes can send afterwards" do
      exporter = transport.instance_variable_get(:@exporter)
      fork_prepared = Queue.new

      allow(exporter).to receive(:_native_before_fork).and_wrap_original do |method|
        result = method.call
        fork_prepared << true
        result
      end

      send_drained = Queue.new
      allow(exporter).to receive(:_native_send_traces).and_wrap_original do |method, chunks, native_events_supported|
        result = method.call(chunks, native_events_supported)
        send_drained << true
        result
      end

      # The background send's result, pushed only when send_traces returns.
      sender_result = Queue.new

      sender = Thread.new do
        Thread.current.report_on_exception = false
        sender_result.push(transport.send_traces([build_trace(name: "inflight.op")]))
      end

      # Wait until the send has actually reached the agent (is in-flight). The
      # agent does not reply until explicitly released below.
      mock_agent.wait_for_connection(timeout: 10)

      # Fork through the real AtForkMonkeyPatch path so the transport's
      # :before/:parent/:child hooks run. The active send must relinquish the
      # exporter before either process resumes it.
      releaser = Thread.new do
        Timeout.timeout(15) { fork_prepared.pop }
        raise "send did not cancel" unless sender.join(5)
        mock_agent.release
      end
      read_io, write_io = IO.pipe
      pid = Timeout.timeout(15) do
        fork do
          read_io.close
          result =
            begin
              response = transport.send_traces([build_trace(name: "child.op")]).first
              response.ok? ? "OK" : "NOT_OK:#{response.inspect}"
            rescue => e
              "RAISED:#{e.class}:#{e.message}"
            end
          write_io.write(result)
          write_io.close
          exit!(0)
        end
      end
      write_io.close

      expect(send_drained).to_not be_empty,
        "expected the in-flight send to have drained before the fork proceeded"

      expect(releaser.join(5)).to be(releaser)

      child_result =
        begin
          Timeout.timeout(15) { read_io.read }
        ensure
          read_io.close
        end
      _, status = Process.wait2(pid)

      # No deadlock/crash/SIGSEGV: the child sent successfully and exited 0.
      expect(child_result).to eq("OK")
      expect(status.success?).to be(true)

      parent_responses = Timeout.timeout(15) { sender_result.pop }
      expect(parent_responses.first).to be_internal_error
      expect(sender.join(10)).to_not be_nil

      # The parent transport still works after the fork.
      expect(transport.send_traces([build_trace(name: "after.op")]).first.ok?).to be(true)
    ensure
      begin
        mock_agent.release
      rescue IOError, Errno::EPIPE
        nil
      end
      releaser&.join(5)
    end

    it "serializes close with an in-flight send and fork in both processes" do
      sender_result = Queue.new
      fork_result = Queue.new
      close_started = Queue.new
      release_close = Queue.new
      exporter = transport.instance_variable_get(:@exporter)
      allow(exporter).to receive(:_native_cancel_pending).and_wrap_original do |method|
        result = method.call
        close_started << true
        release_close.pop
        result
      end

      sender = Thread.new do
        sender_result << transport.send_traces([build_trace(name: "inflight-close.op")])
      end
      mock_agent.wait_for_connection(timeout: 10)

      closer = Thread.new do
        transport.close
      end
      Timeout.timeout(5) { close_started.pop }
      wait_until_blocked(closer)

      # Start the fork while close holds the lifecycle lock. The fork keeps
      # its callback snapshot even if close deregisters the global hooks first.
      fork_snapshotted = Queue.new
      allow(Datadog::Core::Utils::AtForkMonkeyPatch).to receive(:snapshot_at_fork_blocks).and_wrap_original do |method|
        result = method.call
        fork_snapshotted << true
        result
      end
      read_io, write_io = IO.pipe
      forker = Thread.new do
        pid = fork do
          read_io.close
          response = transport.send_traces([build_trace(name: "child-after-close-race.op")]).first
          result = if response.ok?
            "OK"
          elsif response.internal_error?
            "CLOSED"
          else
            "NOT_OK:#{response.inspect}"
          end
          write_io.write(result)
          write_io.close
          exit!(0)
        end
        fork_result << pid
      end

      Timeout.timeout(5) { fork_snapshotted.pop }

      expect(sender.join(5)).to be(sender)
      mock_agent.release
      release_close << true
      expect(forker.join(10)).to be(forker)
      expect(closer.join(10)).to be(closer)
      write_io.close

      child_result = Timeout.timeout(15) { read_io.read }
      read_io.close
      _, status = Process.wait2(Timeout.timeout(5) { fork_result.pop })

      expect(Timeout.timeout(5) { sender_result.pop }.first).to be_internal_error
      expect(child_result).to match(/\A(?:OK|CLOSED)\z/)
      expect(status.success?).to be(true)
      expect(transport.send_traces([build_trace(name: "parent-after-close.op")]).first).to be_internal_error
    ensure
      begin
        mock_agent.release
      rescue IOError, Errno::EPIPE
        nil
      end
      sender&.join(5)
      release_close << true if release_close
      forker&.join(5)
      closer&.join(5)
      read_io&.close unless read_io&.closed?
      write_io&.close unless write_io&.closed?
    end
  end
end

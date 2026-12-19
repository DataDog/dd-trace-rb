require "spec_helper"
require "datadog/profiling/spec_helper"
require "datadog/core/crashtracking/component"

require "webrick"
require "fiddle"

RSpec.describe Datadog::Core::Crashtracking::Component do
  let(:logger) { Logger.new($stdout) }

  before { skip_if_libdatadog_not_supported }

  describe ".build" do
    let(:settings) { Datadog::Core::Configuration::Settings.new }
    let(:agent_settings) do
      instance_double(Datadog::Core::Configuration::AgentSettings)
    end
    let(:tags) { {"tag1" => "value1"} }
    let(:agent_base_url) { "agent_base_url" }
    let(:ld_library_path) { "ld_library_path" }
    let(:path_to_crashtracking_receiver_binary) { "path_to_crashtracking_receiver_binary" }

    context "when all required parameters are provided" do
      it "creates a new instance of Component and starts it" do
        expect(Datadog::Core::Crashtracking::TagBuilder).to receive(:call).with(settings)
          .and_return(tags)
        expect(agent_settings).to receive(:url).and_return(agent_base_url)
        expect(::Libdatadog).to receive(:ld_library_path)
          .and_return(ld_library_path)
        expect(::Libdatadog).to receive(:path_to_crashtracking_receiver_binary)
          .and_return(path_to_crashtracking_receiver_binary)
        expect(logger).to_not receive(:warn)

        component = instance_double(described_class)
        expect(described_class).to receive(:new).with(
          tags: tags,
          agent_base_url: agent_base_url,
          ld_library_path: ld_library_path,
          path_to_crashtracking_receiver_binary: path_to_crashtracking_receiver_binary,
          logger: logger,
        ).and_return(component)

        expect(component).to receive(:start)

        described_class.build(settings, agent_settings, logger: logger)
      end
    end

    context "when missing `ld_library_path`" do
      let(:ld_library_path) { nil }

      it "returns nil" do
        expect(Datadog::Core::Crashtracking::TagBuilder).to receive(:call).with(settings)
          .and_return(tags)
        expect(agent_settings).to receive(:url).and_return(agent_base_url)
        expect(::Libdatadog).to receive(:ld_library_path)
          .and_return(ld_library_path)
        expect(::Libdatadog).to receive(:path_to_crashtracking_receiver_binary)
          .and_return(path_to_crashtracking_receiver_binary)
        expect(logger).to receive(:warn).with(/cannot enable crash tracking/)

        expect(described_class.build(settings, agent_settings, logger: logger)).to be_nil
      end
    end

    context "when missing `path_to_crashtracking_receiver_binary`" do
      let(:path_to_crashtracking_receiver_binary) { nil }

      it "returns nil" do
        expect(Datadog::Core::Crashtracking::TagBuilder).to receive(:call).with(settings)
          .and_return(tags)
        expect(agent_settings).to receive(:url).and_return(agent_base_url)
        expect(::Libdatadog).to receive(:ld_library_path)
          .and_return(ld_library_path)
        expect(::Libdatadog).to receive(:path_to_crashtracking_receiver_binary)
          .and_return(path_to_crashtracking_receiver_binary)
        expect(logger).to receive(:warn).with(/cannot enable crash tracking/)

        expect(described_class.build(settings, agent_settings, logger: logger)).to be_nil
      end
    end

    context "when agent_base_url is invalid (e.g. hostname is an IPv6 address)" do
      let(:agent_base_url) { "http://1234:1234::1/" }

      it "returns an instance of Component that failed to start" do
        expect(Datadog::Core::Crashtracking::TagBuilder).to receive(:call).with(settings)
          .and_return(tags)
        expect(agent_settings).to receive(:url).and_return(agent_base_url)
        expect(::Libdatadog).to receive(:ld_library_path)
          .and_return(ld_library_path)
        expect(::Libdatadog).to receive(:path_to_crashtracking_receiver_binary)
          .and_return(path_to_crashtracking_receiver_binary)

        # Diagnostics is only provided via the error report to logger,
        # there is no indication in the object state that it failed to start.
        expect(logger).to receive(:error).with(/Failed to start crash tracking/)

        expect(described_class.build(settings, agent_settings, logger: logger)).to be_a(described_class)
      end
    end
  end

  describe ".report_unhandled_exception" do
    let(:crashtracker) { instance_double(described_class) }

    before do
      allow(Datadog).to receive(:components).and_return(double(crashtracker: crashtracker))
    end

    it "reports a StandardError exception" do
      exception = StandardError.new("test")
      expect(crashtracker).to receive(:report_unhandled_exception).with(exception)
      described_class.report_unhandled_exception(exception)
    end

    it "does not report SystemExit" do
      expect(crashtracker).to_not receive(:report_unhandled_exception)
      described_class.report_unhandled_exception(SystemExit.new)
    end

    it "does not report NoMemoryError" do
      expect(crashtracker).to_not receive(:report_unhandled_exception)
      described_class.report_unhandled_exception(NoMemoryError.new)
    end

    it "does not report SystemStackError" do
      expect(crashtracker).to_not receive(:report_unhandled_exception)
      described_class.report_unhandled_exception(SystemStackError.new)
    end

    it "does not report SignalException" do
      expect(crashtracker).to_not receive(:report_unhandled_exception)
      described_class.report_unhandled_exception(SignalException.new("TERM"))
    end

    it "does not report Interrupt (subclass of SignalException)" do
      expect(crashtracker).to_not receive(:report_unhandled_exception)
      described_class.report_unhandled_exception(Interrupt.new)
    end

    it "does not report when exception is nil" do
      expect(crashtracker).to_not receive(:report_unhandled_exception)
      described_class.report_unhandled_exception(nil)
    end
  end

  context "instance methods" do
    shared_context "HTTP server" do
      http_server do |http_server|
        http_server.mount_proc("/", &server_proc)
      end
      let(:hostname) { "127.0.0.1" }
      let(:server_proc) do
        proc do |req, res|
          messages << req.tap { req.body } # read body, store message before socket closes.
          res.body = "{}"
        end
      end
      let(:messages) { [] }
    end

    describe "#start" do
      it "loads the profiling native extension, which registers the signal filter" do
        crashtracker = build_crashtracker(logger: logger)

        expect(Datadog::Profiling).to receive(:unsupported_reason)
        expect(described_class).to receive(:_native_start_or_update_on_fork)

        crashtracker.start
      end

      context "when _native_start_or_update_on_fork raises an exception" do
        it "logs the exception" do
          crashtracker = build_crashtracker(logger: logger)

          expect(described_class).to receive(:_native_start_or_update_on_fork) { raise "Test failure" }
          expect(logger).to receive(:error).with(/Failed to start crash tracking: RuntimeError: Test failure/)

          crashtracker.start
        end
      end
    end

    describe "#stop" do
      context "when _native_stop_crashtracker raises an exception" do
        it "logs the exception" do
          crashtracker = build_crashtracker(logger: logger)

          expect(described_class).to receive(:_native_stop) { raise "Test failure" }
          expect(logger).to receive(:error).with(/Failed to stop crash tracking: RuntimeError: Test failure/)

          crashtracker.stop
        end
      end
    end

    describe "#report_unhandled_exception", :memcheck_valgrind_skip do
      include_context "HTTP server"

      let(:agent_base_url) { "http://#{hostname}:#{http_server_port}" }

      def method_that_raises
        raise StandardError, "Test unhandled exception with backtrace"
      end

      it "reports the unhandled exception" do
        crashtracker = build_crashtracker(agent_base_url: agent_base_url, logger: logger)
        crashtracker.start
        exception =
          begin
            method_that_raises
          rescue => e
            e
          end

        crashtracker.report_unhandled_exception(exception)

        # Crashtracker sends both errors in take messages (flat, with :error key)
        # and telemetry messages (with :payload.logs wrapping a JSON string). Wait for all 4.
        try_wait_until { messages.length == 4 }

        parsed_messages = messages.map { |msg| JSON.parse(msg.body.to_s, symbolize_names: true) }

        # Errors intake messages: flat objects with an :error key
        errors_intake = parsed_messages.select { |msg| msg.key?(:error) }
        crash_ping_intake = errors_intake.find { |msg| msg.dig(:error, :is_crash) == false }
        expect(crash_ping_intake).to_not be_nil
        expect(crash_ping_intake[:ddtags]).to include("is_crash_ping:true")

        # Telemetry messages: wrapped in payload.logs, message field is a JSON string
        telemetry = parsed_messages.select { |msg| msg.key?(:payload) }
          .flat_map { |msg| msg.fetch(:payload).fetch(:logs) }
        crash_report_log = telemetry.find { |log| log[:is_crash] == true }
        expect(crash_report_log).to_not be_nil

        crash_report = JSON.parse(crash_report_log.fetch(:message), symbolize_names: true)

        # Verify metadata
        expect(crash_report[:metadata]).to include(
          library_name: "dd-trace-rb",
          library_version: Datadog::VERSION::STRING,
          family: "ruby",
          tags: ["tag1:value1", "tag2:value2", "language:ruby-testing-123", "service:ruby-testing-123"],
        )

        # Verify error kind is unhandled exception
        expect(crash_report[:error][:kind]).to eq("UnhandledException")

        # Verify exception message
        expect(crash_report[:error][:message]).to eq(
          "Process was terminated due to an unhandled exception of type 'StandardError'. Message: Test unhandled exception with backtrace",
        )

        # Verify stack trace is present and complete
        stack_frames = crash_report[:error][:stack][:frames]
        expect(stack_frames).to be_an(Array)
        expect(stack_frames.length).to be > 0
        expect(crash_report[:error][:stack][:incomplete]).to be false

        # Verify that the stack frames match the exception backtrace
        exception_backtrace = exception.backtrace_locations
        (0..stack_frames.length - 1).each do |i|
          expect(stack_frames[i][:function]).to eq(exception_backtrace[i].label)
          expect(stack_frames[i][:file]).to eq(exception_backtrace[i].path)
          expect(stack_frames[i][:line]).to eq(exception_backtrace[i].lineno)
        end
      end
    end

    describe "#update_on_fork" do
      before { allow(logger).to receive(:debug) }

      context "when _native_stop_crashtracker raises an exception" do
        it "logs the exception" do
          crashtracker = build_crashtracker(logger: logger)

          expect(described_class).to receive(:_native_start_or_update_on_fork) { raise "Test failure" }
          expect(logger).to receive(:error).with(/Failed to update_on_fork crash tracking: RuntimeError: Test failure/)

          crashtracker.update_on_fork
        end
      end

      it "updates the crash tracker" do
        expect(described_class).to receive(:_native_start_or_update_on_fork).with(
          hash_including(action: :update_on_fork),
        )

        crashtracker = build_crashtracker(logger: logger)

        crashtracker.update_on_fork
      end

      it "refreshes the latest settings" do
        allow(Datadog).to receive(:configuration).and_return(:latest_settings)
        allow(Datadog::Core::Crashtracking::TagBuilder).to receive(:call).with(:latest_settings).and_return([:latest_tags])

        expect(described_class).to receive(:_native_start_or_update_on_fork).with(
          hash_including(tags_as_array: [:latest_tags]),
        )

        crashtracker = build_crashtracker(logger: logger)

        crashtracker.update_on_fork
      end
    end

    context "integration testing", :memcheck_valgrind_skip do
      include_context "HTTP server"

      let(:agent_base_url) { "http://#{hostname}:#{http_server_port}" }
      let(:fork_expectations) do
        proc do |status:, stdout:, stderr:|
          expect(status.termsig).to_not be_nil
          expect(Signal.signame(status.termsig)).to eq("SEGV").or eq("ABRT")
          expect(stderr).to include("pointer being freed was not allocated")
            .or include("Segmentation fault").or include("[BUG] Segmentation fault").or include("[BUG] Aborted")
        end
      end

      # Find crash report by content (is_crash: true), not by position in messages array.
      # The receiver binary sends the crash report asynchronously after the forked process
      # dies, so message ordering is not guaranteed.
      let(:parsed_messages) do
        messages.map { |msg| JSON.parse(msg.body.to_s, symbolize_names: true) }
      end
      let(:crash_report_request) do
        parsed_messages.find { |msg| msg.dig(:payload, :logs, 0, :is_crash) == true }
      end
      let(:crash_report) { crash_report_request.fetch(:payload).fetch(:logs).first }
      let(:crash_report_message) { JSON.parse(crash_report.fetch(:message), symbolize_names: true) }
      let(:crash_report_experimental) { crash_report_message.fetch(:experimental) }
      let(:stack_trace) { crash_report_message.fetch(:error).fetch(:stack).fetch(:frames) }

      # NOTE: If any of these tests seem flaky, the `upload_timeout_seconds` may need to be raised (or otherwise
      # we need to tweak libdatadog to not need such high timeouts).

      [
        [:fiddle, "rb_fiddle_free", proc { Fiddle.free(42) }],
        [:signal, "rb_f_kill", proc { Process.kill("SEGV", Process.pid) }],
      ].each do |trigger_name, function, trigger|
        it "reports crashes via http when app crashes with #{trigger_name}" do
          skip("Fiddle.free(42) doesn't always crash Ruby on macOS") if trigger_name == :fiddle && PlatformHelpers.mac?

          expect_in_fork(fork_expectations: fork_expectations, timeout_seconds: 15) do
            crash_tracker = build_crashtracker(agent_base_url: agent_base_url)
            crash_tracker.start
            trigger.call
          end
          expect(stack_trace.size).to be > 10

          # On Mac, fiddle triggers SIGABRT instead of SIGSEGV
          expect(crash_report[:tags]).to include("si_signo:6").or include("si_signo:11")

          # On macOS, /proc/self/maps is not available so function names cannot be resolved out of process
          if !PlatformHelpers.mac?
            expect(stack_trace).to match(array_including(hash_including(function: function)))
          end

          expect(crash_report_message[:metadata]).to include(
            library_name: "dd-trace-rb",
            library_version: Datadog::VERSION::STRING,
            family: "ruby",
            tags: ["tag1:value1", "tag2:value2", "language:ruby-testing-123", "service:ruby-testing-123"],
          )

          expect(crash_report_message[:os_info]).to_not be_empty
          expect(crash_report_request.fetch(:application)).to include(
            service_name: "ruby-testing-123",
            language_name: "ruby-testing-123",
          )
        end
      end

      # The signal filter mirrors Ruby's stack overflow checks for x86_64 and aarch64 Linux
      context "when Ruby recovers from a native stack overflow",
        if: PlatformHelpers.linux? && ["x86_64", "aarch64"].include?(RbConfig::CONFIG["host_cpu"]) do
        # The signal filter is part of the profiling native extension
        before { skip_if_profiling_not_supported }

        it "does not report it and stays armed for a later crash" do
          expect_in_fork(fork_expectations: fork_expectations, timeout_seconds: 15) do
            crash_tracker = build_crashtracker(agent_base_url: agent_base_url)
            crash_tracker.start

            # Ruby's SIGSEGV handler turns these into a SystemStackError
            expect { described_class._native_overflow_native_stack_for_testing }.to raise_error(SystemStackError)
            # In a new thread, which has not used any Fiber
            overflow_in_thread = Thread.new do
              Thread.current.report_on_exception = false
              described_class._native_overflow_native_stack_for_testing
            end
            expect { overflow_in_thread.join }.to raise_error(SystemStackError)

            Process.kill("SEGV", Process.pid)
          end

          crash_reports = parsed_messages.select { |msg| msg.dig(:payload, :logs, 0, :is_crash) == true }
          expect(crash_reports.size).to eq(1)
          # Without the filter, the only crash report is for the stack overflow
          expect(stack_trace).to match(array_including(hash_including(function: "rb_f_kill")))
        end
      end

      context "Ruby unhandled exception crash reporting", if: !PlatformHelpers.mac? do
        let(:ruby_crash_expectations) do
          proc do |status:, stdout:, stderr:|
            # ruby exceptions should exit with status 1, not signal termination
            expect(status.exitstatus).to eq(1)
          end
        end

        it "gets triggered by at_exit hook, which reports the exception via http" do
          expect_in_fork(fork_expectations: ruby_crash_expectations, timeout_seconds: 15) do
            # Configure Datadog so the at_exit hook can find the crashtracker
            Datadog.configure do |c|
              c.agent.host = "127.0.0.1"
              c.agent.port = http_server_port
            end
            raise StandardError, "Test Ruby unhandled exception"
          end

          paths = messages.select { |message| message.request_method == "POST" }.map(&:path)
          expect(paths.count("/evp_proxy/v4/api/v2/errorsintake")).to eq(2)
          expect(paths.count("/telemetry/proxy/api/v2/apmtelemetry")).to eq(2)
        end
      end

      it "picks up the latest settings when reporting a crash" do
        expect_in_fork(fork_expectations: fork_expectations, timeout_seconds: 15) do
          expect(logger).to_not receive(:error)

          crash_tracker = build_crashtracker(agent_base_url: "http://example.com:6006", logger: logger)
          crash_tracker.start
          crash_tracker.stop

          crash_tracker = build_crashtracker(
            agent_base_url: agent_base_url,
            tags: {"latest_settings" => "included"},
            logger: logger,
          )
          crash_tracker.start

          Process.kill("SEGV", Process.pid)
        end

        expect(crash_report_message[:metadata]).to include(
          library_name: "dd-trace-rb",
          library_version: Datadog::VERSION::STRING,
          family: "ruby",
          tags: ["latest_settings:included"],
        )
      end

      context "via unix domain socket" do
        define_http_server_uds do |http_server|
          http_server.mount_proc("/", &server_proc)
        end

        it "reports crashes via uds when app crashes with fiddle" do
          expect_in_fork(fork_expectations: fork_expectations, timeout_seconds: 15) do
            crash_tracker = build_crashtracker(agent_base_url: uds_agent_base_url)
            crash_tracker.start

            Process.kill("SEGV", Process.pid)
          end

          expect(stack_trace).to_not be_empty

          expect(crash_report[:tags]).to include("si_signo:6").or include("si_signo:11")

          expect(crash_report_message[:metadata]).to_not be_empty
          expect(crash_report_message[:os_info]).to_not be_empty
        end
      end

      context "when forked" do
        # This tests that the callback registered with `AtForkMonkeyPatch`
        # does not contain a stale instance of the crashtracker component.

        reset_at_fork_monkey_patch_for_components!

        # Avoid triggering warnings from the agent settings resolver when these are set in the testing environment
        with_env "DD_AGENT_HOST" => nil, "DD_TRACE_AGENT_PORT" => nil

        after do
          Datadog.configuration.reset!
        end

        it "ensures the latest configuration applied" do
          allow(described_class).to receive(:_native_start_or_update_on_fork)

          # `Datadog.configure` to trigger crashtracking component reinstantiation,
          #  a callback is first registered with `AtForkMonkeyPatch`,
          #  but not with the second `Datadog.configure` invokation.
          Datadog.configure do |c|
            c.agent.host = "example.com"
          end

          Datadog.configure do |c|
            c.agent.host = "google.com"
            c.agent.port = 12345
          end

          expect_in_fork do
            expect(described_class).to have_received(:_native_start_or_update_on_fork).with(
              hash_including(
                action: :update_on_fork,
                agent_base_url: "http://google.com:12345/",
              ),
            )
          end
        end
      end

      # Runtime stacks capture only works when profiling is enabled, which is not supported on macOS
      describe "Ruby and C method runtime stack capture" do
        before do
          if PlatformHelpers.mac?
            skip "Ruby stack capture is only support on Linux at the moment. We need some fixes in crashtracking_runtime_stacks.c to support macOS."
          end
        end
        let(:runtime_stack) {
          crash_report_experimental[:runtime_stack]
        }

        it "captures both Ruby and C method frames in mixed stacks" do
          expect_in_fork(fork_expectations: fork_expectations, timeout_seconds: 15) do
            crash_stack_helper_class = Class.new do
              def top_level_ruby_method
                ruby_method_with_c_calls
              end

              def ruby_method_with_c_calls
                "hello world".gsub("world") do |_match|
                  {a: 1, b: 2}.each do |_key, _value|
                    Fiddle.free(42)
                  end
                end
              end
            end

            crash_tracker = build_crashtracker(agent_base_url: agent_base_url)
            crash_tracker.start

            crash_stack_helper_class.new.top_level_ruby_method
          end

          expect(runtime_stack).to be_a(Hash)
          frames = runtime_stack[:frames]

          # Check that the crashing function is captured
          expect(frames).to include(
            hash_including(
              function: "free",
            ),
          )

          # Sanity check some frames
          expect(frames).to include(
            hash_including(
              function: "ruby_method_with_c_calls",
            ),
          )

          expect(frames).to include(
            hash_including(
              function: "top_level_ruby_method",
            ),
          )

          expect(frames).to include(
            hash_including(
              function: "each",
            ),
          )

          expect(frames).to include(
            hash_including(
              function: "gsub",
            ),
          )
        end
      end

      describe "OTel thread context capture" do
        before do
          skip "OTel thread context capture is only supported on Linux" if PlatformHelpers.mac?

          should_skip = case File.read("/proc/sys/kernel/yama/ptrace_scope").strip
          when "2"
            cap_eff = File.read("/proc/self/status")[/^CapEff:\s*([[:xdigit:]]+)$/, 1]
            cap_sys_ptrace_bit = 19
            cap_eff && cap_eff.hex[cap_sys_ptrace_bit].zero?
          when "3"
            true
          end

          if should_skip
            skip(
              "OTel thread context capture requires ptrace access. Run this spec with " \
              "ptrace_scope set to 0 or 1, or with CAP_SYS_PTRACE at ptrace_scope 2.",
            )
          end
        rescue Errno::ENOENT, Errno::EACCES
          # Unclear if we can run the spec, let's try it!
        end

        let(:otel_thread_contexts) {
          crash_report_experimental[:otel_thread_contexts]
        }

        it "captures thread context when otel thread context is active" do
          known_trace_id = 0xaabbccdd00112233aabbccdd00112233
          expected_trace_id_hex = "aabbccdd00112233aabbccdd00112233"

          # continue_from: sets the trace_id, but the span created by .trace gets a new span_id
          trace_digest = Datadog::Tracing::TraceDigest.new(
            trace_id: known_trace_id,
            span_id: 0xdeadbeef12345678,
          )

          expect_in_fork(fork_expectations: fork_expectations, timeout_seconds: 15) do
            require "datadog/tracing/otel_thread_context"

            Datadog.configure do |c|
              c.tracing.otel_thread_context_enabled = true
            end

            crash_tracker = build_crashtracker(
              agent_base_url: agent_base_url,
            )
            crash_tracker.start

            Datadog::Tracing.trace("crash.test", continue_from: trace_digest) do
              Process.kill("SEGV", Process.pid)
            end
          end

          expect(otel_thread_contexts).to be_a(Array)
          expect(otel_thread_contexts).to_not be_empty

          crashing_thread_ctx = otel_thread_contexts.first
          expect(crashing_thread_ctx[:trace_id]).to eq(expected_trace_id_hex)
          expect(crashing_thread_ctx[:span_id]).to be_a(String)
          expect(crashing_thread_ctx[:span_id]).to_not eq("0" * 16)
        end
      end
    end
  end

  def build_crashtracker(**options)
    testing_string = "ruby-testing-123"
    described_class.new(
      agent_base_url: options[:agent_base_url] || "http://localhost:6006",
      tags: options[:tags] ||
        {"tag1" => "value1", "tag2" => "value2", "language" => testing_string, "service" => testing_string},
      path_to_crashtracking_receiver_binary: Libdatadog.path_to_crashtracking_receiver_binary,
      ld_library_path: Libdatadog.ld_library_path,
      logger: options[:logger] || Logger.new($stdout),
    )
  end

  def tear_down!
    described_class._native_stop
  end
end

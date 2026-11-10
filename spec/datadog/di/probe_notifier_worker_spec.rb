require "datadog/di/spec_helper"
require "datadog/di/probe_notifier_worker"
require "datadog/di/metric_emitter"
require "datadog/di/probe"
require "datadog/statsd"
require "logger"

RSpec.describe Datadog::DI::ProbeNotifierWorker do
  di_test

  before do
    # The tests in this file assert on generated payloads which may include
    # SCM tags.
    Datadog::Core::Environment::Git.reset_for_tests
    Datadog::Core::TagBuilder.reset_for_tests
  end

  let(:propagate_all_exceptions) { false }

  let(:probe) { instance_double(Datadog::DI::Probe, capture_snapshot?: true) }

  mock_settings_for_di do |settings|
    allow(settings.dynamic_instrumentation).to receive(:enabled).and_return(true)
    allow(settings.dynamic_instrumentation.internal).to receive(:propagate_all_exceptions)
      .and_return(propagate_all_exceptions)
    # Reduce to 1 to have the test run faster
    allow(settings.dynamic_instrumentation.internal).to receive(:min_send_interval).and_return(1)
    allow(settings.dynamic_instrumentation.internal).to receive(:snapshot_queue_capacity).and_return(10)

    # ddtags
    allow(settings).to receive(:tags).and_return({})
    allow(settings).to receive(:env)
    allow(settings).to receive(:service)
    allow(settings).to receive(:version)
  end

  let(:agent_settings) do
    instance_double_agent_settings
  end

  di_logger_double

  let(:telemetry) { nil }

  let(:guardrails_telemetry) do
    Datadog::DI::GuardrailsTelemetry.new(telemetry: telemetry)
  end

  let(:metric_emitter) do
    instance_double(Datadog::DI::MetricEmitter, flush: false, pending?: false)
  end

  let(:default_probe_repository) do
    instance_double(Datadog::DI::ProbeRepository)
  end

  let(:default_probe_notification_builder) do
    instance_double(Datadog::DI::ProbeNotificationBuilder)
  end

  let(:worker) do
    described_class.new(
      settings, logger,
      agent_settings: agent_settings,
      telemetry: telemetry,
      guardrails_telemetry: guardrails_telemetry,
      probe_repository: default_probe_repository,
      probe_notification_builder: default_probe_notification_builder,
      metric_emitter: metric_emitter,
    )
  end

  let(:diagnostics_transport) do
    double(Datadog::DI::Transport::Diagnostics::Transport)
  end

  let(:input_transport) do
    double(Datadog::DI::Transport::Input::Transport)
  end

  before do
    allow(Datadog::DI::Transport::HTTP).to receive(:diagnostics).and_return(diagnostics_transport)
    allow(Datadog::DI::Transport::HTTP).to receive(:input).and_return(input_transport)
  end

  after do
    worker.stop
  end

  # Stubs the transport and prevents the background worker from draining
  # the queue so the capacity guard is reached deterministically, then
  # fills the given queue past capacity.
  def fill_queue_beyond_capacity(add_method, event, queue, probe: nil)
    allow(input_transport).to receive(:send_input)
    allow(worker).to receive(:start)
    (capacity + 1).times { worker.public_send(add_method, event, probe: probe) }
    expect(queue.length).to eq(capacity + 1)
  end

  describe "#snapshot_transport" do
    let(:agent_settings) do
      Datadog::Core::Configuration::AgentSettingsResolver.call(
        Datadog::Core::Configuration::Settings.new, logger: nil,
      )
    end

    let(:logger) do
      Datadog::DI::Logger.new(
        Datadog::Core::Configuration::Settings.new, Logger.new(File::NULL),
      )
    end

    before do
      allow(Datadog::DI::Transport::HTTP).to receive(:input).and_call_original
    end

    it "wires the guardrails telemetry emitter into the built transport" do
      transport = worker.send(:snapshot_transport)

      expect(transport).to be_a(Datadog::DI::Transport::Input::Transport)
      expect(transport.guardrails_telemetry).to equal(guardrails_telemetry)
    end
  end

  context "not started" do
    describe "#add_snapshot" do
      let(:snapshot) do
        {hello: "world"}
      end

      let(:snapshot_event) do
        Datadog::DI::SnapshotEvent.new(
          payload: snapshot,
          event_type: Datadog::DI::GuardrailsTelemetry::EVENT_TYPE_SNAPSHOT,
        )
      end

      it "adds snapshot to queue" do
        # Depending on scheduling, the worker thread may attempt to
        # invoke the transport to send the snapshot.
        allow(input_transport).to receive(:send_input)

        expect(worker.send(:snapshot_queue)).to be_empty

        worker.add_snapshot(snapshot, probe: probe)

        expect(worker.send(:snapshot_queue)).to eq([snapshot_event])
      end

      context "when the snapshot queue is full" do
        let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component).as_null_object }
        let(:capacity) { settings.dynamic_instrumentation.internal.snapshot_queue_capacity }

        before do
          fill_queue_beyond_capacity(:add_snapshot, snapshot, worker.send(:snapshot_queue), probe: probe)
        end

        it "drops the snapshot and emits the canonical queueFull drop metric" do
          expect_lazy_log(logger, :debug,
            "di: Datadog::DI::ProbeNotifierWorker: dropping snapshot event because queue is full (queueFull)")
          expect(telemetry).to receive(:inc).with("debugger", "events.dropped", 1,
            tags: {reason: "queueFull", event_type: "snapshot"})

          worker.add_snapshot(snapshot, probe: probe)

          expect(worker.send(:snapshot_queue).length).to eq(capacity + 1)
        end

        it "drops a log probe event and tags the queueFull drop metric log" do
          log_probe = Datadog::DI::Probe.new(id: "p2", type: :log, type_name: "C",
            method_name: "m", capture_snapshot: false)

          expect_lazy_log(logger, :debug,
            "di: Datadog::DI::ProbeNotifierWorker: dropping snapshot event because queue is full (queueFull)")
          expect(telemetry).to receive(:inc).with("debugger", "events.dropped", 1,
            tags: {reason: "queueFull", event_type: "log"})

          worker.add_snapshot(snapshot, probe: log_probe)

          expect(worker.send(:snapshot_queue).length).to eq(capacity + 1)
        end

        context "when emitting the queueFull drop metric raises" do
          let(:telemetry) { telemetry_double_raising_on_inc }

          it "raises the telemetry failure out of the enqueueing call" do
            expect_lazy_log(logger, :debug,
              "di: Datadog::DI::ProbeNotifierWorker: dropping snapshot event because queue is full (queueFull)")

            expect { worker.add_snapshot(snapshot) }.to raise_error(StandardError, "telemetry down")

            expect(worker.send(:snapshot_queue).length).to eq(capacity + 1)
          end
        end

        context "when telemetry is nil" do
          let(:telemetry) { nil }

          it "drops the snapshot without raising" do
            expect_lazy_log(logger, :debug,
              "di: Datadog::DI::ProbeNotifierWorker: dropping snapshot event because queue is full (queueFull)")

            expect { worker.add_snapshot(snapshot) }.not_to raise_error

            expect(worker.send(:snapshot_queue).length).to eq(capacity + 1)
          end
        end
      end
    end
  end

  describe "#stop" do
    context "worker is running" do
      before do
        worker.start
      end

      let(:sending) { Queue.new }
      let(:release_send) { Queue.new }
      let(:stopping) { Queue.new }
      let(:batches) { [] }
      let(:snapshot) { {last: true} }
      let(:status) { {status: "received"} }
      after { release_send << true }

      it "stops the thread" do
        worker.stop
        expect(worker.send(:thread)).to be nil
      end

      it "sends queued snapshots and statuses immediately when stopping" do
        allow(settings.dynamic_instrumentation.internal).to receive(:min_send_interval).and_return(3600)
        allow(input_transport).to receive(:send_input)
        allow(diagnostics_transport).to receive(:send_diagnostics)
        worker.add_snapshot({first: true}, probe: probe)
        worker.flush

        worker.add_snapshot(snapshot, probe: probe)
        worker.add_status(status)
        worker.stop

        expect(input_transport).to have_received(:send_input).with(
          [an_object_having_attributes(payload: snapshot)], anything, anything,
        )
        expect(diagnostics_transport).to have_received(:send_diagnostics).with([status])
        expect(worker.send(:snapshot_queue)).to be_empty
        expect(worker.send(:status_queue)).to be_empty
      end

      it "finishes an in-flight send and drains snapshots queued behind it" do
        allow(input_transport).to receive(:send_input) do |snapshots, *_args|
          batches << snapshots.map(&:payload)
          if batches.length == 1
            sending << true
            release_send.pop
          end
        end
        allow(logger).to receive(:trace) do |&block|
          stopping << true if block.call.start_with?("di: stopping probe notifier:")
        end

        worker.add_snapshot({first: true}, probe: probe)
        Timeout.timeout(2) { sending.pop }
        worker.add_snapshot({last: true}, probe: probe)
        stop_thread = Thread.new { worker.stop }
        Timeout.timeout(2) { stopping.pop }
        release_send << true

        expect(stop_thread.join(2)).to eq(stop_thread)
        expect(batches).to eq([[{first: true}], [{last: true}]])
        expect(worker.send(:thread)).to be nil
      ensure
        stop_thread&.kill
        stop_thread&.join
      end

      it "bounds shutdown when a send does not finish" do
        allow(input_transport).to receive(:send_input) do
          sending << true
          release_send.pop
        end
        worker.add_snapshot({hello: "world"}, probe: probe)
        Timeout.timeout(2) { sending.pop }
        worker_thread = worker.send(:thread)

        expect_lazy_log(logger, :debug, /did not stop within/)
        Timeout.timeout(2) { worker.stop(0.01) }

        expect(worker_thread.join(2)).to eq(worker_thread)
        expect(worker.send(:thread)).to be nil
      end
    end

    context "worker is not running" do
      before do
        expect(worker.send(:thread)).to be nil
      end

      it "does nothing and raises no exceptions" do
        expect do
          worker.stop
        end.not_to raise_error
      end
    end
  end

  context "started" do
    before do
      worker.start
    end

    after do
      worker.stop
    end

    describe "#add_snapshot" do
      let(:snapshot) do
        {hello: "world"}.freeze
      end

      let(:snapshot_event) do
        Datadog::DI::SnapshotEvent.new(
          payload: snapshot,
          event_type: Datadog::DI::GuardrailsTelemetry::EVENT_TYPE_SNAPSHOT,
        )
      end

      let(:expected_tags) do
        {
          "debugger_version" => String,
          "host" => String,
          "language" => "ruby",
          "library_version" => String,
          "process_id" => String,
          "runtime" => "ruby",
          "runtime-id" => String,
          "runtime_engine" => String,
          "runtime_platform" => String,
          "runtime_version" => String,
        }
      end

      it "sends the snapshot" do
        expect(worker.send(:snapshot_queue)).to be_empty

        expect(input_transport).to receive(:send_input).once do |snapshots, tags, **_kwargs|
          expect(snapshots).to eq([snapshot_event])
          expect(tags).to match(expected_tags)
        end

        worker.add_snapshot(snapshot, probe: probe)

        worker.flush

        expect(worker.send(:snapshot_queue)).to eq([])
      end

      context "when three snapshots are added in quick succession" do
        it "sends two batches" do
          expect(worker.send(:snapshot_queue)).to be_empty

          # Use Queue to wait for first send to complete (deterministic synchronization)
          first_send_done = Queue.new

          expect(input_transport).to receive(:send_input).once do |snapshots, tags, **_kwargs|
            expect(snapshots).to eq([snapshot_event])
            expect(tags).to match(expected_tags)
            first_send_done.push(:done)
          end

          worker.add_snapshot(snapshot, probe: probe)

          # Wait for the first send to complete (deterministic)
          Timeout.timeout(2) { first_send_done.pop }

          worker.add_snapshot(snapshot, probe: probe)
          worker.add_snapshot(snapshot, probe: probe)

          # At this point the first snapshot should have been sent,
          # with the remaining two in the queue
          expect(worker.send(:snapshot_queue)).to eq([snapshot_event, snapshot_event])

          expect(input_transport).to receive(:send_input).once do |snapshots, tags, **_kwargs|
            expect(snapshots).to eq([snapshot_event, snapshot_event])
            expect(tags).to match(expected_tags)
          end

          worker.flush
          expect(worker.send(:snapshot_queue)).to eq([])
        end
      end

      context "when sending snapshot fails" do
        let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component) }

        it "reports exception to telemetry" do
          expect_lazy_log(logger, :debug, /failed to send snapshot.*network error/)
          expect(input_transport).to receive(:send_input).and_raise(StandardError, "network error")

          expect(telemetry).to receive(:report) do |exc, description:|
            expect(exc).to be_a(StandardError)
            expect(exc.message).to eq("network error")
            expect(description).to eq("Error sending snapshot")
          end

          worker.add_snapshot(snapshot, probe: probe)
          worker.flush

          # Queue should be cleared even after error
          expect(worker.send(:snapshot_queue)).to eq([])
        end
      end
    end

    shared_context "with a metric emitter that submits through a DogStatsD double" do
      let(:statsd) { instance_double(Datadog::Statsd, count: nil, flush: nil) }
      let(:metric_emitter) do
        Datadog::DI::MetricEmitter.new(instance_double(Datadog::DI::Logger).as_null_object, telemetry: nil, statsd: statsd)
      end
      let(:metric_probe) do
        Datadog::DI::Probe.new(
          id: "worker-spec-metric-probe", type: :metric,
          type_name: "Foo", method_name: "bar",
          metric_kind: :count, metric_name: "worker.spec.metric",
        )
      end
    end

    describe "#schedule_metric_flush" do
      include_context "with a metric emitter that submits through a DogStatsD double"

      it "submits the recorded points on the worker thread" do
        submitting_threads = []
        allow(statsd).to receive(:count) { submitting_threads << Thread.current }

        metric_emitter.record(metric_probe, 1)
        worker.schedule_metric_flush
        worker.flush

        expect(statsd).to have_received(:count).with(
          "dynamic.instrumentation.metric.probe.worker.spec.metric", 1,
          tags: ["debugger.probeid:worker-spec-metric-probe"],
        )
        expect(statsd).to have_received(:flush)
        expect(submitting_threads).to eq([worker.send(:thread)])
        expect(metric_emitter.pending?).to be false
      end

      it "counts a flush that submitted points as a send for the minimum send interval" do
        metric_emitter.record(metric_probe, 1)
        worker.schedule_metric_flush
        worker.flush

        expect(worker.send(:last_sent)).to be_a(Numeric)
      end

      context "when metric_emitter is nil" do
        let(:metric_emitter) { nil }

        it "does not fail on flush or schedule_metric_flush" do
          expect { worker.schedule_metric_flush }.not_to raise_error
          expect { worker.flush }.not_to raise_error
          expect(worker.send(:maybe_send_metrics)).to be false
        end
      end
    end

    describe "#flush" do
      context "when the worker thread is submitting metric probe points" do
        include_context "with a metric emitter that submits through a DogStatsD double"

        let(:submitting) { Queue.new }
        let(:release_submission) { Queue.new }
        let(:finished_submissions) { [] }

        before do
          allow(statsd).to receive(:count) do
            submitting << true
            release_submission.pop
            finished_submissions << true
          end
          # The stubbed sleep releases the submission, so the submission
          # finishes only when #flush waits for it.
          allow(worker).to receive(:sleep).and_wrap_original do |original, duration|
            release_submission << true
            original.call(duration)
          end

          metric_emitter.record(metric_probe, 1)
          worker.schedule_metric_flush
          Timeout.timeout(2) { submitting.pop }
        end

        after { release_submission << true }

        it "returns after the submission finishes" do
          Timeout.timeout(5) { worker.flush }

          expect(finished_submissions).to eq([true])
        end
      end
    end

    describe "#add_status" do
      let(:status) do
        {status: "received"}.freeze
      end

      context "when sending status fails" do
        let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component) }

        it "reports exception to telemetry" do
          expect_lazy_log(logger, :debug, /failed to send probe status.*network error/)
          expect(diagnostics_transport).to receive(:send_diagnostics).and_raise(StandardError, "network error")

          expect(telemetry).to receive(:report) do |exc, description:|
            expect(exc).to be_a(StandardError)
            expect(exc.message).to eq("network error")
            expect(description).to eq("Error sending status")
          end

          worker.add_status(status)
          worker.flush

          # Queue should be cleared even after error
          expect(worker.send(:status_queue)).to eq([])
        end
      end

      context "when the status queue is full" do
        let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component).as_null_object }
        let(:probe) do
          instance_double(Datadog::DI::Probe, id: "test-probe", type: "log", location: "test.rb:42")
        end
        let(:status) do
          {debugger: {diagnostics: {status: "received"}}}.freeze
        end
        let(:capacity) { settings.dynamic_instrumentation.internal.snapshot_queue_capacity }

        before do
          # The outer "started" context runs the real worker thread; quiesce
          # it before filling so the drain cannot race the fill loop, and
          # the helper's start stub keeps the auto-restart inside add_status
          # off.
          worker.stop
          fill_queue_beyond_capacity(:add_status, status, worker.send(:status_queue), probe: probe)
        end

        it "drops the status event and emits no drop metric" do
          expect_lazy_log(logger, :debug,
            "di: dropping status for log probe at test.rb:42 (test-probe): received because queue is full (queueFull)")
          expect(telemetry).not_to receive(:inc)

          worker.add_status(status, probe: probe)

          expect(worker.send(:status_queue).length).to eq(capacity + 1)
        end
      end
    end

    describe "#handle_serialization_error" do
      let(:probe_repository) do
        instance_double(Datadog::DI::ProbeRepository)
      end

      let(:probe_notification_builder) do
        instance_double(Datadog::DI::ProbeNotificationBuilder).tap do |builder|
          allow(builder).to receive(:build_status).with(anything, hash_including(:message, :status, :exception)).and_return({status: "ERROR"})
        end
      end

      let(:worker) do
        described_class.new(
          settings, logger,
          agent_settings: agent_settings,
          telemetry: telemetry,
          guardrails_telemetry: guardrails_telemetry,
          probe_repository: probe_repository,
          probe_notification_builder: probe_notification_builder,
          metric_emitter: metric_emitter,
        )
      end

      let(:probe) do
        instance_double(Datadog::DI::Probe, id: "test-probe", type: "log", location: "test.rb:42")
      end

      let(:exception) { JSON::GeneratorError.new("binary data not allowed") }

      context "when probe is found" do
        before do
          allow(probe_repository).to receive(:find_installed).with("test-probe").and_return(probe)
          allow(probe).to receive(:disable!)
          allow(diagnostics_transport).to receive(:send_diagnostics)
        end

        it "disables the probe" do
          expect_lazy_log(logger, :debug, /disabling probe test-probe due to serialization error/)
          expect(probe).to receive(:disable!)

          worker.send(:handle_serialization_error, "test-probe", exception)
        end

        it "sends ERROR status" do
          expect_lazy_log(logger, :debug, /disabling probe test-probe/)
          allow(probe).to receive(:disable!)

          expect(probe_notification_builder).to receive(:build_status).with(probe, hash_including(
            message: /JSON encoding failed/,
            status: "ERROR",
          ))

          worker.send(:handle_serialization_error, "test-probe", exception)
        end

        it "queues the status for sending" do
          expect_lazy_log(logger, :debug, /disabling probe test-probe/)
          allow(probe).to receive(:disable!)

          worker.send(:handle_serialization_error, "test-probe", exception)

          expect(worker.send(:status_queue)).not_to be_empty
        end

        it "logs the serialization error with probe ID and exception details" do
          expect_lazy_log(logger, :debug, /disabling probe test-probe due to serialization error: JSON::GeneratorError: binary data not allowed/)

          worker.send(:handle_serialization_error, "test-probe", exception)
        end
      end

      context "when probe is not found" do
        before do
          allow(probe_repository).to receive(:find_installed).with("unknown-probe").and_return(nil)
        end

        it "does nothing" do
          expect(probe_notification_builder).not_to receive(:build_status)

          worker.send(:handle_serialization_error, "unknown-probe", exception)
        end
      end
    end

    context "serialization error — end-to-end through real transport" do
      let(:probe) do
        Datadog::DI::Probe.new(id: "bad-probe", type: :log, file: "test.rb", line_no: 1)
      end

      let(:real_probe_repository) do
        Datadog::DI::ProbeRepository.new
      end

      let(:error_probe_notification_builder) do
        instance_double(Datadog::DI::ProbeNotificationBuilder).tap do |builder|
          allow(builder).to receive(:build_status)
            .with(anything, hash_including(:message, :status, :exception))
            .and_return({status: "ERROR"})
        end
      end

      # Override input_transport so the outer before block (which does
      # allow(Transport::HTTP.input).and_return(input_transport)) picks up the
      # real transport. This ensures the full send_input serialization path runs.
      let(:input_transport) do
        Datadog::DI::Transport::HTTP.input(
          agent_settings: agent_settings,
          logger: logger,
          telemetry: nil,
          guardrails_telemetry: guardrails_telemetry,
        ).tap do |transport|
          allow(transport).to receive(:send_input_chunk)
        end
      end

      let(:worker) do
        described_class.new(
          settings, logger,
          agent_settings: agent_settings,
          telemetry: nil,
          guardrails_telemetry: guardrails_telemetry,
          probe_repository: real_probe_repository,
          probe_notification_builder: error_probe_notification_builder,
          metric_emitter: metric_emitter,
        )
      end

      let(:bad_snapshot) do
        {
          debugger: {
            snapshot: {
              probe: {id: "bad-probe"},
              captures: {locals: {data: "\x80".force_encoding("ASCII-8BIT")}},
            },
          },
        }
      end

      before do
        real_probe_repository.add_installed(probe)
        allow(diagnostics_transport).to receive(:send_diagnostics)
        allow(logger).to receive(:debug)
      end

      it "disables the probe when its snapshot cannot be JSON-encoded" do
        worker.add_snapshot(bad_snapshot, probe: probe)
        worker.flush

        expect(probe.enabled?).to be false
      end

      it "sends ERROR status for the affected probe" do
        expect(diagnostics_transport).to receive(:send_diagnostics).with([{status: "ERROR"}])

        worker.add_snapshot(bad_snapshot, probe: probe)
        worker.flush
      end
    end
  end

  describe "#initialize" do
    let(:worker_settings) do
      Datadog::Core::Configuration::Settings.new
    end

    let(:resolved_worker) do
      described_class.new(
        worker_settings, logger,
        agent_settings: agent_settings,
        telemetry: telemetry,
        guardrails_telemetry: Datadog::DI::GuardrailsTelemetry.new(telemetry: telemetry),
        probe_repository: default_probe_repository,
        probe_notification_builder: default_probe_notification_builder,
        metric_emitter: metric_emitter,
      )
    end

    after do
      resolved_worker.stop
    end

    it "resolves the internal options the worker thread reads before the thread starts" do
      internal = worker_settings.dynamic_instrumentation.internal

      resolved_worker

      # Seed two options so the suspended iteration is held mid-hash and the
      # enqueue path's own option read stays pure: the first lazy resolution
      # left is then the worker thread's min_send_interval read.
      internal.development
      internal.snapshot_queue_capacity

      # An Enumerator suspended inside each_value keeps the options hash
      # under iteration, so any lazy option resolution performed past this
      # point, on any thread, raises "can't add a new key into hash during
      # iteration" the same way a concurrent Datadog configuration reset
      # does.
      options_iteration = internal.options.each_value
      options_iteration.next

      allow(diagnostics_transport).to receive(:send_diagnostics)

      resolved_worker.add_status({})
      resolved_worker.flush

      expect { resolved_worker.stop }.not_to raise_error
      expect { options_iteration.next }.not_to raise_error
    end
  end
end

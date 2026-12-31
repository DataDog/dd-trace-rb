require "datadog/di/spec_helper"
require "datadog/di/probe_manager"
require "datadog/di/instrumenter"
require "logger"

class ProbeManagerSpecTestClass; end

RSpec.describe Datadog::DI::ProbeManager do
  di_test

  let(:propagate_all_exceptions) { false }

  mock_settings_for_di do |settings|
    allow(settings.dynamic_instrumentation).to receive(:enabled).and_return(true)
    allow(settings.dynamic_instrumentation.internal).to receive(:propagate_all_exceptions)
      .and_return(propagate_all_exceptions)
  end

  let(:instrumenter) do
    instance_double(Datadog::DI::Instrumenter)
  end

  let(:probe_notification_builder) do
    instance_double(Datadog::DI::ProbeNotificationBuilder)
  end

  let(:probe_notifier_worker) do
    instance_double(Datadog::DI::ProbeNotifierWorker)
  end

  di_logger_double

  let(:probe_repository) do
    Datadog::DI::ProbeRepository.new
  end

  let(:manager) do
    described_class.new(settings, instrumenter, probe_notification_builder, probe_notifier_worker, logger,
      probe_repository)
  end

  describe ".new" do
    after do
      manager.close
    end

    it "creates an instance" do
      expect(manager).to be_a(described_class)
    end
  end

  describe "#add_probe" do
    after do
      allow(instrumenter).to receive(:unhook)
      manager.close
    end

    context "log probe" do
      let(:probe) do
        Datadog::DI::Probe.new(
          id: "3ecfd456-2d7c-4359-a51f-d4cc44141ffe", type: :log, file: "xx", line_no: 123,
        )
      end

      context "when probe is installed successfully" do
        it "returns true and adds probe to the installed probe list" do
          expect(instrumenter).to receive(:hook) do |probe_|
            expect(probe_).to be(probe)
          end

          expect(probe_notification_builder).to receive(:build_installed)
          expect(probe_notifier_worker).to receive(:add_status)

          expect(manager.add_probe(probe)).to be true

          expect(probe_repository.pending_probes.length).to eq 0
          expect(probe_repository.failed_probes.length).to eq 0

          expect(probe_repository.installed_probes.length).to eq 1
          expect(probe_repository.installed_probes["3ecfd456-2d7c-4359-a51f-d4cc44141ffe"]).to be(probe)
        end
      end

      context "when instrumentation target is missing" do
        it "returns false and adds probe to the pending probe list" do
          expect(instrumenter).to receive(:hook) do |probe_|
            expect(probe_).to be(probe)
            raise Datadog::DI::Error::DITargetNotDefined
          end

          expect(probe_notification_builder).not_to receive(:build_installed)
          expect(probe_notifier_worker).not_to receive(:add_status)

          expect(manager.add_probe(probe)).to be false

          expect(probe_repository.pending_probes.length).to eq 1
          expect(probe_repository.pending_probes["3ecfd456-2d7c-4359-a51f-d4cc44141ffe"]).to be(probe)

          expect(probe_repository.installed_probes.length).to eq 0
          expect(probe_repository.failed_probes.length).to eq 0
        end
      end

      context "when there is an exception during instrumentation" do
        it "logs warning, reports ERROR status, drops probe and reraises the exception" do
          expect_lazy_log(logger, :debug, /error processing probe configuration.*Instrumentation error/)

          expect(instrumenter).to receive(:hook) do |probe_|
            expect(probe_).to be(probe)
            raise "Instrumentation error"
          end

          expect(probe_notification_builder).not_to receive(:build_installed)
          expect(probe_notification_builder).to receive(:build_errored).with(probe, instance_of(RuntimeError)).and_return({status: "ERROR"})
          expect(probe_notifier_worker).to receive(:add_status).with({status: "ERROR"}, probe: probe)

          expect do
            manager.add_probe(probe)
          end.to raise_error(RuntimeError, "Instrumentation error")

          expect(probe_repository.pending_probes.length).to eq 0

          expect(probe_repository.installed_probes.length).to eq 0

          expect(probe_repository.failed_probes.length).to eq 1
          expect(probe_repository.failed_probes[probe.id]).to match(/Instrumentation error/)
        end
      end

      context "when the probe is requested to be added the second time" do
        it "does not instrument the second time and reports ERROR status" do
          expect(probe_repository.installed_probes).to be_empty

          # First call
          expect(instrumenter).to receive(:hook)
          expect(probe_notification_builder).to receive(:build_installed)
          expect(probe_notifier_worker).to receive(:add_status)
          manager.add_probe(probe)

          # Second call - reports ERROR status
          expect(instrumenter).not_to receive(:hook)
          expect(probe_notification_builder).not_to receive(:build_installed)
          expect(probe_notification_builder).to receive(:build_errored).with(probe, instance_of(Datadog::DI::Error::AlreadyInstrumented)).and_return({status: "ERROR"})
          expect(probe_notifier_worker).to receive(:add_status).with({status: "ERROR"}, probe: probe)
          expect_lazy_log(logger, :debug, /AlreadyInstrumented: Probe with id .* is already in installed probes/)
          expect do
            manager.add_probe(probe)
          end.to raise_error(Datadog::DI::Error::AlreadyInstrumented, /Probe with id .* is already in installed probes/)
        end
      end

      context "when probe previously failed to install" do
        before do
          probe_repository.add_failed(probe.id, "RuntimeError: original installation error")
        end

        it "does not attempt instrumentation again and reports ERROR status" do
          expect_lazy_log(logger, :debug, /error processing probe configuration.*ProbePreviouslyFailed.*original installation error/)

          expect(instrumenter).not_to receive(:hook)
          expect(probe_notification_builder).not_to receive(:build_installed)
          expect(probe_notification_builder).to receive(:build_errored)
            .with(probe, instance_of(Datadog::DI::Error::ProbePreviouslyFailed))
            .and_return({status: "ERROR"})
          expect(probe_notifier_worker).to receive(:add_status).with({status: "ERROR"}, probe: probe)

          expect do
            manager.add_probe(probe)
          end.to raise_error(Datadog::DI::Error::ProbePreviouslyFailed, /original installation error/)

          expect(probe_repository.failed_probes.length).to eq 1
          expect(probe_repository.installed_probes).to be_empty
          expect(probe_repository.pending_probes).to be_empty
        end
      end
    end
  end

  describe "#remove_probe" do
    let(:probe) do
      Datadog::DI::Probe.new(
        id: "123", type: :log, file: "xx", line_no: 123,
      )
    end

    context "when there are pending probes" do
      before do
        probe_repository.pending_probes[probe.id] = probe
      end

      context "when id matches a pending probe" do
        it "removes pending probe" do
          manager.remove_probe("123")

          expect(probe_repository.pending_probes).to eq({})
        end
      end

      context "when id does not match a pending probe" do
        it "does not remove the pending probe" do
          manager.remove_probe("555")

          expect(probe_repository.pending_probes).to eq(probe.id => probe)
        end
      end
    end

    context "when there are installed probes" do
      before do
        probe_repository.installed_probes[probe.id] = probe
      end

      context "when id matches an installed probe" do
        it "removes pending probe" do
          expect(instrumenter).to receive(:unhook).with(probe)

          manager.remove_probe("123")

          expect(probe_repository.installed_probes).to eq({})
        end
      end

      context "when id does not match an installed probe" do
        it "does not remove the pending probe" do
          expect(instrumenter).not_to receive(:unhook)

          manager.remove_probe("555")

          expect(probe_repository.installed_probes).to eq(probe.id => probe)
        end
      end

      context "when there is an exception during de-instrumentation" do
        it "logs warning and keeps probe in installed list" do
          expect(instrumenter).to receive(:unhook).with(probe).and_raise("Deinstrumentation error")

          expect_lazy_log(logger, :debug, /error removing log probe.*Deinstrumentation error/)

          manager.remove_probe("123")

          expect(probe_repository.pending_probes.length).to eq 0

          expect(probe_repository.installed_probes.length).to eq 1
        end
      end

      context "when there are two probes to be unhooked" do
        let(:probe2) do
          Datadog::DI::Probe.new(
            id: "456", type: :log, file: "xx", line_no: 123,
          )
        end

        before do
          probe_repository.installed_probes[probe2.id] = probe2
          expect(probe_repository.installed_probes.length).to eq 2
        end

        it "leaves the second probe installed" do
          expect(instrumenter).to receive(:unhook).with(probe)

          manager.remove_probe("123")

          expect(probe_repository.pending_probes.length).to eq 0

          expect(probe_repository.installed_probes).to eq("456" => probe2)
        end
      end
    end
  end

  describe "#close" do
    let(:trace_point) do
      instance_double(TracePoint)
    end

    it "disables the trace point" do
      expect(TracePoint).to receive(:new).with(:end).and_return(trace_point)

      manager

      expect(trace_point).to receive(:disable)
      manager.close
    end

    it "clears hooks" do
      expect(manager).to receive(:clear_hooks)
      manager.close
    end
  end

  describe "#stop then #reopen" do
    # Round-trip the RC toggle scenario: RC toggles
    # dynamic_instrumentation_enabled from true to false, then back to true
    # with the same LIVE_DEBUGGING content. The remote client only
    # redispatches receivers on a content hash change, so the LIVE_DEBUGGING
    # receiver does not re-fire on the second enable. The probe repository
    # must preserve the installed probes across the stop/reopen cycle so
    # the customer's probe still fires after re-enable without needing to
    # delete and recreate it.

    let(:probe) do
      Datadog::DI::Probe.new(
        id: "3ecfd456-2d7c-4359-a51f-d4cc44141ffe", type: :log, file: "xx", line_no: 123,
      )
    end

    let(:trace_point) do
      instance_double(TracePoint)
    end

    before do
      expect(TracePoint).to receive(:new).with(:end).and_return(trace_point)
      allow(trace_point).to receive(:disable)
      allow(trace_point).to receive(:enable)
      manager
      probe_repository.add_installed(probe)
    end

    after do
      manager.close
    end

    it "preserves installed probes across the cycle" do
      allow(instrumenter).to receive(:unhook)
      allow(instrumenter).to receive(:hook)

      manager.stop

      expect(probe_repository.installed_probes.length).to eq 1
      expect(probe_repository.installed_probes[probe.id]).to be(probe)

      manager.reopen

      expect(probe_repository.installed_probes.length).to eq 1
      expect(probe_repository.installed_probes[probe.id]).to be(probe)
    end

    it "unhooks on stop and re-hooks on reopen" do
      call_order = []
      allow(instrumenter).to receive(:unhook).with(probe) { call_order << :unhook }
      allow(instrumenter).to receive(:hook).with(probe, manager) { call_order << :hook }

      manager.stop
      manager.reopen

      # Cycle calls unhook then hook. The after-block close adds a trailing
      # unhook via clear_hooks, which we tolerate by asserting on the first
      # two elements rather than equality.
      expect(call_order.first(2)).to eq([:unhook, :hook])
    end

    context "when a probe target is no longer defined on reopen" do
      it "demotes the probe to pending" do
        allow(instrumenter).to receive(:unhook)
        expect(instrumenter).to receive(:hook).with(probe, manager)
          .and_raise(Datadog::DI::Error::DITargetNotDefined)

        manager.stop
        manager.reopen

        expect(probe_repository.installed_probes).to be_empty
        expect(probe_repository.pending_probes[probe.id]).to be(probe)
      end
    end
  end

  describe "#clear_hooks" do
    context "pending probes" do
      let(:probe) do
        Datadog::DI::Probe.new(id: 1, type: :log,
          type_name: "foo", method_name: "bar")
      end

      before do
        probe_repository.pending_probes[probe.id] = probe
      end

      it "does not unhook" do
        expect(instrumenter).not_to receive(:unhook)

        manager.clear_hooks
      end

      it "clears pending probes list" do
        expect(instrumenter).not_to receive(:unhook)

        manager.clear_hooks

        expect(probe_repository.pending_probes).to be_empty
      end
    end

    context "installed probes" do
      let(:probe) do
        Datadog::DI::Probe.new(id: 1, type: :log,
          type_name: "ProbeManagerSpecTestClass", method_name: "bar")
      end

      before do
        probe_repository.installed_probes[probe.id] = probe
      end

      it "unhooks" do
        expect(instrumenter).to receive(:unhook).with(probe)

        manager.clear_hooks
      end

      it "clears installed probes list" do
        expect(instrumenter).to receive(:unhook).with(probe)

        manager.clear_hooks

        expect(probe_repository.installed_probes).to be_empty
      end
    end
  end

  describe "#install_pending_method_probes" do
    # The after hook calls manager.close, which calls instrumenter.unhook
    # for each installed probe. RSpec stubs a method by running
    # `class << instrumenter`, and the definition trace point reports the
    # end of that class body to #install_pending_method_probes, on Ruby
    # 3.3 and older (Ruby 3.4 omits :end for singleton class bodies).
    # This before hook creates the stub ahead of manager.reopen,
    # which enables the trace point, so the trace point reports only the
    # classes that the examples define.
    before do
      allow(instrumenter).to receive(:unhook)
    end

    after do
      manager.close
    end

    context "when a class with the same name as target type is defined" do
      let(:probe) do
        Datadog::DI::Probe.new(id: 1, type: :log, type_name: "ProbeManagerSpecTestClass", method_name: "bar")
      end

      it "is invoked" do
        expect(manager).to receive(:install_pending_method_probes) do |cls|
          expect(cls).to be_a(Class)
          expect(cls.name).to eq "ProbeManagerSpecTestClass"
        end

        manager.reopen
        class ProbeManagerSpecTestClass; end # rubocop:disable Lint/ConstantDefinitionInBlock
      end
    end

    context "when the pending probe type name has a root namespace prefix" do
      [
        "::ProbeManagerSpecTestClass",
        "Object::ProbeManagerSpecTestClass",
        "::Object::ProbeManagerSpecTestClass",
      ].each do |type_name|
        context "when the type name is #{type_name}" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "prefixed", type: :log, type_name: type_name, method_name: "bar")
          end

          before do
            allow(probe_notification_builder).to receive(:build_installed)
            allow(probe_notifier_worker).to receive(:add_status)
            probe_repository.add_pending(probe)
          end

          it "installs the probe when the class body ends" do
            expect(instrumenter).to receive(:hook).with(probe, manager)

            manager.reopen
            class ProbeManagerSpecTestClass; end # rubocop:disable Lint/ConstantDefinitionInBlock

            expect(probe_repository.installed_probes).to eq("prefixed" => probe)
            expect(probe_repository.pending_probes).to be_empty
          end
        end
      end
    end

    context "when a pending method probe installs at the end of its class body" do
      let(:probe_notification_builder) do
        Datadog::DI::ProbeNotificationBuilder.new(settings, nil, logger,
          capture_expression_evaluator: nil, guardrails_telemetry: nil, telemetry: nil)
      end

      let(:probe) do
        Datadog::DI::Probe.new(id: "pending", type: :log, type_name: "ProbeManagerSpecTestClass", method_name: "bar")
      end

      before do
        allow(settings).to receive(:service).and_return("probe-manager-spec")
        allow(instrumenter).to receive(:hook).with(probe, manager)
        allow(probe_notifier_worker).to receive(:add_status)
        probe_repository.add_pending(probe)
      end

      it "queues the INSTALLED status of the probe" do
        manager.reopen
        class ProbeManagerSpecTestClass; end # rubocop:disable Lint/ConstantDefinitionInBlock

        expect(probe_notifier_worker).to have_received(:add_status).with(
          hash_including(debugger: {diagnostics: hash_including(probeId: "pending", status: "INSTALLED")}),
          probe: probe,
        )
      end
    end
  end

  describe "#probe_executed_callback" do
    let(:probe) do
      instance_double(
        Datadog::DI::Probe,
        :id => "test-probe",
        :type => "log",
        :location => "test.rb:42",
        :emitting_notified? => false,
        :emitting_notified= => nil,
      )
    end

    let(:context) do
      instance_double(Datadog::DI::Context, probe: probe)
    end

    it "queues the snapshot as a Hash" do
      allow(probe_notification_builder).to receive(:build_emitting).and_return({status: "EMITTING"})
      allow(probe_notification_builder).to receive(:build_executed).and_return({snapshot: "data"})
      allow(probe_notifier_worker).to receive(:add_status)

      expect(probe_notifier_worker).to receive(:add_snapshot) do |payload|
        expect(payload).to be_a(Hash)
        expect(payload).to eq({snapshot: "data"})
      end

      manager.probe_executed_callback(context)
    end
  end

  describe "#probe_metric_recorded_callback" do
    let(:probe) do
      Datadog::DI::Probe.new(
        id: "test-probe", type: :metric,
        type_name: "ProbeManagerSpecTestClass", method_name: "bar",
        metric_kind: :count, metric_name: "probe.metric",
      )
    end

    before do
      allow(probe_notification_builder).to receive(:build_emitting).and_return({status: "EMITTING"})
      allow(probe_notifier_worker).to receive(:add_status)
      allow(probe_notifier_worker).to receive(:schedule_metric_flush)
    end

    it "queues the EMITTING status once" do
      manager.probe_metric_recorded_callback(probe)
      manager.probe_metric_recorded_callback(probe)

      expect(probe_notifier_worker).to have_received(:add_status).with({status: "EMITTING"}, probe: probe).once
    end

    it "schedules the metric flush for each recorded point" do
      manager.probe_metric_recorded_callback(probe)
      manager.probe_metric_recorded_callback(probe)

      expect(probe_notifier_worker).to have_received(:schedule_metric_flush).twice
    end

    it "flips the probe's emitting_notified flag" do
      manager.probe_metric_recorded_callback(probe)

      expect(probe.emitting_notified?).to be true
    end

    it "does not queue an EMITTING status for an already notified probe" do
      probe.emitting_notified = true

      manager.probe_metric_recorded_callback(probe)

      expect(probe_notifier_worker).to_not have_received(:add_status)
    end

    context "sharing the notification with the executed callback path" do
      let(:context) do
        instance_double(Datadog::DI::Context, probe: probe)
      end

      before do
        allow(probe_notification_builder).to receive(:build_executed).and_return({snapshot: "data"})
        allow(probe_notifier_worker).to receive(:add_snapshot)
      end

      it "does not re-send EMITTING for the executed snapshot after the first emission" do
        manager.probe_metric_recorded_callback(probe)
        manager.probe_executed_callback(context)

        expect(probe.emitting_notified?).to be true
        expect(probe_notifier_worker).to have_received(:add_status).once
        expect(probe_notifier_worker).to have_received(:add_snapshot).once
      end
    end
  end

  describe "#probe_expression_evaluation_failed_callback" do
    let(:rate_limiter) do
      instance_double(Datadog::Core::TokenBucket, allow?: true)
    end

    let(:probe) do
      instance_double(
        Datadog::DI::Probe,
        id: "test-probe",
        type: "log",
        capture_snapshot?: false,
        condition_evaluation_failed_rate_limiter: rate_limiter,
      )
    end

    let(:context) do
      instance_double(Datadog::DI::Context, probe: probe)
    end

    let(:exc) { StandardError.new("boom") }
    let(:expr) { "undefined_function()" }

    context "when both the per-probe limiter and the admission gate admit" do
      before do
        allow(instrumenter).to receive(:admit_condition_error_snapshot?).and_return(true)
      end

      it "builds and enqueues the condition error snapshot" do
        snapshot = double("snapshot")
        expect(probe_notification_builder).to receive(:build_condition_evaluation_failed)
          .with(context, expr, exc).and_return(snapshot)
        expect(probe_notifier_worker).to receive(:add_snapshot).with(snapshot, probe: probe)

        manager.probe_expression_evaluation_failed_callback(context, expr, exc)
      end
    end

    context "when the per-probe limiter rejects" do
      let(:rate_limiter) do
        instance_double(Datadog::Core::TokenBucket, allow?: false)
      end

      it "does not consult the admission gate and enqueues nothing" do
        expect(instrumenter).not_to receive(:admit_condition_error_snapshot?)
        expect(probe_notification_builder).not_to receive(:build_condition_evaluation_failed)
        expect(probe_notifier_worker).not_to receive(:add_snapshot)

        manager.probe_expression_evaluation_failed_callback(context, expr, exc)

        expect(rate_limiter).to have_received(:allow?)
        expect(logger).to have_received(:trace) do |&block|
          expect(block.call).to match(/per-probe rate limit \(evaluationErrorThrottled\)/)
        end
      end
    end

    context "when the admission gate rejects" do
      before do
        allow(instrumenter).to receive(:admit_condition_error_snapshot?).and_return(false)
      end

      it "does not build or enqueue a snapshot" do
        expect(probe_notification_builder).not_to receive(:build_condition_evaluation_failed)
        expect(probe_notifier_worker).not_to receive(:add_snapshot)

        manager.probe_expression_evaluation_failed_callback(context, expr, exc)
      end
    end
  end
end

require "spec_helper"
require "datadog/profiling/spec_helper"

require "datadog/profiling/profiler"

RSpec.describe Datadog::Profiling::Profiler do
  before { skip_if_profiling_not_supported }

  subject(:profiler) do
    described_class.new(worker: worker, scheduler: scheduler)
  end

  let(:worker) { instance_double(Datadog::Profiling::Collectors::CpuAndWallTimeWorker) }
  let(:scheduler) { instance_double(Datadog::Profiling::Scheduler) }

  describe "#start" do
    subject(:start) { profiler.start }

    it "signals the worker and scheduler to start" do
      expect(worker).to receive(:start).with(on_failure_proc: an_instance_of(Proc))
      expect(scheduler).to receive(:start).with(on_failure_proc: an_instance_of(Proc))

      start
    end

    context "when called after a fork" do
      before { skip("Spec requires Ruby VM supporting fork") unless PlatformHelpers.supports_fork? }

      it "resets the worker and the scheduler before starting them" do
        profiler # make sure instance is created in parent, so it detects the forking

        expect_in_fork do
          expect(worker).to receive(:reset_after_fork).ordered
          expect(scheduler).to receive(:reset_after_fork).ordered

          expect(worker).to receive(:start).ordered
          expect(scheduler).to receive(:start).ordered

          start
        end
      end
    end
  end

  describe "#wait_for_start_or_failure" do
    it "returns the worker's start failure" do
      error = RuntimeError.new("test error")
      expect(worker).to receive(:wait_for_start_or_failure).with(timeout_seconds: 3).and_return(error)

      expect(profiler.wait_for_start_or_failure(timeout_seconds: 3)).to be(error)
    end
  end

  describe "#shutdown!" do
    subject(:shutdown!) { profiler.shutdown!(report_last_profile: report_last_profile) }

    let(:report_last_profile) { true }

    it "signals worker and scheduler to disable and stop" do
      expect(worker).to receive(:stop).ordered

      expect(scheduler).to_not receive(:disable_reporting)
      expect(scheduler).to receive(:enabled=).with(false)
      expect(scheduler).to receive(:stop).with(true)

      shutdown!
    end

    context "when report_last_profile is false" do
      let(:report_last_profile) { false }

      it "disables reporting before stopping the scheduler" do
        expect(worker).to receive(:stop).ordered

        expect(scheduler).to receive(:disable_reporting).ordered
        expect(scheduler).to receive(:enabled=).with(false).ordered
        expect(scheduler).to receive(:stop).with(true).ordered

        shutdown!
      end
    end
  end

  describe "Component failure handling" do
    let(:worker) { instance_double(Datadog::Profiling::Collectors::CpuAndWallTimeWorker, start: nil) }
    let(:scheduler) { instance_double(Datadog::Profiling::Scheduler, start: nil) }

    before { allow(Datadog.logger).to receive(:warn) }

    context "when the worker failed" do
      let(:worker_on_failure) do
        on_failure = nil
        expect(worker).to receive(:start) { |on_failure_proc:| on_failure = on_failure_proc }

        profiler.start

        on_failure.call
      end

      before do
        allow(scheduler).to receive(:enabled=)
        allow(scheduler).to receive(:stop)
        allow(scheduler).to receive(:disable_reporting)
      end

      it "logs the issue" do
        expect(Datadog.logger).to receive(:warn).with(/worker component/)

        worker_on_failure
      end

      it "marks the profiler as having failed in the scheduler" do
        expect(scheduler).to receive(:disable_reporting)

        worker_on_failure
      end

      it "stops the scheduler" do
        expect(scheduler).to receive(:enabled=).with(false)
        expect(scheduler).to receive(:stop).with(true)

        worker_on_failure
      end
    end

    context "when the miteruby consumer failed" do
      let(:consumer_on_failure) do
        on_failure = nil
        expect(worker).to receive(:start) { |on_failure_proc:| on_failure = on_failure_proc }

        profiler.start

        on_failure.call(failed_component: :miteruby_consumer)
      end

      before do
        allow(worker).to receive(:stop)
        allow(scheduler).to receive(:enabled=)
        allow(scheduler).to receive(:stop)
      end

      it "logs the issue" do
        expect(Datadog.logger).to receive(:warn).with(/miteruby_consumer component/)

        consumer_on_failure
      end

      it "stops the worker" do
        expect(worker).to receive(:stop)

        consumer_on_failure
      end

      it "stops the scheduler while still reporting the samples consumed before the failure" do
        expect(scheduler).to_not receive(:disable_reporting)
        expect(scheduler).to receive(:enabled=).with(false)
        expect(scheduler).to receive(:stop).with(true)

        consumer_on_failure
      end
    end

    context "when the scheduler failed" do
      let(:scheduler_on_failure) do
        on_failure = nil
        expect(scheduler).to receive(:start) { |on_failure_proc:| on_failure = on_failure_proc }

        profiler.start

        on_failure.call
      end

      before do
        allow(worker).to receive(:stop)
      end

      it "logs the issue" do
        expect(Datadog.logger).to receive(:warn).with(/scheduler component/)

        scheduler_on_failure
      end

      it "stops the worker" do
        expect(worker).to receive(:stop)

        scheduler_on_failure
      end
    end

    context "when unknown component failed" do
      it "raises an ArgumentError" do
        expect { profiler.send(:component_failed, "test") }.to raise_error(ArgumentError, /failed_component: "test"/)
      end
    end
  end
end

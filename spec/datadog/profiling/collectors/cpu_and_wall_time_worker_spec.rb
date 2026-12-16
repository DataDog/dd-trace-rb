require "datadog/profiling/spec_helper"
require "objspace"

require "datadog/profiling/collectors/cpu_and_wall_time_worker"

# Without a top-level local, Ruby 4.1 can collect this file's ISeq and change the label
# in allocation and heap samples from "<top (required)>" to "<top (freed)>".
# Some specs below rely on "<top (required)>", so keeping the ISeq alive simplifies their expectations.
_dummy = nil

RSpec.describe Datadog::Profiling::Collectors::CpuAndWallTimeWorker do
  before { skip_if_profiling_not_supported }

  let(:endpoint_collection_enabled) { true }
  let(:gc_profiling_enabled) { true }
  let(:allocation_profiling_enabled) { false }
  let(:heap_profiling_enabled) { false }
  # Not a let because prepare_serialize should run before every call to serialize
  def recorder
    cpu_and_wall_time_worker.prepare_serialize
  end
  let(:no_signals_workaround_enabled) { false }
  let(:options) { {} }
  let(:stack_recorder_options) { {} }
  let(:allocation_counting_enabled) { false }
  let(:gvl_profiling_enabled) { false }
  let(:sighandler_sampling_enabled) { false }
  let(:cpu_sampling_interval_ms) { 10 }
  let(:one_second_in_ns) { 1_000_000_000 }
  let(:waiting_for_gvl_threshold_ns) { 10_000_000 }
  let(:thread_context_collector) { build_thread_context_collector unless options[:miteruby_enabled] }
  let(:worker_settings) do
    {
      gc_profiling_enabled: gc_profiling_enabled,
      no_signals_workaround_enabled: no_signals_workaround_enabled,
      thread_context_collector: thread_context_collector,
      dynamic_sampling_rate_overhead_target_percentage: 2.0,
      allocation_profiling_enabled: allocation_profiling_enabled,
      allocation_counting_enabled: allocation_counting_enabled,
      gvl_profiling_enabled: gvl_profiling_enabled,
      sighandler_sampling_enabled: sighandler_sampling_enabled,
      cpu_sampling_interval_ms: cpu_sampling_interval_ms,
      waiting_for_gvl_threshold_ns: waiting_for_gvl_threshold_ns,
      **options,
    }
  end
  let(:sample) {
    Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample(thread_context_collector, false)
  }

  subject(:cpu_and_wall_time_worker) { described_class.new(**worker_settings, **options) }

  describe ".new" do
    it "creates the garbage collection tracepoint in the disabled state" do
      expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to_not be_enabled
    end

    [true, false].each do |value|
      context "when endpoint_collection_enabled is #{value}" do
        let(:endpoint_collection_enabled) { value }

        it "initializes the ThreadContext collector with endpoint_collection_enabled: #{value}" do
          expect(Datadog::Profiling::Collectors::ThreadContext)
            .to receive(:new).with(hash_including(endpoint_collection_enabled: value)).and_call_original

          cpu_and_wall_time_worker
        end
      end
    end

    context "without a thread context collector" do
      let(:thread_context_collector) { nil }

      it "rejects a missing collector when miteruby is disabled" do
        expect { cpu_and_wall_time_worker }.to raise_error(TypeError)
      end
    end

    context "when cpu_sampling_interval_ms is less than 1" do
      let(:cpu_sampling_interval_ms) { 0 }

      it "raises an ArgumentError" do
        expect { cpu_and_wall_time_worker }.to raise_error(
          ArgumentError,
          /cpu_sampling_interval_ms must be a positive integer/,
        )
      end
    end
  end

  describe "#prepare_serialize" do
    let(:stack_recorder) { Datadog::Profiling::StackRecorder.for_testing }
    let(:thread_context_collector) { build_thread_context_collector(recorder: stack_recorder) }

    it "returns the native recorder without serializing it when miteruby is disabled" do
      expect(stack_recorder).to_not receive(:serialize)

      expect(cpu_and_wall_time_worker.prepare_serialize).to equal(stack_recorder)
    end

    context "when miteruby is enabled" do
      let(:options) { {miteruby_enabled: true} }
      let(:thread_context_collector) { nil }

      it "returns a persistent serializer without creating a StackRecorder or ThreadContext" do
        expect(Datadog::Profiling::StackRecorder).to_not receive(:new)
        expect(Datadog::Profiling::Collectors::ThreadContext).to_not receive(:new)
        expect(described_class).to_not receive(:_native_prepare_serialize)

        miteruby_serializer = cpu_and_wall_time_worker.prepare_serialize

        expect(miteruby_serializer).to be_a(Datadog::Profiling::Miteruby::Serializer)
        start, finish, encoded, stats = miteruby_serializer.serialize
        expect(start).to be <= finish
        expect(encoded).to be_a(Datadog::Profiling::EncodedProfile)
        expect(stats).to eq({})
        expect(cpu_and_wall_time_worker.prepare_serialize).to equal(miteruby_serializer)
      end

      it "prepares streaming profiles with contiguous time intervals" do
        expect(described_class).to receive(:_native_miteruby_consumer_prepare_serialize).with(
          an_instance_of(Datadog::Profiling::Miteruby::Serializer),
        ).twice.and_call_original

        serializer = cpu_and_wall_time_worker.prepare_serialize

        expect(serializer).to be_a(Datadog::Profiling::Miteruby::Serializer)
        start, finish, encoded = serializer.serialize
        expect(encoded).to be_a(Datadog::Profiling::EncodedProfile)
        profile = decode_profile(encoded)
        expect(profile.time_nanos).to eq((start.to_r * one_second_in_ns).to_i)
        expect(profile.duration_nanos).to eq(((finish.to_r - start.to_r) * one_second_in_ns).to_i)
        expect(profile.string_table.first(20)).to eq(
          [
            "", "cpu-time", "nanoseconds", "cpu-samples", "count", "wall-time", "alloc-samples", "alloc-samples-unscaled", "timeline",
            "thread id", "thread name", "state", "had cpu", "miteruby", "end_timestamp_ns",
            "In native code", "Truncated Frames",
            "main", "(Unnamed thread from native code)", "(Unnamed thread)",
          ],
        )
        expect(profile.sample_type.map { |type| [type.type, type.unit] }).to eq(
          [[1, 2], [3, 4], [5, 2], [6, 4], [7, 4], [8, 2]],
        )
        expect(profile.sample).to be_empty
        expect(profile.function.size).to eq(3)
        expect(profile.location.map { |location| decode_frame_from_pprof(profile, location.id) }).to eq([
          ProfileHelpers::Frame.new("", "In native code", 0),
          ProfileHelpers::Frame.new("Truncated Frames", "", 0),
          ProfileHelpers::Frame.new("", "Garbage Collection", 0),
        ])
        expect(profile.time_nanos).to be > 0
        expect(profile.duration_nanos).to be > 0
        expect(cpu_and_wall_time_worker.prepare_serialize).to equal(serializer)
        next_start, next_finish, next_encoded = serializer.serialize
        next_profile = decode_profile(next_encoded)
        expect(next_profile.time_nanos).to eq((next_start.to_r * one_second_in_ns).to_i)
        expect(next_profile.duration_nanos).to eq(((next_finish.to_r - next_start.to_r) * one_second_in_ns).to_i)
        expect(next_profile.time_nanos).to eq(profile.time_nanos + profile.duration_nanos)
        expect(next_profile.duration_nanos).to be > 0
        expect(next_profile.to_h.reject { |key, _| [:time_nanos, :duration_nanos].include?(key) }).to eq(
          profile.to_h.reject { |key, _| [:time_nanos, :duration_nanos].include?(key) },
        )
      end

      it "resets the serializer after fork" do
        serializer = cpu_and_wall_time_worker.prepare_serialize
        expect(serializer).to receive(:reset_after_fork).and_call_original

        expect(cpu_and_wall_time_worker.reset_after_fork).to be true
      end

      it "produces streaming samples after running miteruby for 200ms" do
        cpu_and_wall_time_worker.start
        cpu_and_wall_time_worker.wait_until_running
        deadline = Datadog::Core::Utils::Time.get_time + 0.2
        loop_until { Datadog::Core::Utils::Time.get_time >= deadline }
        loop_until do
          described_class::Testing._native_miteruby_wake_reader
          Thread.pass
          described_class::Testing._native_miteruby_raw_events_queue_empty?
        end
        cpu_and_wall_time_worker.stop

        serializer = cpu_and_wall_time_worker.prepare_serialize
        samples = samples_from_pprof(serializer.serialize!)
        expect(samples).to_not be_empty
        expect(samples.map(&:values)).to all(include("cpu-time": be >= 0, "wall-time": be >= 0, "cpu-samples": 1))
        expect(samples.map(&:labels)).to all(include(miteruby: 1, end_timestamp_ns: be > 0))
        expect(samples.flat_map(&:locations).map(&:label)).to_not include("(sampled by miteruby)", "(sampled in sighandler)")
      ensure
        cpu_and_wall_time_worker.stop
      end
    end

    it "collects profiler-internal thread samples before serialization", :memcheck_valgrind_skip do
      ready = Queue.new
      internal_thread = Thread.new do
        ready << true
        sleep
      end
      ready.pop
      Datadog::Profiling::Collectors::ThreadContext::Testing._native_mark_thread_as_profiler_internal(internal_thread)

      cpu_and_wall_time_worker.start
      cpu_and_wall_time_worker.wait_until_running

      samples = loop_until do
        profile_samples = samples_from_pprof(stack_recorder.serialize!)
        current_thread_samples = samples_for_thread(profile_samples, Thread.current)
        profile_samples if current_thread_samples.sum { |sample| sample.values.fetch(:"wall-time") } > 0
      end

      cpu_and_wall_time_worker.stop

      # No samples for internal threads
      expect(samples_for_thread(samples, internal_thread)).to be_empty
      # Flush recorder, still nothing there
      expect(samples_for_thread(samples_from_pprof(stack_recorder.serialize!), internal_thread)).to be_empty

      profile_with_internal_thread = cpu_and_wall_time_worker.prepare_serialize.serialize!

      thread_samples = samples_for_thread(samples_from_pprof(profile_with_internal_thread), internal_thread)
      expect(thread_samples.sum { |sample| sample.values.fetch(:"wall-time") }).to be > 0
    ensure
      cpu_and_wall_time_worker.stop
      internal_thread&.kill
      internal_thread&.join
    end
  end

  describe "#start" do
    let(:expected_worker_initialization_error) { nil }

    subject(:start) do
      cpu_and_wall_time_worker.start
      wait_until_running
    end

    after do
      cpu_and_wall_time_worker.stop
    end

    it "creates a new thread" do
      start

      expect(Thread.list.map(&:name)).to include(described_class.name)
    end

    # See https://github.com/puma/puma/blob/32e011ab9e029c757823efb068358ed255fb7ef4/lib/puma/cluster.rb#L353-L359
    it "marks the new thread as fork-safe" do
      start

      expect(cpu_and_wall_time_worker.instance_variable_get(:@worker_thread).thread_variable_get(:fork_safe)).to be true
    end

    it "does not create a second thread if start is called again" do
      start

      expect(Thread).to_not receive(:new)

      cpu_and_wall_time_worker.start
    end

    it "does not allow other instances of the CpuAndWallTimeWorker to start" do
      start

      allow(Datadog.logger).to receive(:warn)

      another_instance = build_another_instance
      another_instance.start

      exception = try_wait_until(backoff: 0.01) { another_instance.send(:failure_exception) }

      expect(exception.message).to include "another instance"

      another_instance.stop
    end

    it "installs the profiling SIGPROF signal handler" do
      start

      expect(described_class::Testing._native_current_sigprof_signal_handler).to be :profiling
    end

    context "when gc_profiling_enabled is true" do
      let(:gc_profiling_enabled) { true }

      it "enables the garbage collection tracepoint" do
        start

        expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to be_enabled
      end
    end

    context "when gc_profiling_enabled is false" do
      let(:gc_profiling_enabled) { false }

      it "does not enable the garbage collection tracepoint" do
        start

        expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to_not be_enabled
      end
    end

    context "when gvl_profiling_enabled is true" do
      before { skip_if_gvl_profiling_not_supported(self) }

      let(:gvl_profiling_enabled) { true }

      it "enables the gvl profiling hook" do
        start

        expect(described_class::Testing._native_gvl_profiling_hook_active(cpu_and_wall_time_worker)).to be true
      end
    end

    context "when gvl_profiling_enabled is true on an unsupported Ruby" do
      before { skip "Behavior does not apply to current Ruby version" if RubyVersion.is?(">= 3.2") }

      let(:gvl_profiling_enabled) { true }

      it do
        expect(Datadog.logger).to receive(:warn).with(/GVL profiling is not supported/)
        expect(Datadog::Core::Telemetry::Logger).to receive(:report)
        proc_called = Queue.new

        cpu_and_wall_time_worker.start(on_failure_proc: proc { proc_called << true })

        proc_called.pop
      end
    end

    context "when gvl_profiling_enabled is false" do
      let(:gvl_profiling_enabled) { false }

      it "does not enable the gvl profiling hook" do
        start

        expect(described_class::Testing._native_gvl_profiling_hook_active(cpu_and_wall_time_worker)).to be false
      end
    end

    context "when a previous signal handler existed" do
      before do
        described_class::Testing._native_install_testing_signal_handler
        expect(described_class::Testing._native_current_sigprof_signal_handler).to be :other

        allow(Datadog.logger).to receive(:warn)
      end

      after do
        described_class::Testing._native_remove_testing_signal_handler
      end

      it "does not start the sampling loop" do
        cpu_and_wall_time_worker.start

        exception = try_wait_until(backoff: 0.01) { cpu_and_wall_time_worker.send(:failure_exception) }

        expect(exception.message).to include "pre-existing SIGPROF"
      end

      it "leaves the existing signal handler in place" do
        cpu_and_wall_time_worker.start

        try_wait_until(backoff: 0.01) { cpu_and_wall_time_worker.send(:failure_exception) }

        expect(described_class::Testing._native_current_sigprof_signal_handler).to be :other
      end

      it "logs a user-friendly warning message" do
        expect(Datadog.logger).to receive(:warn).with(/another profiler or gem is already using the SIGPROF signal/)

        cpu_and_wall_time_worker.start

        try_wait_until(backoff: 0.01) { cpu_and_wall_time_worker.send(:failure_exception) }
      end
    end

    context "sampling of active threads" do
      # This option makes sure our samples are taken via thread interruptions (and not via idle sampling).
      let(:options) { {**super(), skip_idle_samples_for_testing: true} }

      it "is able to sample to sample from the signal handler", :memcheck_valgrind_skip do
        start

        current_thread_samples = loop_until do
          samples_from_signal_handler = cpu_and_wall_time_worker.stats.fetch(:signal_handler_enqueued_sample)
          if samples_from_signal_handler > 0
            samples = samples_for_thread(samples_from_pprof_without_gc_and_overhead(recorder.serialize!), Thread.current)
            samples if samples.any?
          end
        end

        cpu_and_wall_time_worker.stop

        sample_count =
          current_thread_samples
            .map { |it| it.values.fetch(:"cpu-samples") }
            .reduce(:+)

        stats = cpu_and_wall_time_worker.stats

        expect(sample_count).to be > 0
        expect(stats.fetch(:trigger_sample_attempts)).to be >= stats.fetch(:signal_handler_enqueued_sample)

        # Validate that we actually tried to sample via thread interruption, and not other means
        expect(stats.fetch(:interrupt_thread_attempts)).to be > 0

        # Make sure we didn't accidentally use the `grab_gvl_and_sample` codepaths
        expect(stats.fetch(:trigger_simulated_signal_delivery_attempts)).to be 0
        expect(stats.fetch(:simulated_signal_delivery)).to be 0
      end
    end

    it "keeps statistics on how long sampling is taking" do
      start

      try_wait_until do
        recorder.serialize!
        cpu_and_wall_time_worker.stats.fetch(:cpu_sampled) > 0
      end

      cpu_and_wall_time_worker.stop

      stats = cpu_and_wall_time_worker.stats

      sampling_time_ns_min = stats.fetch(:cpu_sampling_time_ns_min)
      sampling_time_ns_max = stats.fetch(:cpu_sampling_time_ns_max)
      sampling_time_ns_total = stats.fetch(:cpu_sampling_time_ns_total)
      sampling_time_ns_avg = stats.fetch(:cpu_sampling_time_ns_avg)

      expect(sampling_time_ns_min).to be <= sampling_time_ns_max
      expect(sampling_time_ns_max).to be <= sampling_time_ns_total
      expect(sampling_time_ns_avg).to be >= sampling_time_ns_min
      expect(sampling_time_ns_max).to be < one_second_in_ns, "A single sample should not take longer than 1s, #{stats}"
    end

    it "profiler-internal threads flush themselves on stop" do
      start

      try_wait_until do
        recorder.serialize!
        cpu_and_wall_time_worker.stats.fetch(:cpu_sampled) > 0
      end

      worker_thread = cpu_and_wall_time_worker.instance_variable_get(:@worker_thread)
      idle_helper = cpu_and_wall_time_worker.instance_variable_get(:@idle_sampling_helper)
      idle_helper_thread = idle_helper.instance_variable_get(:@worker_thread)

      # Drain all existing samples
      recorder.serialize!

      cpu_and_wall_time_worker.stop

      # The final serialize should include samples for both profiler-internal threads,
      # recorded by the threads themselves before exiting
      all_samples = samples_from_pprof(recorder.serialize!)
      expect(samples_for_thread(all_samples, worker_thread)).to_not be_empty
      expect(samples_for_thread(all_samples, idle_helper_thread)).to_not be_empty
    end

    context "with allocation profiling enabled" do
      # We need this otherwise allocations_during_sample will never change
      let(:allocation_profiling_enabled) { true }

      it "does not allocate Ruby objects during the regular operation of sampling" do
        # The intention of this test is to warn us if we accidentally trigger object allocations during "happy path" sampling.
        # Note that when something does go wrong during sampling, we do allocate exceptions (and then raise them).

        start
        # Ensure the per_thread_context TypedData wrapper is already allocated for the current Thread
        sample
        allocations_after_initial = cpu_and_wall_time_worker.stats.fetch(:allocations_during_sample)
        cpu_sampled_before = cpu_and_wall_time_worker.stats.fetch(:cpu_sampled)

        # `allocations_during_sample` only counts allocations that happen while the `during_sample` flag is set, and
        # that flag is set exclusively by the worker's own sampling path (SIGPROF -> postponed job). The warmup
        # `sample` above bypasses that flag, so we must wait for the worker to take at least one real sample through
        # its own path before checking; otherwise this test passes without ever exercising the sampling hot path
        # while allocations are being counted. (`cpu_sampled` only increases on that path.)
        try_wait_until do
          recorder.serialize! # drain accumulated samples while we wait
          cpu_and_wall_time_worker.stats.fetch(:cpu_sampled) > cpu_sampled_before
        end

        cpu_and_wall_time_worker.stop

        stats = cpu_and_wall_time_worker.stats

        expect(stats.fetch(:allocations_during_sample)).to be(allocations_after_initial)
      end
    end

    it "records garbage collection cycles" do
      start

      described_class::Testing._native_trigger_sample

      5.times do
        Thread.pass
        GC.start
        Thread.pass
      end

      cpu_and_wall_time_worker.stop

      all_samples = samples_from_pprof(recorder.serialize!)

      gc_sample = all_samples.find { |sample| sample.labels[:"gc cause"] == "GC.start()" }

      expect(gc_sample.labels).to match a_hash_including(
        state: "had cpu",
        "thread id": "GC",
        "thread name": "Garbage Collection",
        event: "gc",
        "gc reason": an_instance_of(String),
        "gc cause": "GC.start()",
        "gc type": "major",
      )
      expect(gc_sample.locations.first.path).to eq "Garbage Collection"
    end

    context "when the background thread dies without cleaning up (after Ruby forks)" do
      it "allows the CpuAndWallTimeWorker to be restarted" do
        start

        expect_in_fork do
          cpu_and_wall_time_worker.start
          wait_until_running
        end
      end

      it "allows a different instance of the CpuAndWallTimeWorker to be started" do
        start

        expect_in_fork do
          another_instance = build_another_instance
          another_instance.start

          another_instance.wait_until_running
        end
      end

      it "disables the existing gc_tracepoint before starting another CpuAndWallTimeWorker" do
        start

        expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to be_enabled

        expect_in_fork do
          another_instance = build_another_instance
          another_instance.start

          another_instance.wait_until_running

          expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to_not be_enabled
          expect(described_class::Testing._native_gc_tracepoint(another_instance)).to be_enabled
        end
      end
    end

    context "when main thread is sleeping but a background thread is working", :memcheck_valgrind_skip do
      let(:ready_queue) { Queue.new }
      let(:background_thread) do
        Thread.new do
          ready_queue << true
          i = 0
          loop { (i = (i + 1) % 2) }
        end
      end

      after do
        unless RSpec.current_example.skipped?
          background_thread.kill
          background_thread.join
        end
      end

      it "is able to sample even when the main thread is sleeping" do
        skip "TODO: This test is flaky on macOS" if PlatformHelpers.mac?

        background_thread
        ready_queue.pop

        start
        wait_until_running

        sleep 0.1

        cpu_and_wall_time_worker.stop
        background_thread.kill

        result = samples_for_thread(samples_from_pprof_without_gc_and_overhead(recorder.serialize!), Thread.current)
        sample_count = result.map { |it| it.values.fetch(:"cpu-samples") }.reduce(:+)

        stats = cpu_and_wall_time_worker.stats

        trigger_sample_attempts = stats.fetch(:trigger_sample_attempts)
        signal_handler_enqueued_sample = stats.fetch(:signal_handler_enqueued_sample)

        expect(signal_handler_enqueued_sample.to_f / trigger_sample_attempts).to (be >= 0.6),
          "Expected at least 60% of signals to be delivered to correct thread (#{stats})"

        # Sanity checking

        # We're currently targeting 100 samples per second, so 5 in 100ms is a conservative approximation that hopefully
        # will not cause flakiness.
        # If this turns out to be flaky due to the dynamic sampling rate mechanism, it can be disabled like we do for
        # the test below.
        expect(sample_count).to be >= 5, "sample_count: #{sample_count}, stats: #{stats}"
        expect(trigger_sample_attempts).to be >= sample_count
      end

      context "when GVL profiling is enabled" do
        before { skip_if_gvl_profiling_not_supported(self) }

        let(:gvl_profiling_enabled) { true }

        let(:ready_queue_2) { Queue.new }
        let(:background_thread_affected_by_gvl_contention) do
          Thread.new do
            ready_queue_2 << true
            loop { Thread.pass }
          end
        end

        after do
          background_thread_affected_by_gvl_contention.kill
          background_thread_affected_by_gvl_contention.join
        end

        it "records Waiting for GVL samples" do
          skip "TODO: This test is flaky on macOS" if PlatformHelpers.mac?

          background_thread_affected_by_gvl_contention
          ready_queue_2.pop

          start
          wait_until_running

          background_thread
          ready_queue.pop

          sleep 0.2

          threads = Thread.list

          cpu_and_wall_time_worker.stop

          background_thread.kill
          background_thread_affected_by_gvl_contention.kill

          samples = samples_for_thread(
            samples_from_pprof_without_gc_and_overhead(recorder.serialize!),
            background_thread_affected_by_gvl_contention,
          ).sort_by { |s| s.labels.fetch(:end_timestamp_ns) }

          thread_activity_time =
            samples
              .group_by { |s| s.labels[:state] }
              .map { |state, state_samples| [state, state_samples.sum { |s| s.values.fetch(:"wall-time") }] }.to_h

          # The background_thread_affected_by_gvl_contention starts BEFORE the profiler, and real contention only
          # begins once background_thread starts competing for the GVL. Until then the profiler cannot categorize the
          # thread's state: GVL waits below waiting_for_gvl_threshold_ns are reported as "unknown", and a sliver of
          # CPU in a sampling window is enough to label it "had cpu".
          #
          # So that the below assertions make sense (and are not flaky), we drop everything before the first
          # "waiting for gvl" sample from our consideration

          missed_by_profiler_time =
            samples
              .take_while { |sample| sample.labels[:state] != "waiting for gvl" }
              .sum { |sample| sample.values.fetch(:"wall-time") }

          total_time = samples.sum { |sample| sample.values.fetch(:"wall-time") } - missed_by_profiler_time
          waiting_for_gvl_samples = samples.select { |sample| sample.labels[:state] == "waiting for gvl" }
          waiting_for_gvl_time = waiting_for_gvl_samples.sum { |sample| sample.values.fetch(:"wall-time") }

          debug_failures = {
            thread_activity_time: thread_activity_time,
            missed_by_profiler_time: missed_by_profiler_time,
            total_time: total_time,
            waiting_for_gvl_time: waiting_for_gvl_time,
            sample_states: samples.map { |s| s.labels[:state] },
            samples: samples.map { |s| [s.values, s.labels] },
            threads: threads.map { |t| [t.inspect, t.object_id] },
          }

          # The background thread should spend almost all of its time waiting to run (since when it gets to run
          # it just passes and starts waiting)

          # This test should run for at least 200ms, which is how long we sleep for
          # but if the profiler misses a whole thread scheduling cycle, we adjust the expectation.
          # This isn't great, but measuring/causing this kind of effect end-to-end without making the spec really slow
          # is tricky.
          if missed_by_profiler_time < 100_000_000
            expect(total_time).to be >= 200_000_000,
              "Expected total_time to be >= 200ms, debug_failures: #{debug_failures}"
          else
            expect(total_time).to be >= 100_000_000,
              "Expected total_time to be >= 100ms, debug_failures: #{debug_failures}"
          end

          expect(waiting_for_gvl_time).to be < total_time,
            "Expected #{waiting_for_gvl_time} to be < #{total_time}, debug_failures: #{debug_failures}"
          expect(waiting_for_gvl_time).to be_within(5).percent_of(total_time),
            "Expected waiting_for_gvl_time to be close to total_time, debug_failures: #{debug_failures}"

          expect(cpu_and_wall_time_worker.stats).to match(
            hash_including(
              after_gvl_running: be > 0,
              gvl_sampling_time_ns_min: be >= 0,
              gvl_sampling_time_ns_max: be > 0,
              gvl_sampling_time_ns_total: be > 0,
              gvl_sampling_time_ns_avg: be > 0,
              gvl_waiting_time_ns_total: be > 0,
            ),
          )
        end

        context "when 'Waiting for GVL' periods are below waiting_for_gvl_threshold_ns" do
          let(:waiting_for_gvl_threshold_ns) { one_second_in_ns }

          it "does not trigger extra samples due to GVL wait duration" do
            background_thread_affected_by_gvl_contention
            ready_queue_2.pop

            start
            wait_until_running

            sleep 0.1
            background_thread_affected_by_gvl_contention.kill

            cpu_and_wall_time_worker.stop

            # Note: There may still be "Waiting for GVL" samples in the output, but these samples will come from the
            # periodic cpu/wall-sampling, not samples directly triggered by the end of a "Waiting for GVL" period.

            expect(cpu_and_wall_time_worker.stats.fetch(:gvl_dont_sample)).to be > 0

            # after_gvl_running may be > 0 due to skip-recovery samples (was_skipped_at_last_sample),
            # but gvl_dont_sample being > 0 confirms the GVL wait threshold is working correctly.
            expect(cpu_and_wall_time_worker.stats).to match(
              hash_including(
                gvl_waiting_time_ns_total: be >= 0,
              ),
            )
          end
        end
      end
    end

    context "when all threads are sleeping (no thread holds the Global VM Lock)" do
      let(:options) { {dynamic_sampling_rate_enabled: false} }

      before do
        expect(Datadog.logger).to receive(:warn).with(/dynamic sampling rate disabled/)
        expect(Datadog::Core::Telemetry::Logger).to receive(:error).with(/dynamic sampling rate disabled/)
        skip "TODO: Investigate why this test is broken on macOS" if PlatformHelpers.mac?
      end

      it "is able to sample even when all threads are sleeping" do
        start
        wait_until_running

        sleep 0.2

        cpu_and_wall_time_worker.stop

        all_samples = samples_from_pprof_without_gc_and_overhead(recorder.serialize!)
        result = samples_for_thread(all_samples, Thread.current)
        sample_count = result.map { |it| it.values.fetch(:"cpu-samples") }.reduce(:+)

        stats = cpu_and_wall_time_worker.stats
        debug_failures = {thread_list: Thread.list, all_samples: all_samples}

        trigger_sample_attempts = stats.fetch(:trigger_sample_attempts)
        simulated_signal_delivery = stats.fetch(:simulated_signal_delivery)

        expect(simulated_signal_delivery.to_f / trigger_sample_attempts).to (be >= 0.8),
          "Expected at least 80% of signals to be simulated, stats: #{stats}, debug_failures: #{debug_failures}"

        # Sanity checking

        # We're currently targeting 100 samples per second (aka ~20 in the 0.2 period above), so expecting 8 samples
        # will hopefully not cause flakiness. But this test has been flaky in the past so... Ping @ivoanjo if it happens
        # again.
        #
        expect(sample_count).to be >= 8, "sample_count: #{sample_count}, stats: #{stats}, debug_failures: #{debug_failures}"

        if RubyVersion.is?(">= 3.3")
          expect(trigger_sample_attempts).to be >= sample_count
        else
          # @ivoanjo: We've seen this assertion become flaky once in CI for Ruby 3.1, where
          # `trigger_sample_attempts` was 20 and `sample_count` was 21. This is unexpected since (at time of writing)
          # we always increment the counter before triggering a sample, so this should not be possible.
          #
          # After some head scratching, I'm convinced we might have seen another variant of the issue in
          # https://bugs.ruby-lang.org/issues/19991, going something like:
          # 1. There was an existing postponed job unrelated to profiling for execution
          # 2. Ruby dequeues the existing postponed job, but before it can be executed
          # 3. ...our signal arrives, and our call to `rb_postponed_job_register_one` clobbers the existing job
          # 4. Ruby then proceeds to execute what it thinks is the correct job, but it actually has been clobbered
          #    and it triggers a profiler sample
          # 5. Then Ruby notices there's a new job to execute, and triggers the profiler sample again
          # And both samples are taken because this test runs without dynamic sampling rate.
          #
          # To avoid the flakiness, I've added a dummy margin here but... yeah in practice this can happen as many times
          # as we try to sample.
          margin = 1
          expect(trigger_sample_attempts).to (be >= (sample_count - margin)),
            "sample_count: #{sample_count}, stats: #{stats}, debug_failures: #{debug_failures}"
        end
      end
    end

    context "when using the no signals workaround" do
      let(:no_signals_workaround_enabled) { true }

      it "always simulates signal delivery" do
        start

        all_samples = try_wait_until do
          samples = samples_from_pprof_without_gc_and_overhead(recorder.serialize!)
          samples if samples_for_thread(samples, Thread.current).any?
        end

        cpu_and_wall_time_worker.stop

        sample_count =
          samples_for_thread(all_samples, Thread.current)
            .map { |it| it.values.fetch(:"cpu-samples") }
            .reduce(:+)

        # Since we're reading the stats AFTER the worker is stopped, we expect a consistent view, as otherwise we
        # would have races (e.g. the stats could be changing as we're trying to read them, since it's on a background
        # thread that doesn't hold the Global VM Lock while mutating some of these values)
        stats = cpu_and_wall_time_worker.stats
        trigger_sample_attempts = stats.fetch(:trigger_sample_attempts)

        expect(sample_count).to be > 0
        expect(stats).to(
          match(
            a_hash_including(
              trigger_simulated_signal_delivery_attempts: trigger_sample_attempts,
              simulated_signal_delivery: trigger_sample_attempts,
              signal_handler_enqueued_sample: trigger_sample_attempts,
            ),
          ),
          "**If you see this test flaking, please report it to @ivoanjo!**\n\n" \
          "sample_count: #{sample_count}, samples: #{all_samples}",
        )
      end
    end

    context "when allocation profiling is enabled" do
      let(:allocation_profiling_enabled) { true }
      let(:test_num_allocated_object) { 123 }
      # Explicitly disable dynamic sampling in these tests so we can deterministically verify
      # sample counts.
      let(:options) { {dynamic_sampling_rate_enabled: false} }

      before do
        allow(Datadog.logger).to receive(:warn)
        allow(Datadog.logger).to receive(:warn).with(/dynamic sampling rate disabled/)
      end

      it "records allocated objects" do
        stub_const("CpuAndWallTimeWorkerSpec::TestStruct", Struct.new(:foo))

        start

        test_num_allocated_object.times { CpuAndWallTimeWorkerSpec::TestStruct.new }
        allocation_line = __LINE__ - 1

        cpu_and_wall_time_worker.stop

        allocation_sample =
          samples_for_thread(samples_from_pprof(recorder.serialize!), Thread.current)
            .find { |s| s.labels[:"allocation class"] == "CpuAndWallTimeWorkerSpec::TestStruct" }

        expect(allocation_sample.values).to include("alloc-samples": test_num_allocated_object)
        # For Ruby 4 onwards, new is inlined into the bytecode of the caller and there's no "new"
        # frame at the top of the stack, see https://github.com/ruby/ruby/pull/13080
        expect(RubyVersion.is?(">= 4") ? allocation_sample.locations[0] : allocation_sample.locations[1])
          .to match(have_attributes(label: "<top (required)> (block)", path: __FILE__, lineno: allocation_line))
      end

      context "with dynamic_sampling_rate_enabled" do
        let(:options) { {dynamic_sampling_rate_enabled: true} }

        it "keeps statistics on how allocation sampling is doing" do
          stub_const("CpuAndWallTimeWorkerSpec::TestStruct", Struct.new(:foo))

          start

          test_num_allocated_object.times { CpuAndWallTimeWorkerSpec::TestStruct.new }

          cpu_and_wall_time_worker.stop

          stats = cpu_and_wall_time_worker.stats

          sampled = stats.fetch(:allocation_sampled)
          skipped = stats.fetch(:allocation_skipped)
          effective_rate = stats.fetch(:allocation_effective_sample_rate)
          sampling_time_ns_min = stats.fetch(:allocation_sampling_time_ns_min)
          sampling_time_ns_max = stats.fetch(:allocation_sampling_time_ns_max)
          sampling_time_ns_total = stats.fetch(:allocation_sampling_time_ns_total)
          sampling_time_ns_avg = stats.fetch(:allocation_sampling_time_ns_avg)

          expect(sampled).to be > 0
          expect(skipped).to be > 0
          expect(effective_rate).to be > 0
          expect(effective_rate).to be < 1
          expect(sampling_time_ns_min).to be <= sampling_time_ns_max
          expect(sampling_time_ns_max).to be <= sampling_time_ns_total
          expect(sampling_time_ns_avg).to be >= sampling_time_ns_min
          expect(sampling_time_ns_max).to be < one_second_in_ns, "A single sample should not take longer than 1s, #{stats}"
        end

        # When large numbers of objects are allocated, the dynamic sampling rate kicks in, and we don't sample every
        # object.
        # We then assign a weight to every sample to compensate for this; to avoid bias, we have a limit on this weight,
        # and we clamp it if it goes over the limit.
        # But the total amount of allocations recorded should match the number we observed, and thus we record the
        # remainder above the clamped value as a separate "Skipped Samples" step.
        context "with a high allocation rate", :memcheck_valgrind_skip do
          let(:options) { {**super(), dynamic_sampling_rate_overhead_target_percentage: 0.1} }
          let(:thread_that_allocates_as_fast_as_possible) { Thread.new { loop { BasicObject.new } } }

          after do
            thread_that_allocates_as_fast_as_possible.kill
            thread_that_allocates_as_fast_as_possible.join
          end

          it "records skipped allocation samples when weights are clamped" do
            start

            # Trigger thread creation
            thread_that_allocates_as_fast_as_possible

            allocation_samples = try_wait_until do
              samples = samples_from_pprof(recorder.serialize!).select { |it| it.values[:"alloc-samples"] > 0 }
              samples if samples.any? { |it| it.labels[:"thread name"] == "Skipped Samples" }
            end

            # Stop thread earlier, since it will slow down the Ruby VM
            thread_that_allocates_as_fast_as_possible.kill
            thread_that_allocates_as_fast_as_possible.join

            cpu_and_wall_time_worker.stop

            expect(allocation_samples).to_not be_empty
          end
        end
      end

      context "when sampling optimized Ruby strings" do
        # Regression test: Some internal Ruby classes use a `rb_str_tmp_frozen_acquire` function which allocates a
        # weird "intermediate" string object that has its class pointer set to 0.
        #
        # When such an object gets sampled, we need to take care not to try to resolve its class name.
        #
        # In practice, this test is actually validating behavior of the `ThreadContext` collector, but we can only
        # really trigger this situation when using the allocation tracepoint, which lives in the `CpuAndWallTimeWorker`.
        it "does not crash" do
          start

          expect(Time.now.strftime(+"Potato")).to_not be nil
        end
      end

      context "T_IMEMO internal VM objects" do
        let(:something_that_triggers_creation_of_imemo_objects) do
          eval("proc { def self.foo; rand; end; foo }.call", binding, __FILE__, __LINE__)
        end

        context "on Ruby 2.x" do
          before { skip "Behavior only applies on Ruby 2.x" unless RubyVersion.is?("< 3") }

          it "records internal VM objects, not including their specific kind" do
            start

            something_that_triggers_creation_of_imemo_objects

            cpu_and_wall_time_worker.stop

            imemo_samples =
              samples_for_thread(samples_from_pprof(recorder.serialize!), Thread.current)
                .select { |s| s.labels.fetch(:"allocation class", "") == "(VM Internal, T_IMEMO)" }

            expect(imemo_samples.size).to be >= 1 # We should always get some T_IMEMO objects
          end
        end

        context "on Ruby 3+" do
          before { skip "Behavior only applies on Ruby 3+" if RubyVersion.is?("< 3") }

          it "records internal VM objects, including their specific kind" do
            start

            something_that_triggers_creation_of_imemo_objects

            cpu_and_wall_time_worker.stop

            imemo_samples =
              samples_for_thread(samples_from_pprof(recorder.serialize!), Thread.current)
                .select { |s| s.labels.fetch(:"allocation class", "").start_with?("(VM Internal, T_IMEMO") }

            expect(imemo_samples.size).to be >= 1 # We should always get some T_IMEMO objects

            # To avoid coupling too much on VM internals we check that at each of the found allocation classes are
            # a known member of the imemo_type enum (even if we don't exactly match on which one)
            expect(imemo_samples.map { |s| s.labels.fetch(:"allocation class") }).to all(
              match(
                /(env|cref|svar|throw_data|ifunc|memo|ment|iseq|tmpbuf|ast|parser_strterm|callinfo|callcache|constcache|fields)/,
              ),
            )
          end
        end
      end
    end

    context "when allocation sampling is disabled" do
      let(:allocation_profiling_enabled) { false }

      it "does not record allocations" do
        stub_const("CpuAndWallTimeWorkerSpec::TestStruct", Struct.new(:foo))

        start

        123.times { CpuAndWallTimeWorkerSpec::TestStruct.new }

        cpu_and_wall_time_worker.stop

        expect(samples_from_pprof(recorder.serialize!).map(&:values)).to all(include("alloc-samples": 0))
      end
    end

    context "when heap profiling is enabled" do
      let(:allocation_profiling_enabled) { true }
      let(:heap_profiling_enabled) { true }
      let(:test_num_allocated_object) { 123 }
      # Explicitly disable dynamic sampling in these tests so we can deterministically verify
      # sample counts.
      let(:options) { {dynamic_sampling_rate_enabled: false} }

      before do
        allow(Datadog.logger).to receive(:warn)
        expect(Datadog.logger).to receive(:warn).with(/dynamic sampling rate disabled/)

        skip "Heap profiling is only supported on Ruby >= 3.1" unless RubyVersion.is?(">= 3.1")
      end

      after do |example|
        # This is here to facilitate troubleshooting when this test fails. Otherwise
        # it's very hard to understand what may be happening.
        if example.exception
          cpu_and_wall_time_worker.stop

          puts("Heap recorder debugging info: #{Datadog::Profiling::StackRecorder::Testing._native_debug_heap_recorder(recorder).inspect}")
        end
      end

      it "records live heap objects" do
        stub_const("CpuAndWallTimeWorkerSpec::TestStruct", Struct.new(:foo))

        start

        live_objects = Array.new(test_num_allocated_object)

        test_num_allocated_object.times { |i| live_objects[i] = CpuAndWallTimeWorkerSpec::TestStruct.new }
        allocation_line = __LINE__ - 1

        # Force a GC to happen here to ensure all the live_objects have age > 0.
        # Otherwise they wouldn't show up in the serialized pprof below
        GC.start

        cpu_and_wall_time_worker.stop

        current_method_name = caller_locations(0, 1).first.base_label

        # We can't just use find here because samples might have different gc age labels
        # if a gc happens to run in the middle of this test. Thus, we'll have to sum up
        # together the values of all matching samples.
        relevant_samples = samples_from_pprof(recorder.serialize!).select do |sample|
          # From Ruby 4 onwards, new is inlined into the bytecode of the caller and there's no "new"
          # frame at the top of the stack, see https://github.com/ruby/ruby/pull/13080
          allocation_trigger_frame = RubyVersion.is?(">= 4") ? sample.locations[0] : sample.locations[1]
          next unless allocation_trigger_frame

          allocation_trigger_frame.lineno == allocation_line &&
            allocation_trigger_frame.path == __FILE__ &&
            allocation_trigger_frame.label == "#{current_method_name} (block)" &&
            sample.labels[:"allocation class"] == "CpuAndWallTimeWorkerSpec::TestStruct" &&
            (sample.values[:"heap-live-samples"] || 0) > 0
        end

        total_samples = relevant_samples.map { |sample| sample.values[:"heap-live-samples"] || 0 }.reduce(:+)
        total_size = relevant_samples.map { |sample| sample.values[:"heap-live-size"] || 0 }.reduce(:+)

        expect(total_samples).to eq test_num_allocated_object

        # Each of the test_num_allocated_object structs is 40 bytes before Ruby 4.1 and 32 bytes on Ruby 4.1+.
        # Keep these values hardcoded so we notice size changes.
        expected_size_of_object = RubyVersion.is?(">= 4.1") ? 32 : 40

        expect(total_size).to eq test_num_allocated_object * expected_size_of_object
      end

      context "internal VM objects" do
        let(:something_that_triggers_creation_of_imemo_objects) do
          eval("proc { def self.foo; rand; end; foo }.call", binding, __FILE__, __LINE__)
        end

        # Internal objects are skipped by the heap profiler (see
        # `heap_recorder_record_allocation()`) because tracking
        # them would mean adding them to a `ObjectSpace::WeakMap`, which is not safe. They are still allocation
        # sampled, as that is safe and useful.
        it "records them as allocation samples but never as heap samples" do
          start

          something_that_triggers_creation_of_imemo_objects

          # Force a GC so that any tracked object would be old enough to show up in the heap profile
          GC.start

          cpu_and_wall_time_worker.stop

          internal_samples = samples_from_pprof(recorder.serialize!).select do |sample|
            sample.labels.fetch(:"allocation class", "").start_with?("(VM Internal")
          end

          # Guard against this passing just because no internal object was sampled at all
          expect(internal_samples).to_not be_empty
          expect(internal_samples.map { |sample| sample.values[:"alloc-samples"] || 0 }.sum).to be > 0

          expect(internal_samples.map { |sample| sample.values[:"heap-live-samples"] || 0 }.sum).to eq 0
          expect(internal_samples.map { |sample| sample.values[:"heap-live-size"] || 0 }.sum).to eq 0
        end
      end

      describe "heap cleanup after GC" do
        let(:options) { {dynamic_sampling_rate_enabled: false} }

        let(:cleared_record_id) do
          stub_const("CpuAndWallTimeWorkerSpec::TestStruct", Struct.new(:foo))

          start

          # Force a full GC to make sure there's no incremental GC going on at this point
          GC.start

          test_object = CpuAndWallTimeWorkerSpec::TestStruct.new
          # The allocation went through the real tracepoint, so we need to ask the recorder which id it handed out
          test_record_id = Datadog::Profiling::StackRecorder::Testing._native_record_id_for(recorder, test_object)

          expect(test_record_id).to_not be_nil

          # Let's replace the test_object reference with another object, so that the original one can be GC'd
          test_object = Object.new # rubocop:disable Lint/UselessAssignment

          # Force an update to happen on the next GC
          Datadog::Profiling::StackRecorder::Testing._native_heap_recorder_reset_last_update(recorder)

          GC.start

          test_record_id
        end

        context "when gc_profiling_enabled is enabled" do
          let(:gc_profiling_enabled) { true }

          context "when heap_clean_after_gc_enabled is enabled in the recorder" do
            let(:stack_recorder_options) { {**super(), heap_clean_after_gc_enabled: true} }

            it "removes live heap objects after GCs" do
              expect(
                Datadog::Profiling::StackRecorder::Testing._native_is_object_recorded?(recorder, cleared_record_id),
              ).to be false
            end
          end

          context "when heap_clean_after_gc_enabled is disabled in the recorder" do
            let(:stack_recorder_options) { {**super(), heap_clean_after_gc_enabled: false} }

            it "does not remove live heap objects after GCs" do
              expect(
                Datadog::Profiling::StackRecorder::Testing._native_is_object_recorded?(recorder, cleared_record_id),
              ).to be true
            end
          end
        end

        context "when GC profiling is disabled" do
          let(:gc_profiling_enabled) { false }

          it "does not remove live heap objects after minor GCs" do
            # The object is still being tracked!
            expect(
              Datadog::Profiling::StackRecorder::Testing._native_is_object_recorded?(recorder, cleared_record_id),
            ).to be true

            # Sanity checking: It stops being tracked after a serialization, proving it was indeed dead, we just hadn't
            # updated our state yet
            recorder.serialize!
            expect(
              Datadog::Profiling::StackRecorder::Testing._native_is_object_recorded?(recorder, cleared_record_id),
            ).to be false
          end
        end
      end
    end

    context "when heap profiling is disabled" do
      let(:heap_profiling_enabled) { false }

      it "does not record heap samples" do
        stub_const("CpuAndWallTimeWorkerSpec::TestStruct", Struct.new(:foo))

        start

        123.times { CpuAndWallTimeWorkerSpec::TestStruct.new }

        cpu_and_wall_time_worker.stop

        expect(samples_from_pprof(recorder.serialize!).select { |s| s.values.key?(:"heap-live-samples") }).to be_empty
      end
    end

    describe "sampling from signal handler", :memcheck_valgrind_skip do
      let(:options) { {dynamic_sampling_rate_enabled: false} }

      let(:sample_count) do
        samples_for_thread(samples_from_pprof_without_gc_and_overhead(recorder.serialize!), Thread.current)
          .map { |it| it.values.fetch(:"cpu-samples") }.reduce(:+)
      end
      let(:signal_handler_prepared_sample) { cpu_and_wall_time_worker.stats.fetch(:signal_handler_prepared_sample) }
      let(:signal_handler_enqueued_sample) { cpu_and_wall_time_worker.stats.fetch(:signal_handler_enqueued_sample) }

      before do
        allow(Datadog.logger).to receive(:warn).with(/dynamic sampling rate disabled/)
        allow(Datadog::Core::Telemetry::Logger).to receive(:error).with(/dynamic sampling rate disabled/)

        skip_if_signal_handler_sampling_not_supported

        GC.start

        begin
          # The expectations below compare number of enqueued samples with actual samples. To avoid flakiness from a
          # slow GC in the middle of the test causing less samples than expected to be taken (since we only sample after
          # GC ends), we disable GC during the test setup.
          # (Note for future changes: Be careful with what you do with GC disabled!)
          GC.disable

          start

          loop_until(check_condition_every_seconds: 0.01) { cpu_and_wall_time_worker.stats.fetch(:signal_handler_enqueued_sample) >= 20 }

          cpu_and_wall_time_worker.stop
        ensure
          GC.enable
        end

        expect(sample_count).to be > 0
        expect(sample_count).to be_within(20).percent_of(signal_handler_enqueued_sample)
      end

      context "when signal handler sampling is enabled" do
        let(:sighandler_sampling_enabled) { true }

        it "prepares samples in the signal handler" do
          expect(signal_handler_prepared_sample).to be > 0
          expect(signal_handler_prepared_sample).to be_within(20).percent_of(signal_handler_enqueued_sample)
        end
      end

      context "when signal handler sampling is disabled" do
        let(:sighandler_sampling_enabled) { false }

        it "does not prepare samples in the signal handler" do
          expect(signal_handler_prepared_sample).to be 0
        end
      end

      def skip_if_signal_handler_sampling_not_supported
        return unless sighandler_sampling_enabled

        if RubyVersion.is?("< 3.2.5") ||
            RubyVersion.is?(">= 3.3", "< 3.3.4")
          # In practice, many older Rubies are OK to sample from the signal handler, but for the purposes of testing
          # this is a safe simplification (these versions all include https://github.com/ruby/ruby/pull/11036)
          skip "Not safe to enable signal handler sampling on Ruby < 3.2.5 / Ruby < 3.3.4"
        end
      end
    end

    context "Process::Waiter crash regression tests" do
      # On Ruby 2.5 and 2.6, there's a crash when accessing instance variables of the `process_waiter_thread`,
      # see https://bugs.ruby-lang.org/issues/17807 .
      #
      # In those Ruby versions, there's a very special subclass of `Thread` called `Process::Waiter` that causes VM
      # crashes whenever something tries to read its instance or thread variables. This subclass of thread only
      # shows up when the `Process.detach` API gets used.
      #
      # @ivoanjo: This affected the old profiler at some point (but never affected the new profiler), but I think
      # it's useful to keep around so that we don't regress if we decide to start reading/writing some
      # info to thread objects to implement some future feature.
      it "can sample an instance of Process::Waiter without crashing" do
        forked_process = fork { sleep }
        process_waiter_thread = Process.detach(forked_process)

        start

        all_samples = try_wait_until do
          samples = samples_from_pprof_without_gc_and_overhead(recorder.serialize!)
          samples if samples_for_thread(samples, process_waiter_thread)&.first&.locations&.any?
        end

        cpu_and_wall_time_worker.stop

        sample = samples_for_thread(all_samples, process_waiter_thread).first

        expect(sample.locations.first.path).to eq "In native code"

        Process.kill("TERM", forked_process)
        process_waiter_thread.join
      end
    end

    context "GC stress enabled integration test", :memcheck_valgrind_skip do
      before do
        unless ENV["DATADOG_GEM_CI"] == "true"
          skip "Test is slow so we only run it with DATADOG_GEM_CI=true"
        end
      end

      # Make sure the profiler doesn't skip samples during GC.stress
      let(:options) { {dynamic_sampling_rate_enabled: false} }
      let(:allocation_profiling_enabled) { true }
      let(:allocation_counting_enabled) { true }
      let(:heap_profiling_enabled) { RubyVersion.is?(">= 3.1") }
      let(:gvl_profiling_enabled) { RubyVersion.is?(">= 3.2") }
      let(:sighandler_sampling_enabled) do
        !(RubyVersion.is?("< 3.2.5") || RubyVersion.is?(">= 3.3", "< 3.3.4"))
      end

      it "runs the profiler successfully" do
        on_failure_proc_called = false
        cpu_and_wall_time_worker # pre-create instances before enabling stress

        GC.stress = true
        begin
          cpu_and_wall_time_worker.start(on_failure_proc: proc { on_failure_proc_called = true })
          cpu_and_wall_time_worker.wait_until_running(timeout_seconds: 30)

          10.times { |i| i.to_s }
          recorder.serialize!
          10.times { |i| i.to_s }

          cpu_and_wall_time_worker.stop
          profile = recorder.serialize!
        ensure
          GC.stress = false
        end

        expect(on_failure_proc_called).to(
          be(false),
          -> {
            failure_exception = cpu_and_wall_time_worker.send(:failure_exception)
            "Profiler failed to run cleanly, failure_exception: #{failure_exception.inspect}\n" \
              "#{failure_exception&.backtrace&.join("\n")}"
          },
        )

        samples = samples_from_pprof(profile).select do |sample|
          sample.locations.any? { |location| location.path == __FILE__ }
        end
        expect(samples.map(&:values)).to include(include("alloc-samples": be > 0))
      end
    end

    context "when the _native_sampling_loop terminates with an exception" do
      it "calls the on_failure_proc" do
        expect(described_class).to receive(:_native_sampling_loop).and_raise(StandardError.new("Simulated error"))
        expect(Datadog.logger).to receive(:warn)
        expect(Datadog::Core::Telemetry::Logger).to receive(:report)

        proc_called = Queue.new

        cpu_and_wall_time_worker.start(on_failure_proc: proc { proc_called << true })

        proc_called.pop
      end
    end

    context "when restarting after having been stopped" do
      it "resets leftover per-thread state, so it's not attributed to the new session's samples" do
        # Seed state from sampling
        start
        try_wait_until do
          samples_for_thread(samples_from_pprof_without_gc_and_overhead(recorder.serialize!), Thread.current).any?
        end
        cpu_and_wall_time_worker.stop
        recorder.serialize!

        # Roll back the clock to make it really obvious if this is not cleaned up
        Datadog::Profiling::Collectors::ThreadContext::Testing
          ._native_apply_delta_to_time_at_previous_sample_ns(Thread.current, cpu_time: -(60 * 60 * one_second_in_ns))

        before_restart_ns = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond)
        cpu_and_wall_time_worker.start
        wait_until_running
        new_samples = try_wait_until do
          samples = samples_for_thread(samples_from_pprof_without_gc_and_overhead(recorder.serialize!), Thread.current)
          samples if samples.any?
        end
        cpu_and_wall_time_worker.stop
        elapsed_ns = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond) - before_restart_ns

        cpu_time_ns = new_samples.sum { |it| it.values.fetch(:"cpu-time") }
        expect(cpu_time_ns).to be <= elapsed_ns
      end
    end

    # This is a simplified end-to-end test; the ThreadContext has all the variants for otel gems, but
    # here we're only testing if `thread_context_collector_resolve_otel_span_key_may_lose_gvl` is getting called
    # correctly
    context "when a thread has an active otel span" do
      before do
        require "opentelemetry/sdk"
        require "opentelemetry-exporter-otlp"
      rescue LoadError
        skip "Test requires the opentelemetry-sdk and opentelemetry-exporter-otlp gems"
      end

      let(:thread_context_collector) { build_thread_context_collector(otel_context_enabled: :only) }
      let(:otel_tracer) do
        OpenTelemetry::SDK.configure
        OpenTelemetry.tracer_provider.tracer("datadog-profiling-test")
      end
      let(:ready_queue) { Queue.new }
      let(:background_thread) do
        Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
          otel_tracer.in_span("profiler.test") do |span|
            @otel_span_id = span.context.span_id.unpack1("Q>").to_i
            ready_queue << true
            sleep
          end
        end
      end

      after do
        unless RSpec.current_example.skipped?
          background_thread.kill
          background_thread.join
          OpenTelemetry.tracer_provider.shutdown
        end
      end

      it "includes the otel span ids in the samples for that thread" do
        allow(OpenTelemetry.logger).to receive(:error) # Silence "unable to export spans", we have no otlp endpoint

        background_thread
        ready_queue.pop

        start

        sample = try_wait_until do
          samples_for_thread(samples_from_pprof(recorder.serialize!), background_thread)
            .find { |it| it.labels.key?(:"span id") }
        end

        expect(sample.labels).to include("span id": @otel_span_id, "local root span id": @otel_span_id)
      end
    end
  end

  describe "Ractor safety" do
    before do
      skip "Behavior does not apply to current Ruby version" if RubyVersion.is?("< 3")

      # See native_extension_spec.rb for more details on the issues we saw on 3.0
      skip "Ruby 3.0 Ractors are too buggy to run this spec" if RubyVersion.is?(">= 3", "< 3.1")
    end

    shared_examples_for "does not trigger a sample" do |run_ractor|
      it "does not trigger a sample" do
        cpu_and_wall_time_worker.start
        wait_until_running

        run_ractor.call

        cpu_and_wall_time_worker.stop

        samples_from_ractor =
          samples_from_pprof(recorder.serialize!)
            .select { |it| it.labels[:"thread name"] == "background ractor" }

        expect(samples_from_ractor).to be_empty
      end
    end

    context "when called from a background ractor", ractors: true do
      # Even though we're not testing it explicitly, the GC profiling hooks can sometimes be called when running these
      # specs. Unfortunately, there's a VM crash in that case as well -- https://bugs.ruby-lang.org/issues/18464 --
      # so this must be disabled when interacting with Ractors.
      let(:gc_profiling_enabled) { false }
      # ...same thing for the tracepoint for allocation counting/profiling :(
      let(:allocation_profiling_enabled) { false }

      describe "handle_sampling_signal" do
        include_examples "does not trigger a sample",
          (
            proc do
              Ractor.new do
                Thread.current.name = "background ractor"
                Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_handle_sampling_signal
              end.yield_self { |r| RubyVersion.is?("< 4") ? r.take : r.value }
            end
          )
      end

      describe "sample_from_postponed_job" do
        include_examples "does not trigger a sample",
          (
            proc do
              Ractor.new do
                Thread.current.name = "background ractor"
                Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_sample_from_postponed_job
              end.yield_self { |r| RubyVersion.is?("< 4") ? r.take : r.value }
            end
          )
      end

      # @ivoanjo: I initially tried to also test the GC callbacks, but it gets a bit hacky to force the thread
      # context creation for the ractors, and then simulate a GC. (For instance -- how to prevent against the context
      # creation running in parallel with a regular sample?)
    end
  end

  describe "#stop" do
    subject(:stop) { cpu_and_wall_time_worker.stop }

    context "when called immediately after start" do
      it "stops the CpuAndWallTimeWorker" do
        cpu_and_wall_time_worker.start

        stop

        expect(described_class._native_is_running?(cpu_and_wall_time_worker)).to be false
      end
    end

    context "after starting" do
      before do
        skip_if_gvl_profiling_not_supported(self) if gvl_profiling_enabled

        cpu_and_wall_time_worker.start
        wait_until_running
      end

      it "shuts down the background thread" do
        stop

        expect(Thread.list.map(&:name)).to_not include(described_class.name)
      end

      it "replaces the profiling sigprof signal handler with an empty one" do
        stop

        expect(described_class::Testing._native_current_sigprof_signal_handler).to be :empty
      end

      it "disables the garbage collection tracepoint" do
        stop

        expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to_not be_enabled
      end

      it "leaves behind an empty SIGPROF signal handler" do
        stop

        # Without an empty SIGPROF signal handler (e.g. with no signal handler) the following command will make the VM
        # instantly terminate with a confusing "Profiling timer expired" message left behind. (This message doesn't
        # come from us -- it's the default message for an unhandled SIGPROF. Pretty confusing UNIX/POSIX behavior...)
        Process.kill("SIGPROF", Process.pid)
      end

      context "when GVL profiling is enabled" do
        let(:gvl_profiling_enabled) { true }

        it "disables the GVL profiling hook" do
          expect { stop }
            .to change { described_class::Testing._native_gvl_profiling_hook_active(cpu_and_wall_time_worker) }
            .from(true).to(false)
        end
      end
    end

    it "unblocks SIGPROF signal handling from the worker thread" do
      inner_ran = false

      expect(described_class).to receive(:_native_sampling_loop).and_wrap_original do |native, *args|
        native.call(*args)

        expect(described_class::Testing._native_is_sigprof_blocked_in_current_thread).to be false
        inner_ran = true
      end

      cpu_and_wall_time_worker.start
      wait_until_running

      stop

      expect(inner_ran).to be true
    end
  end

  describe "preparing a sample at GC exit" do
    before do
      cpu_and_wall_time_worker
      Datadog::Profiling::Collectors::ThreadContext::Testing._native_global_reset_per_thread_context(thread_context_collector)
      record_sample
      gc_event(:enter)
    end

    def request_sample_at_gc_exit
      described_class::Testing._native_request_prepare_on_gc_finish(cpu_and_wall_time_worker)
    end

    def gc_event(event, during_sample: false)
      described_class::Testing._native_on_gc_event(cpu_and_wall_time_worker, event, during_sample)
    end

    def record_sample
      Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample(thread_context_collector, false)
      samples_for_thread(samples_from_pprof_without_gc_and_overhead(recorder.serialize!), Thread.current).first
    end

    it "prepares a requested stack at GC exit" do
      request_sample_at_gc_exit
      gc_event(:exit)

      expect(record_sample.locations.first.label)
        .to eq("Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_on_gc_event")
    end

    it "does not prepare a stack without a request" do
      gc_event(:exit)

      expect(record_sample.locations.first.label)
        .to eq("Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample")
    end

    it "does not prepare a stack when already processing a sample" do
      request_sample_at_gc_exit
      gc_event(:exit, during_sample: true)

      expect(record_sample.locations.first.label)
        .to eq("Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample")
    end

    it "discards a late request from the previous GC step" do
      gc_event(:exit)
      request_sample_at_gc_exit
      gc_event(:enter)
      gc_event(:exit)

      expect(record_sample.locations.first.label)
        .to eq("Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample")
    end
  end

  describe "#reset_after_fork" do
    subject(:reset_after_fork) { cpu_and_wall_time_worker.reset_after_fork }

    let(:thread_context_collector) { build_thread_context_collector }
    let(:options) { {thread_context_collector: thread_context_collector} }

    before do
      skip_if_gvl_profiling_not_supported(self) if gvl_profiling_enabled

      # This is important -- the real #reset_after_fork must not be called concurrently with the worker running,
      # which we do in this spec to make it easier to test the reset_after_fork behavior
      allow(thread_context_collector).to receive(:reset_after_fork)

      cpu_and_wall_time_worker.start
      wait_until_running
    end

    after do
      cpu_and_wall_time_worker.stop
    end

    it "disables the gc_tracepoint" do
      expect { reset_after_fork }
        .to change { described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker).enabled? }
        .from(true).to(false)
    end

    context "when gvl_profiling_enabled is true" do
      let(:gvl_profiling_enabled) { true }

      it "disables the gvl profiling hook" do
        expect { reset_after_fork }
          .to change { described_class::Testing._native_gvl_profiling_hook_active(cpu_and_wall_time_worker) }
          .from(true).to(false)
      end
    end

    it "resets the CpuAndWallTime collector only after disabling the tracepoint" do
      expect(thread_context_collector).to receive(:reset_after_fork) do
        expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to_not be_enabled
      end

      reset_after_fork
    end

    it "resets all stats" do
      cpu_and_wall_time_worker.stop

      allow(thread_context_collector).to receive(:reset_after_fork).and_call_original
      reset_after_fork

      expect(cpu_and_wall_time_worker.stats).to match(
        {
          trigger_sample_attempts: 0,
          trigger_sample_extra_sleep: 0,
          trigger_simulated_signal_delivery_attempts: 0,
          simulated_signal_delivery: 0,
          signal_handler_enqueued_sample: 0,
          signal_handler_prepared_sample: 0,
          interrupt_thread_attempts: 0,
          cpu_sampled: 0,
          cpu_skipped: 0,
          cpu_effective_sample_rate: nil,
          cpu_sampling_time_ns_min: nil,
          cpu_sampling_time_ns_max: nil,
          cpu_sampling_time_ns_total: nil,
          cpu_sampling_time_ns_avg: nil,
          allocation_sampled: nil,
          allocation_skipped: nil,
          allocation_effective_sample_rate: nil,
          allocation_sampling_time_ns_min: nil,
          allocation_sampling_time_ns_max: nil,
          allocation_sampling_time_ns_total: nil,
          allocation_sampling_time_ns_avg: nil,
          allocation_sampler_snapshot: nil,
          allocations_during_sample: nil,
          after_gvl_running: 0,
          gvl_dont_sample: 0,
          gvl_sampling_time_ns_min: nil,
          gvl_sampling_time_ns_max: nil,
          gvl_sampling_time_ns_total: nil,
          gvl_sampling_time_ns_avg: nil,
          gvl_waiting_time_ns_total: nil,
          sample_count: 0,
          gc_samples: 0,
          gc_samples_missed_due_to_missing_context: 0,
          gc_samples_skipped_nothing_to_flush: 0,
          inactive_thread_samples_skipped: 0,
          profiler_thread_samples_skipped: 0,
        },
      )
    end
  end

  describe "._native_allocation_count" do
    subject(:_native_allocation_count) { described_class._native_allocation_count }

    context "when CpuAndWallTimeWorker has not been started" do
      it { is_expected.to be nil }
    end

    context "when CpuAndWallTimeWorker has been started" do
      before do
        cpu_and_wall_time_worker.start
        wait_until_running
      end

      after do
        cpu_and_wall_time_worker.stop
      end

      context "when allocation profiling and allocation counting is enabled" do
        let(:allocation_profiling_enabled) { true }
        let(:allocation_counting_enabled) { true }

        it "always returns a >= 0 value" do
          expect(described_class._native_allocation_count).to be >= 0
        end

        it "returns the exact number of allocations between two calls of the method" do
          # In rare situations (once every few thousand runs) we've witnessed this test failing with
          # more than 100 allocations being reported. With some extra debugging logs and callstack
          # dumps we've tracked the extra allocations to the calling of finalizers with complex
          # arguments (e.g. *rest args) which lead to the allocation of a temporary array.
          #
          # Finalizer usage isn't really a common thing in the Ruby stdlib. In fact, there are just
          # two places where we see them being used:
          # * Weakmaps - Not used by anything in this test suite and the actual finalizer function
          #              looks simple enough, receiving a single objid.
          # * Tempfiles - Used indirectly in some of tests in this suite through `expect_in_fork`.
          #               The finalizer functions are declared as `run(*args)` which would trigger
          #               the complex calling logic.
          #
          # Thus, in a test execution where those (or any other tests using Tempfiles) run first,
          # there's a small chance that a GC gets triggered in between the two
          # `_native_allocation_count` calls and contributes with unexpected Array allocations to
          # the allocation count. To prevent this, we'll explicitly disable GC around these checks.
          GC.disable

          # Ensure the per_thread_context TypedData wrapper is already allocated for the current Thread
          sample

          # To get the exact expected number of allocations, we run through the ropes once so
          # Ruby can create and cache all it needs to and hopefully flush any pending finalizer
          # executions that could affect our expectations
          described_class._native_allocation_count
          new_object = proc { Object.new }
          1.times(&new_object)
          described_class._native_allocation_count

          # Here we do the actual work we care about
          before_allocations = described_class._native_allocation_count
          100.times(&new_object)
          after_allocations = described_class._native_allocation_count

          expect(after_allocations - before_allocations).to eq 100
        ensure
          GC.enable
        end

        it "returns different numbers of allocations for different threads" do
          # GC disabled for the same reason as "returns the exact number of allocations between two calls of the method"
          # spec above.
          GC.disable

          # To get the exact expected number of allocations, we run this once before so that Ruby can create and cache all
          # it needs to
          new_object = proc { Object.new }
          1.times(&new_object)

          t1_can_run = Queue.new
          t1_has_run = Queue.new
          before_t1 = nil
          after_t1 = nil

          background_t1 = Thread.new do
            before_t1 = described_class._native_allocation_count
            t1_can_run.pop

            100.times(&new_object)
            after_t1 = described_class._native_allocation_count
            t1_has_run << true
          end

          before_allocations = described_class._native_allocation_count
          t1_can_run << true
          t1_has_run.pop
          after_allocations = described_class._native_allocation_count

          background_t1.join

          # This test checks that even though we observed 100 allocations in a background thread t1, the counters for
          # the current thread were not affected by this change

          expect(after_t1 - before_t1).to be >= 100
          expect(after_allocations - before_allocations).to be < 10
        ensure
          GC.enable
        end

        context "when allocation profiling is enabled but allocation counting is disabled" do
          let(:allocation_counting_enabled) { false }

          it "always returns a nil value" do
            100.times { Object.new }

            expect(described_class._native_allocation_count).to be nil
          end
        end
      end

      context "when allocation profiling is disabled" do
        let(:allocation_profiling_enabled) { false }

        it "always returns a nil value" do
          100.times { Object.new }

          expect(described_class._native_allocation_count).to be nil
        end
      end
    end
  end

  describe "#stats" do
    it "omits miteruby stats when disabled" do
      expect(cpu_and_wall_time_worker.stats.keys.grep(/^miteruby_/)).to be_empty
    end

    context "when miteruby is enabled" do
      let(:options) { {miteruby_enabled: true} }

      it "omits storage limits" do
        expect(cpu_and_wall_time_worker.stats.keys.grep(/^miteruby_.*max_size/)).to be_empty
      end
    end
  end

  describe "#stats_reset_not_thread_safe" do
    let(:allocation_profiling_enabled) { true }

    it "returns accumulated stats and resets them back to 0" do
      cpu_and_wall_time_worker.start
      wait_until_running

      try_wait_until do
        recorder.serialize!
        cpu_and_wall_time_worker.stats.fetch(:cpu_sampled) > 0
      end

      stub_const("CpuAndWallTimeWorkerSpec::TestStruct", Struct.new(:foo))
      1000.times { CpuAndWallTimeWorkerSpec::TestStruct.new }

      cpu_and_wall_time_worker.stop

      stats = cpu_and_wall_time_worker.stats_and_reset_not_thread_safe

      expect(stats).to match(
        hash_including(
          cpu_sampled: be > 0,
          allocation_sampled: be > 0,
          cpu_sampling_time_ns_avg: be > 0,
          allocation_sampling_time_ns_avg: be > 0,
        ),
      )

      stats = cpu_and_wall_time_worker.stats

      expect(stats).to match(
        hash_including(
          cpu_sampled: 0,
          allocation_sampled: 0,
          cpu_sampling_time_ns_avg: nil,
          allocation_sampling_time_ns_avg: nil,
        ),
      )
    end
  end

  describe ".delayed_error" do
    before { allow(Datadog.logger).to receive(:warn) }

    it "on allocation, raises on start" do
      worker = described_class.allocate
      # Simulate a delayed failure pre-initialization (i.e. during new)
      Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_delayed_error(
        worker,
        "test failure",
      )

      worker.send(:initialize, **worker_settings, **options)

      proc_called = Queue.new

      # Start the worker
      worker.start(on_failure_proc: proc { proc_called << true })

      # We expect this to have been filled by the on_failure_proc
      proc_called.pop

      # And we expect the worker to be shutdown with a failure exception
      expect(described_class._native_is_running?(worker)).to be false
      exception = try_wait_until(backoff: 0.01) { worker.send(:failure_exception) }
      expect(exception.message).to include "test failure"

      worker.stop
    end

    it "raises on next iteration" do
      proc_called = Queue.new

      cpu_and_wall_time_worker.start(on_failure_proc: proc { proc_called << true })
      wait_until_running

      # Make sure things are fully running by waiting for some samples
      try_wait_until do
        samples = samples_from_pprof_without_gc_and_overhead(recorder.serialize!)
        samples if samples.any?
      end

      # Simulate a delayed failure while running
      Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_delayed_error(
        cpu_and_wall_time_worker,
        "test failure",
      )

      # We expect this to have been filled by the on_failure_proc
      proc_called.pop

      # And we expect the worker to be shutdown with a failure exception
      expect(described_class._native_is_running?(cpu_and_wall_time_worker)).to be false
      exception = try_wait_until(backoff: 0.01) { cpu_and_wall_time_worker.send(:failure_exception) }
      expect(exception.message).to include "test failure"

      cpu_and_wall_time_worker.stop
    end
  end

  describe "#wait_until_running" do
    context "when the worker starts" do
      it do
        cpu_and_wall_time_worker.start

        expect(cpu_and_wall_time_worker.wait_until_running).to be true

        cpu_and_wall_time_worker.stop
      end
    end

    context "when worker doesn't start on time" do
      it "raises an exception" do
        expect { cpu_and_wall_time_worker.wait_until_running(timeout_seconds: 0) }.to raise_error(/Timeout waiting/)
      end
    end

    context "when the worker fails to start" do
      before do
        described_class::Testing._native_install_testing_signal_handler
        allow(Datadog.logger).to receive(:warn)
      end

      after do
        described_class::Testing._native_remove_testing_signal_handler
        cpu_and_wall_time_worker.stop
      end

      it "raises an exception with the failure" do
        cpu_and_wall_time_worker.start

        expect { cpu_and_wall_time_worker.wait_until_running(timeout_seconds: 60) }
          .to raise_error(/failed to start: Datadog::Profiling::ExistingSignalHandler/)
      end
    end
  end

  describe "#wait_for_start_or_failure" do
    after { cpu_and_wall_time_worker.stop }

    context "when the worker starts" do
      it "returns nil" do
        cpu_and_wall_time_worker.start

        expect(cpu_and_wall_time_worker.wait_for_start_or_failure(timeout_seconds: 30)).to be_nil
      end
    end

    context "when the worker fails to start" do
      before do
        described_class::Testing._native_install_testing_signal_handler
        allow(Datadog.logger).to receive(:warn)
      end

      after do
        described_class::Testing._native_remove_testing_signal_handler
      end

      it "stops waiting and returns the failure" do
        waiter = Thread.new { cpu_and_wall_time_worker.wait_for_start_or_failure(timeout_seconds: 60) }
        try_wait_until(backoff: 0.01) { waiter.status == "sleep" }

        cpu_and_wall_time_worker.start

        expect(waiter.join(10)&.value).to be_a(Datadog::Profiling::ExistingSignalHandler)
      ensure
        waiter&.kill
        waiter&.join
      end
    end

    context "when the worker doesn't start on time" do
      it "returns nil" do
        expect(cpu_and_wall_time_worker.wait_for_start_or_failure(timeout_seconds: 0)).to be_nil
      end
    end
  end

  describe "miteruby without a legacy collector" do
    let(:options) { {miteruby_enabled: true} }
    let(:gc_profiling_enabled) { true }
    let(:allocation_profiling_enabled) { true }
    let(:allocation_counting_enabled) { true }
    let(:gvl_profiling_enabled) { RubyVersion.is?(">= 3.2") }

    after { cpu_and_wall_time_worker.stop }

    [false, true].each do |no_signals|
      context "with no_signals_workaround_enabled: #{no_signals}" do
        let(:no_signals_workaround_enabled) { no_signals }

        before do
          skip "Ruby 2.5 requires the no-signals workaround" if !no_signals && RUBY_VERSION.start_with?("2.5.")
        end

        it "exports GC timeline samples across restarts" do
          expect(Datadog::Profiling::StackRecorder).to_not receive(:new)
          expect(Datadog::Profiling::Collectors::ThreadContext).to_not receive(:new)

          2.times do
            cpu_and_wall_time_worker.start
            wait_until_running
            expect(described_class::Testing._native_gc_tracepoint(cpu_and_wall_time_worker)).to be_enabled
            expect(described_class._native_allocation_count).to be_nil
            expect(described_class::Testing._native_gvl_profiling_hook_active(cpu_and_wall_time_worker)).to be gvl_profiling_enabled

            described_class::Testing._native_simulate_sample_from_postponed_job
            GC.start
            loop_until do
              described_class::Testing._native_miteruby_wake_reader
              Thread.pass
              described_class::Testing._native_miteruby_raw_events_queue_empty?
            end
            samples = samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!)
            gc = samples.find { |sample| sample.labels[:"gc cause"] == "GC.start()" && sample.labels[:"gc type"] == "major" }
            expect(gc).to_not be_nil
            expect(gc.locations).to eq([ProfileHelpers::Frame.new("", "Garbage Collection", 0)])
            expect(gc.labels).to include("thread id": "GC", "thread name": "Garbage Collection", event: "gc",
              state: "had cpu", "gc reason": an_instance_of(String))
            expect(gc.values).to include("cpu-samples": 1, "cpu-time": be > 0, "wall-time": be > 0, timeline: gc.values.fetch(:"wall-time"))
            expect(samples.map(&:labels)).to all(include(miteruby: 1))
            expect(cpu_and_wall_time_worker.stats_and_reset_not_thread_safe).to include(
              allocation_sampled: nil,
              gvl_waiting_time_ns_total: (gvl_profiling_enabled ? be >= 0 : nil),
            )
            expect(cpu_and_wall_time_worker.send(:failure_exception)).to be_nil
            cpu_and_wall_time_worker.stop
          end
        end
      end
    end
  end

  describe "miteruby GVL profiling" do
    let(:options) { {miteruby_enabled: true} }
    let(:gc_profiling_enabled) { false }
    let(:gvl_profiling_enabled) { true }

    before { skip_if_gvl_profiling_not_supported(self) }

    after { cpu_and_wall_time_worker.stop }

    def miteruby_samples_for(thread)
      loop_until do
        described_class::Testing._native_miteruby_wake_reader
        Thread.pass
        described_class::Testing._native_miteruby_raw_events_queue_empty?
      end
      samples_for_thread(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!), thread)
        .sort_by { |sample| sample.labels.fetch(:end_timestamp_ns) }
    end

    def spin_holding_the_gvl(seconds)
      deadline = Datadog::Core::Utils::Time.get_time + seconds
      nil while Datadog::Core::Utils::Time.get_time < deadline
    end

    it "does not keep sampling buffers in per-thread contexts" do
      inspector = build_thread_context_collector
      contexts = -> { Datadog::Profiling::Collectors::ThreadContext::Testing._native_per_thread_context(inspector) }
      Datadog::Profiling::Collectors::ThreadContext::Testing._native_global_reset_per_thread_context(inspector)
      expect(contexts.call.fetch(Thread.current)).to include("sampling_buffer.max_frames": be > 0)

      cpu_and_wall_time_worker.start
      wait_until_running
      queue = Queue.new
      new_thread = Thread.new { queue.pop }
      loop_until { contexts.call.key?(new_thread) }

      expect(contexts.call.fetch(Thread.current)).to include("sampling_buffer.max_frames": 0)
      expect(contexts.call.fetch(new_thread)).to include("sampling_buffer.max_frames": 0)
    ensure
      queue&.push(true)
      new_thread&.join
    end

    it "splits a period without the GVL into sleeping and waiting for the GVL" do
      cpu_and_wall_time_worker.start
      wait_until_running

      sleeper = Thread.new { sleep 0.05 }
      # The sleeper wakes up while this thread holds the GVL, so it waits for this thread's time slice to end.
      spin_holding_the_gvl(0.3)
      sleeper.join

      samples = miteruby_samples_for(sleeper)
      blocked = samples.find { |sample| sample.labels[:state] == "sleeping" }
      waiting = samples.find { |sample| sample.labels[:state] == "waiting for gvl" }

      expect(blocked).to_not be_nil
      expect(waiting).to_not be_nil
      expect(blocked.locations.first.label).to eq("Kernel#sleep")
      expect(waiting.locations).to eq(blocked.locations)
      expect(blocked.values).to include("wall-time": be >= 40_000_000, "cpu-samples": 1)
      expect(waiting.values).to include("wall-time": be > 0, "cpu-time": 0, "cpu-samples": 1)
      expect(waiting.labels.fetch(:end_timestamp_ns)).to be > blocked.labels.fetch(:end_timestamp_ns)
    end

    it "reports the CPU used before a period on a later sample instead of on the blocking call" do
      cpu_and_wall_time_worker.start
      wait_until_running

      worker = Thread.new do
        25.times do
          spin_holding_the_gvl(0.01)
          sleep 0.02
        end
      end
      worker.join

      samples = miteruby_samples_for(worker)
      cpu_time = ->(selected) { selected.sum { |sample| sample.values.fetch(:"cpu-time") } }
      sleep_cpu_time = cpu_time.call(samples.select { |sample| sample.locations.first.label == "Kernel#sleep" })
      total_cpu_time = cpu_time.call(samples)

      expect(total_cpu_time).to be > 100_000_000
      expect(sleep_cpu_time).to be < total_cpu_time / 10
    end

    it "reports the CPU used without the GVL in many short periods" do
      require "zlib"
      # Zlib releases the GVL once per 16 KiB of output, so each period is far below waiting_for_gvl_threshold_ns.
      data = Random.new(1).bytes(8 * 1024 * 1024)
      cpu_and_wall_time_worker.start
      wait_until_running

      worker = Thread.new do
        start = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond)
        Zlib::Deflate.deflate(data)
        Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond) - start
      end
      deflate_cpu_time = worker.value

      samples = miteruby_samples_for(worker)
      deflate_samples = samples.select { |sample| sample.locations.any? { |location| location.label.include?("deflate") } }
      reported = deflate_samples.sum { |sample| sample.values.fetch(:"cpu-time") }

      expect(reported).to be_within(20).percent_of(deflate_cpu_time)
    end

    it "does not report the CPU used without the GVL twice when stack samples happen between short periods" do
      require "zlib"
      data = Random.new(1).bytes(256 * 1024)
      cpu_and_wall_time_worker.start
      wait_until_running

      worker = Thread.new do
        start = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond)
        80.times do
          Zlib::Deflate.deflate(data)
          spin_holding_the_gvl(0.005)
        end
        Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond) - start
      end
      worker_cpu_time = worker.value

      reported = miteruby_samples_for(worker).sum { |sample| sample.values.fetch(:"cpu-time") }
      # Up to the threshold of CPU per thread is still unreported or pending when it exits, so less is fine.
      expect(reported).to be <= worker_cpu_time
      expect(reported).to be >= worker_cpu_time * 0.8
    end

    it "reports a period that ended right before exporting" do
      cpu_and_wall_time_worker.start
      wait_until_running

      Thread.new { spin_holding_the_gvl(0.2) }.join
      # Like the final export when the application exits right after a long join.
      samples = samples_for_thread(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!), Thread.current)

      blocked = samples.find { |sample| sample.labels[:state] == "blocked" }
      expect(blocked).to_not be_nil
      expect(blocked.locations.first.label).to eq("Thread#join")
    end

    it "reports a period that ended right before stopping, in the final export" do
      cpu_and_wall_time_worker.start
      wait_until_running

      Thread.new { spin_holding_the_gvl(0.2) }.join
      # Like the profiler's shutdown: stop the worker, then export the last profile.
      cpu_and_wall_time_worker.stop
      samples = samples_for_thread(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!), Thread.current)

      blocked = samples.find { |sample| sample.labels[:state] == "blocked" }
      expect(blocked).to_not be_nil
      expect(blocked.locations.first.label).to eq("Thread#join")
    end

    it "reports a thread that is still without the GVL when stopping, in the final export" do
      cpu_and_wall_time_worker.start
      wait_until_running
      queue = Queue.new
      blocked_thread = Thread.new { queue.pop }
      loop_until { blocked_thread.status == "sleep" }
      sleep 0.05

      # Like the profiler's shutdown: stop the worker, then export the last profile.
      cpu_and_wall_time_worker.stop
      samples = samples_for_thread(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!), blocked_thread)

      blocked = samples.find { |sample| sample.labels[:state] == "waiting" }
      expect(blocked).to_not be_nil
      expect(blocked.locations.first.label).to eq("Thread::Queue#pop")
    ensure
      queue&.push(true)
      blocked_thread&.join
    end

    it "reports a thread that has been without the GVL since before the profiler started" do
      queue = Queue.new
      blocked_thread = Thread.new { queue.pop }
      loop_until { blocked_thread.status == "sleep" }

      cpu_and_wall_time_worker.start
      wait_until_running
      sleep 0.05

      samples = miteruby_samples_for(blocked_thread)
      blocked = samples.find { |sample| sample.labels[:state] == "waiting" }
      expect(blocked).to_not be_nil
      expect(blocked.locations.first.label).to eq("Thread::Queue#pop")
      expect(blocked.values).to include("wall-time": be >= 40_000_000)
    ensure
      queue&.push(true)
      blocked_thread&.join
    end

    it "reports a thread that is still without the GVL when exporting" do
      cpu_and_wall_time_worker.start
      wait_until_running

      queue = Queue.new
      blocked_thread = Thread.new { queue.pop }
      loop_until { blocked_thread.status == "sleep" }
      sleep 0.05

      first_export = miteruby_samples_for(blocked_thread)
      sleep 0.05
      second_export = miteruby_samples_for(blocked_thread)
      queue << true
      blocked_thread.join

      [first_export, second_export].each do |samples|
        blocked = samples.find { |sample| sample.labels[:state] == "waiting" }
        expect(blocked).to_not be_nil
        expect(blocked.locations.first.label).to eq("Thread::Queue#pop")
      end
      first_end = first_export.map { |sample| sample.labels.fetch(:end_timestamp_ns) }.max
      second_wall = second_export.sum { |sample| sample.values.fetch(:"wall-time") }
      # The second export only covers the time since the first one.
      expect(second_wall).to be_within(20_000_000).of(second_export.last.labels.fetch(:end_timestamp_ns) - first_end)
    end
  end

  describe "miteruby consumer thread" do
    let(:no_signals_workaround_enabled) { true }

    after { cpu_and_wall_time_worker.stop }

    it "does not start a consumer when miteruby is disabled" do
      expect(described_class).to_not receive(:_native_miteruby_consumer_consume_loop)

      cpu_and_wall_time_worker.start
      wait_until_running
      cpu_and_wall_time_worker.stop
    end

    context "when the miteruby consumer fails" do
      let(:options) { {miteruby_enabled: true} }

      let(:consumer_threads) { Queue.new }

      before do
        allow(described_class).to receive(:_native_miteruby_consumer_consume_loop) do
          consumer_threads << Thread.current
          raise "consumer failed"
        end
        allow(Datadog.logger).to receive(:warn)
        allow(Datadog::Core::Telemetry::Logger).to receive(:report)
      end

      it "reports it as a miteruby_consumer failure, from which the worker can be stopped" do
        failures = Queue.new
        cpu_and_wall_time_worker.start(
          on_failure_proc: ->(failed_component:, **) do
            # Like Profiler#component_failed, which stops the worker from the failing consumer thread
            cpu_and_wall_time_worker.stop
            failures << [failed_component, Thread.current]
          end,
        )

        consumer = consumer_threads.pop
        expect(consumer.join(5)).to equal(consumer)
        expect(failures.pop(true)).to eq([:miteruby_consumer, consumer])
        expect(cpu_and_wall_time_worker.instance_variable_get(:@worker_thread)).to be_nil
      end
    end

    context "when miteruby is enabled" do
      let(:options) { {miteruby_enabled: true} }
      let(:consumer_threads) { Queue.new }

      before do
        allow(described_class).to receive(:_native_miteruby_consumer_consume_loop).and_wrap_original do |original|
          consumer_threads << Thread.current
          original.call
        end
      end

      it "initializes safely when the consumer has already entered its loop" do
        allow(described_class).to receive(:_native_sampling_loop).and_wrap_original do |original, worker|
          consumer = consumer_threads.pop
          loop_until { consumer.status == "sleep" }
          original.call(worker)
        end

        cpu_and_wall_time_worker.start
        wait_until_running

        expect(cpu_and_wall_time_worker.send(:failure_exception)).to be_nil
        cpu_and_wall_time_worker.stop
      end

      it "allows GC and serialization while idle, then exits when killed" do
        cpu_and_wall_time_worker.start
        wait_until_running
        consumer = consumer_threads.pop
        loop_until { consumer.status == "sleep" }

        GC.start
        GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)
        cpu_and_wall_time_worker.prepare_serialize
        expect(consumer).to be_alive

        consumer.kill
        expect(consumer.join(5)).to equal(consumer)
        expect(cpu_and_wall_time_worker.send(:failure_exception)).to be_nil
      end

      it "preserves references while consuming concurrently with GC and serialization" do
        cpu_and_wall_time_worker.start
        wait_until_running
        consumer = consumer_threads.pop
        loop_until { consumer.status == "sleep" }

        samples = []
        3.times do
          100.times { described_class::Testing._native_miteruby_sample_event_publish_mask }
          described_class::Testing._native_miteruby_wake_reader
          GC.start
          GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)
          samples.concat(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!))
        end

        expect(samples.flat_map(&:locations).map(&:label)).to include("Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_mask")
        consumer.kill
        expect(consumer.join(5)).to equal(consumer)
      end

      it "handles Thread#raise while blocked" do
        cpu_and_wall_time_worker.start
        wait_until_running
        consumer = consumer_threads.pop
        loop_until { consumer.status == "sleep" }

        error = RuntimeError.new("interrupt consumer")
        consumer.raise(error)
        expect(consumer.join(5)).to equal(consumer)
        expect(cpu_and_wall_time_worker.send(:failure_exception)).to equal(error)
        expect { described_class::Testing._native_miteruby_read_sample_headers }.to_not raise_error
      end

      it "compresses deep stacks and still serializes their locations" do
        consumer = start_miteruby_consumer_for_manual_samples
        sample = lambda do |depth|
          if depth.zero?
            described_class::Testing._native_miteruby_sample_event_publish_mask
          else
            sample.call(depth - 1)
          end
        end

        initial_bytes = cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_events_queue_used_size_bytes)
        64.times do
          expect(eval("sample.call(350)", binding, __FILE__, __LINE__)).to be true
          described_class::Testing._native_miteruby_wake_reader
          loop_until { !consumer.alive? || described_class::Testing._native_miteruby_raw_events_queue_empty? }
        end

        expect(consumer).to be_alive
        used_bytes = cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_events_queue_used_size_bytes) - initial_bytes
        expect(used_bytes).to be < 64 * 350 * 2
        consumer.kill
        expect(consumer.join(5)).to equal(consumer)
        GC.start
        samples = samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!)
        expect(samples.map { |recorded_sample| recorded_sample.locations.length }.max).to be >= 350
      end

      it "stops with an exception when the interned events queue fills and still serializes collected samples" do
        consumer = start_miteruby_consumer_for_manual_samples

        # A fresh thread's shallow stack makes samples cheaper to take and smaller, so the queue fills sooner.
        Thread.new do
          2000.times do
            # Fill the raw events queue (publishing fails once it's full) before letting the consumer drain it, so
            # that every published sample reaches the interned events queue.
            nil while described_class::Testing._native_miteruby_sample_event_publish_mask
            described_class::Testing._native_miteruby_wake_reader
            loop_until { !consumer.alive? || described_class::Testing._native_miteruby_raw_events_queue_empty? }
            break unless consumer.alive?
          end
        end.join

        expect(consumer.join(5)).to equal(consumer)
        error = cpu_and_wall_time_worker.send(:failure_exception)
        expect(error).to be_a(RuntimeError)
        expect(error.message).to eq("Miteruby interned events queue is full")
        GC.start
        expect(cpu_and_wall_time_worker.prepare_serialize.serialize!).to_not be_nil
      end

      it "drains into the worker's recorder and manages the consumer across starts and stops" do
        started = Queue.new
        consumers = []
        allow(described_class).to receive(:_native_miteruby_consumer_consume_loop).and_wrap_original do |original|
          started << Thread.current
          original.call
        end

        2.times do
          cpu_and_wall_time_worker.start
          wait_until_running
          consumer = started.pop
          consumers << consumer
          expect(consumer.name).to eq("#{described_class.name}::MiterubyConsumer")
          expect(consumer.thread_variable_get(:fork_safe)).to be true

          cpu_and_wall_time_worker.start
          expect(started).to be_empty

          described_class::Testing._native_simulate_handle_sampling_signal
          described_class::Testing._native_miteruby_wake_reader
          loop_until do
            samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!).any? do |sample|
              sample.locations.any? { |frame| frame.label == "Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_handle_sampling_signal" }
            end
          end

          cpu_and_wall_time_worker.stop
          expect(consumer).to_not be_alive
        end

        expect(consumers.uniq.size).to eq(2)
      end
    end
  end

  describe "miteruby fork lifecycle" do
    let(:options) { {miteruby_enabled: true} }
    let(:no_signals_workaround_enabled) { true }
    let(:consumer_threads) { Queue.new }
    let(:fork_registry) { Datadog::Core::Utils::AtForkMonkeyPatch }

    around do |example|
      saved = fork_registry.snapshot_at_fork_blocks
      fork_registry.send(:replace_at_fork_blocks, {before: [], parent: [], child: []}.freeze)
      example.run
    ensure
      fork_registry.send(:replace_at_fork_blocks, saved)
    end

    before do
      allow(described_class).to receive(:_native_miteruby_consumer_consume_loop).and_wrap_original do |original|
        consumer_threads << Thread.current
        original.call
      end
    end

    after { cpu_and_wall_time_worker.stop }

    def drain_miteruby_queue
      described_class::Testing._native_miteruby_wake_reader
      loop_until { described_class::Testing._native_miteruby_raw_events_queue_empty? }
    end

    def parent_fork_sample
      described_class::Testing._native_miteruby_sample_event_publish_mask
    end

    def at_fork(stage, &block)
      blocks = {before: proc {}, parent: proc {}, child: proc {}}
      blocks[stage] = block
      fork_registry.at_fork_blocks(**blocks)
    end

    it "preserves parent samples and gives the child a clean restart, including GC before reset" do
      at_fork(:child) { GC.start }
      consumer = start_miteruby_consumer_for_manual_samples
      drain_miteruby_queue
      cpu_and_wall_time_worker.prepare_serialize.serialize!
      2.times { parent_fork_sample }
      drain_miteruby_queue

      at_fork(:before) do
        expect(consumer).to_not be_alive
        2.times { parent_fork_sample }
      end

      expect_in_fork do
        expect(described_class::Testing._native_miteruby_raw_events_queue_empty?).to be true
        expect(cpu_and_wall_time_worker.stats).to include(
          miteruby_interned_events_queue_used_size_bytes: 0,
          miteruby_interned_threads_entries: 0,
          miteruby_interned_functions_entries: 0,
        )
        GC.start
        GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)
        child_consumer = start_miteruby_consumer_for_manual_samples
        2.times { described_class::Testing._native_miteruby_sample_event_publish_mask }
        drain_miteruby_queue
        samples = samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!)
        expect(samples).to_not be_empty
        expect(samples.flat_map(&:locations).map(&:label)).to_not include("#{self.class.name}#parent_fork_sample")
        cpu_and_wall_time_worker.stop
        expect(child_consumer).to_not be_alive
      end

      resumed_consumer = consumer_threads.pop
      expect(resumed_consumer).to be_alive
      drain_miteruby_queue
      samples = samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!)
      expect(samples.count { |sample| sample.locations.any? { |frame| frame.label == "#{self.class.name}#parent_fork_sample" } }).to eq(4)
    end

    it "resets only once when the profiler's child callback restarts the worker first" do
      resets = []
      allow(described_class).to receive(:_native_miteruby_reset_after_fork).and_wrap_original do |original|
        reset = original.call
        resets << Process.pid if reset
        reset
      end
      at_fork(:child) do
        cpu_and_wall_time_worker.reset_after_fork
        cpu_and_wall_time_worker.start
      end
      start_miteruby_consumer_for_manual_samples

      expect_in_fork do
        wait_until_running
        consumer = consumer_threads.pop
        expect(consumer).to be_alive
        expect(resets).to eq([Process.pid])
        GC.start
        expect { cpu_and_wall_time_worker.prepare_serialize.serialize! }.to_not raise_error
        cpu_and_wall_time_worker.stop
        expect(consumer).to_not be_alive
      end
      expect(resets).to be_empty
      expect(consumer_threads.pop).to be_alive
    end

    it "resumes the parent consumer if a later before-fork callback fails" do
      consumer = start_miteruby_consumer_for_manual_samples
      at_fork(:before) { raise "cancel fork" }

      expect { fork { exit! } }.to raise_error("cancel fork")

      expect(consumer).to_not be_alive
      expect(consumer_threads.pop).to be_alive
      parent_fork_sample
      drain_miteruby_queue
      expect(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!)).to_not be_empty
    end

    it "resets shared state before starting a replacement worker in the child" do
      replacement = nil
      at_fork(:child) do
        replacement = build_another_instance
        replacement.start
      end
      start_miteruby_consumer_for_manual_samples

      expect_in_fork do
        replacement.wait_until_running
        consumer = consumer_threads.pop
        expect(consumer).to be_alive
        expect(described_class._native_miteruby_reset_after_fork).to be false
        GC.start
        expect { replacement.prepare_serialize.serialize! }.to_not raise_error
        replacement.stop
        expect(consumer).to_not be_alive
      end

      expect(consumer_threads.pop).to be_alive
    end

    it "resumes the parent consumer if fork itself fails" do
      consumer = start_miteruby_consumer_for_manual_samples
      forker = Class.new do
        def self._fork
          raise Errno::EAGAIN
        end
      end
      forker.singleton_class.prepend(fork_registry::ProcessMonkeyPatch)

      expect { forker._fork }.to raise_error(Errno::EAGAIN)

      expect(consumer).to_not be_alive
      expect(consumer_threads.pop).to be_alive
      parent_fork_sample
      drain_miteruby_queue
      expect(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!)).to_not be_empty
    end

    it "keeps the consumer paused until all overlapping fork lifecycles finish" do
      consumer = start_miteruby_consumer_for_manual_samples
      snapshot = fork_registry.snapshot_at_fork_blocks

      2.times { fork_registry.run_at_fork_blocks(:before, snapshot: snapshot) }
      expect(consumer).to_not be_alive
      fork_registry.run_at_fork_blocks(:parent, snapshot: snapshot)
      expect(consumer_threads).to be_empty
      parent_fork_sample
      fork_registry.run_at_fork_blocks(:parent, snapshot: snapshot)

      expect(consumer_threads.pop).to be_alive
      drain_miteruby_queue
      expect(samples_from_pprof(cpu_and_wall_time_worker.prepare_serialize.serialize!)).to_not be_empty
    end

    it "does not restart a consumer stopped during the fork lifecycle" do
      start_miteruby_consumer_for_manual_samples
      snapshot = fork_registry.snapshot_at_fork_blocks
      fork_registry.run_at_fork_blocks(:before, snapshot: snapshot)

      cpu_and_wall_time_worker.stop
      fork_registry.run_at_fork_blocks(:parent, snapshot: snapshot)

      expect(consumer_threads).to be_empty
      expect(fork_registry.snapshot_at_fork_blocks.values).to all(be_empty)
    end

    it "does not restart a consumer that had already exited before fork" do
      consumer = start_miteruby_consumer_for_manual_samples
      consumer.kill
      expect(consumer.join(5)).to equal(consumer)
      snapshot = fork_registry.snapshot_at_fork_blocks

      fork_registry.run_at_fork_blocks(:before, snapshot: snapshot)
      fork_registry.run_at_fork_blocks(:parent, snapshot: snapshot)

      expect(consumer_threads).to be_empty
    end
  end

  describe "miteruby consumer" do
    let(:gc_profiling_enabled) { false }
    let(:profiling_native_extension_path) do
      $LOADED_FEATURES.find { |path| File.basename(path).start_with?("datadog_profiling_native_extension.") }
    end
    let(:options) { {miteruby_enabled: true} }
    let(:no_signals_workaround_enabled) { true }
    let(:serializer) { Datadog::Profiling::Miteruby::Serializer.new }

    before do
      allow(cpu_and_wall_time_worker).to receive(:create_miteruby_consumer)
      consume_miteruby
      recorded_miteruby_samples
    end

    after do
      cpu_and_wall_time_worker.stop
      consume_miteruby
    end

    def consume_miteruby
      consumer = Thread.new { described_class._native_miteruby_consumer_consume_loop }
      loop_until do
        described_class::Testing._native_miteruby_wake_reader
        Thread.pass
        described_class::Testing._native_miteruby_raw_events_queue_empty?
      end
    ensure
      consumer&.kill&.join
    end

    def capture_miteruby
      cpu_and_wall_time_worker.start
      wait_until_running
      yield
    ensure
      cpu_and_wall_time_worker.stop
    end

    def publish_miteruby_sample
      described_class::Testing._native_simulate_handle_sampling_signal
    end

    def recurse_for_miteruby(depth)
      if depth.zero?
        publish_miteruby_sample
      else
        recurse_for_miteruby(depth - 1)
      end
    end

    def recorded_miteruby_profile
      described_class._native_miteruby_consumer_prepare_serialize(serializer)
      serializer.serialize!
    end

    def recorded_miteruby_samples
      samples_from_pprof(recorded_miteruby_profile)
    end

    it "emits streaming functions, strings, and locations with Ruby line numbers" do
      stub_const("MiterubyStringEmission", Class.new do
        def capture
          yield
          yield
        end
      end)

      capture_miteruby { MiterubyStringEmission.new.capture { publish_miteruby_sample } }
      consume_miteruby
      location_count = cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_locations_entries)
      described_class._native_miteruby_consumer_prepare_serialize(serializer)
      profile = decode_profile(serializer.serialize!)
      functions = profile.function.map do |function|
        [profile.string_table[function.name], profile.string_table[function.filename]]
      end

      expect(functions).to include(["MiterubyStringEmission#capture", __FILE__])
      expect(functions).to include([
        "Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_handle_sampling_signal",
        profiling_native_extension_path,
      ])
      expect(profile.function.map(&:id)).to eq((1..profile.function.size).to_a)
      expect(profile.location.size).to eq(3 + location_count)
      expect(profile.location.map(&:id)).to eq((1..profile.location.size).to_a)
      frames = profile.location.map { |location| decode_frame_from_pprof(profile, location.id) }
      source_file, source_line = MiterubyStringEmission.instance_method(:capture).source_location
      expect(frames).to include(
        ProfileHelpers::Frame.new("MiterubyStringEmission#capture", source_file, source_line + 1),
        ProfileHelpers::Frame.new("MiterubyStringEmission#capture", source_file, source_line + 2),
        ProfileHelpers::Frame.new(
          "Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_handle_sampling_signal",
          profiling_native_extension_path,
          0,
        ),
      )
    end

    it "resolves native extension and Ruby VM filenames across serializations and fork reset" do
      require "bigdecimal"

      3.times do |iteration|
        serializer.reset_after_fork if iteration == 2
        capture_miteruby do
          catch(:native_filenames) do
            BigDecimal.save_rounding_mode { publish_miteruby_sample }
          end
        end
        consume_miteruby
        frames = recorded_miteruby_samples.flat_map(&:locations)

        expect(frames).to include(have_attributes(
          label: "BigDecimal.save_rounding_mode",
          path: end_with("bigdecimal.so").or(end_with("bigdecimal.bundle")),
          lineno: 0,
        ))
        expect(frames).to include(have_attributes(
          label: "Kernel#catch",
          path: Datadog::Profiling::Collectors::Stack._native_ruby_native_filename,
          lineno: 0,
        ))
      end
    end

    it "rejects streaming serialization before preparation" do
      unprepared_serializer = Datadog::Profiling::Miteruby::Serializer.new

      expect { unprepared_serializer.serialize! }
        .to raise_error(RuntimeError, "Streaming profile must be prepared before serialization")
    end

    it "requires streaming preparation again after a fork reset" do
      serializer.reset_after_fork

      expect { serializer.serialize! }
        .to raise_error(RuntimeError, "Streaming profile must be prepared before serialization")
      expect(recorded_miteruby_samples).to be_empty
    end

    it "discards the batch on compressed buffer exhaustion and can collect a new profile" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      frames = Class.new
      instance = frames.new
      random = Random.new(123)
      160.times do |batch|
        100.times do |index|
          method_name = "frame_#{batch}_#{index}"
          filename = [random.bytes(750)].pack("m0")
          frames.class_eval(
            "def #{method_name}; Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100); end",
            filename, # rubocop:disable Style/EvalWithLocation
            1, # rubocop:disable Style/EvalWithLocation
          )
          expect(instance.public_send(method_name)).to be true
        end
        consume_miteruby
      end

      expect(cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_events_queue_used_size_bytes)).to be > 0
      expect { described_class._native_miteruby_consumer_prepare_serialize(serializer) }
        .to raise_error(RuntimeError, "Compressed streaming profile buffer is full")
      expect { serializer.serialize! }
        .to raise_error(RuntimeError, "Streaming profile must be prepared before serialization")

      expect(cpu_and_wall_time_worker.stats).to include(
        miteruby_interned_events_queue_used_size_bytes: 0,
        miteruby_interned_threads_entries: 0,
        miteruby_interned_functions_entries: 0,
        miteruby_interned_locations_entries: 0,
        miteruby_unique_stacks_map_entries: 0,
      )
      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100)).to be true
      consume_miteruby
      expect(recorded_miteruby_samples.size).to eq(1)
    end

    it "streams profiles larger than the uncompressed buffer across repeated preparations" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers

      2.times do
        100.times do
          100.times do
            expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100)).to be true
          end
          consume_miteruby
        end
        described_class._native_miteruby_consumer_prepare_serialize(serializer)
        encoded_profile = serializer.serialize!
        bytes = encoded_profile._native_bytes

        expect(Zstd.decompress(bytes).bytesize).to be > 256 * 1024
        profile = decode_profile(encoded_profile)
        expect(profile.sample.size).to eq(10_000)
        expect(profile.sample.map { |sample| sample.value[1] }).to all(eq(1))
        expect { serializer.serialize! }
          .to raise_error(RuntimeError, "Streaming profile must be prepared before serialization")
      end

      expect(recorded_miteruby_samples).to be_empty
    end

    it "streams string tables larger than the uncompressed buffer" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      frames = Class.new
      filenames = Array.new(400) { |index| "/#{"x" * 900}/#{index}.rb" }
      filenames.each_with_index do |filename, index|
        frames.class_eval(
          "def frame_#{index}; Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100); end",
          filename, # rubocop:disable Style/EvalWithLocation
          1, # rubocop:disable Style/EvalWithLocation
        )
      end
      instance = frames.new
      filenames.each_index do |index|
        expect(instance.public_send("frame_#{index}")).to be true
      end
      consume_miteruby
      location_count = cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_locations_entries)
      described_class._native_miteruby_consumer_prepare_serialize(serializer)
      profile = decode_profile(serializer.serialize!)

      expect(profile.string_table.to_a).to include(*filenames)
      expect(profile.sample.size).to eq(400)
      expect(profile.location.size).to eq(3 + location_count)
    end

    it "serializes every buffered event before clearing the queue" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      serializer.reset_after_fork

      3.times do
        expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100)).to be true
      end
      consume_miteruby

      function_count = cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_functions_entries)
      expect(function_count).to be > 1
      encoded_profile = recorded_miteruby_profile
      expect(samples_from_pprof(encoded_profile).size).to eq(3)
      expect(serializer.stats).to eq({})
      profile = decode_profile(encoded_profile)
      expect(profile.sample.size).to eq(3)
      expect(profile.sample_type.size).to eq(6)
      expect(profile.function.size).to eq(3 + function_count)
      next_profile = decode_profile(recorded_miteruby_profile)
      expect(next_profile.function.size).to eq(3)
      expect(next_profile.sample).to be_empty
      expect(serializer.stats).to eq({})
      expect(cpu_and_wall_time_worker.stats).to include(miteruby_interned_events_queue_used_size_bytes: 0)

      serializer.reset_after_fork
      expect(serializer.stats).to eq({})
    end

    it "discards the batch when rejecting the wrong serializer and can collect a new profile" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100)).to be true
      consume_miteruby
      expect(cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_functions_entries)).to be > 0

      expect do
        described_class._native_miteruby_consumer_prepare_serialize(Datadog::Profiling::StackRecorder.for_testing)
      end.to raise_error(TypeError)

      expect(Thread.new { cpu_and_wall_time_worker.stats }.value).to include(
        miteruby_interned_events_queue_used_size_bytes: 0,
        miteruby_interned_threads_entries: 0,
        miteruby_interned_functions_entries: 0,
        miteruby_interned_locations_entries: 0,
        miteruby_unique_stacks_map_entries: 0,
      )
      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100)).to be true
      consume_miteruby
      expect(recorded_miteruby_samples.size).to eq(1)
    end

    it "tracks storage usage through consumption, serialization, and reset" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers

      empty_usage = {
        miteruby_allocator_currently_allocated_bytes_stat: be > 0,
        miteruby_interned_events_queue_used_size_bytes: 0,
        miteruby_interned_threads_entries: 0,
        miteruby_interned_functions_entries: 0,
        miteruby_interned_locations_entries: 0,
        miteruby_unique_stacks_map_entries: 0,
      }
      expect(cpu_and_wall_time_worker.stats).to include(empty_usage)

      2.times do
        expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 100)).to be true
      end
      expect(cpu_and_wall_time_worker.stats).to include(empty_usage)

      consume_miteruby
      consumed_stats = cpu_and_wall_time_worker.stats.select { |key, _| key.to_s.start_with?("miteruby_") }
      expect(consumed_stats).to include(
        miteruby_interned_events_queue_used_size_bytes: be >= 96,
        miteruby_interned_threads_entries: 1,
        miteruby_interned_functions_entries: be > 0,
        miteruby_interned_locations_entries: be > 0,
        miteruby_unique_stacks_map_entries: 1,
      )

      cpu_and_wall_time_worker.stats_and_reset_not_thread_safe
      expect(cpu_and_wall_time_worker.stats).to include(consumed_stats)

      recorded_miteruby_samples
      expect(cpu_and_wall_time_worker.stats).to include(consumed_stats.merge(empty_usage))

      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      expect(cpu_and_wall_time_worker.stats).to include(empty_usage)
    end

    it "keeps dynamically defined stacks alive in both buffers across GC and compaction" do
      capture_miteruby do
        ["consumed_before_gc", "pending_during_gc"].each_with_index do |method_name, index|
          Class.new do
            class_eval(
              "def #{method_name}; Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_handle_sampling_signal; end",
              __FILE__,
              __LINE__ - 2,
            )
          end.new.public_send(method_name)
          consume_miteruby if index.zero?
        end
      end

      GC.start
      GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)
      consume_miteruby

      expect(recorded_miteruby_samples.flat_map(&:locations).map(&:label))
        .to include("consumed_before_gc", "pending_during_gc")
    end

    it "allows GC during consumption and serialization preparation" do
      capture_miteruby { publish_miteruby_sample }
      previous_gc_stress = GC.stress
      begin
        GC.stress = true
        consume_miteruby
        described_class._native_miteruby_consumer_prepare_serialize(serializer)
      ensure
        GC.stress = previous_gc_stress
      end

      expect(samples_from_pprof(serializer.serialize!).flat_map(&:locations).map(&:label))
        .to include("#{self.class.name}#publish_miteruby_sample")
    end

    it "buffers multiple drains until prepare_serialize" do
      capture_miteruby do
        described_class::Testing._native_miteruby_read_sample_headers
        [100, 250].each do |cpu_time_ns|
          described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, cpu_time_ns)
          consume_miteruby
          expect { serializer.serialize! }
            .to raise_error(RuntimeError, "Streaming profile must be prepared before serialization")
        end
      end

      GC.start
      GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)
      samples = samples_for_thread(recorded_miteruby_samples, Thread.current)
        .sort_by { |sample| sample.labels.fetch(:end_timestamp_ns) }

      expect(samples.map { |sample| sample.values.fetch(:"cpu-time") }).to eq([1_000_000, 150])
      expect(recorded_miteruby_samples).to be_empty
    end

    it "preserves a repeated stack across serialization and compaction" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers

      batches = [100, 250].map do |cpu_time_ns|
        described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, cpu_time_ns)
        consume_miteruby
        samples = samples_for_thread(recorded_miteruby_samples, Thread.current)
        GC.start
        GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)
        samples
      end

      expect(batches.map(&:size)).to eq([1, 1])
      expect(batches.last.first.locations).to eq(batches.first.first.locations)
      expect(batches.map { |samples| samples.first.values.fetch(:"cpu-time") }).to eq([1_000_000, 150])
      expect(batches.last.first.values.fetch(:"wall-time")).to be > 0
    end

    it "records buffered Ruby and C frames, labels, and capture timestamps" do
      time_before = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      capture_miteruby { publish_miteruby_sample }
      time_after = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      expect(cpu_and_wall_time_worker.stats).to include(
        signal_handler_enqueued_sample: 0,
        signal_handler_prepared_sample: 0,
        cpu_sampled: 0,
      )
      consume_miteruby
      samples = recorded_miteruby_samples

      expect(samples).to_not be_empty
      samples.each do |sample|
        expect(sample.values).to include("cpu-time": be >= 0, "wall-time": be >= 0, "cpu-samples": 1)
        expect(sample.labels).to include(state: "had cpu", miteruby: 1, end_timestamp_ns: be_between(time_before, time_after))
        expect(sample.labels.keys).to contain_exactly(:state, :miteruby, :end_timestamp_ns, :"thread id", :"thread name")
      end

      explicit_sample = samples.find { |sample| sample.locations.first&.label == "Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_handle_sampling_signal" }
      expect(explicit_sample).to_not be_nil
      expect(object_id_from(explicit_sample.labels.fetch(:"thread id"))).to eq(Thread.current.object_id)
      expect(explicit_sample.labels.fetch(:"thread name")).to eq(Thread.current.name || "main")
      source_file, source_line = method(:publish_miteruby_sample).source_location
      expect(explicit_sample.locations.take(2)).to eq([
        ProfileHelpers::Frame.new(
          "Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_simulate_handle_sampling_signal",
          profiling_native_extension_path,
          0,
        ),
        ProfileHelpers::Frame.new("#{self.class.name}#publish_miteruby_sample", source_file, source_line + 1),
      ])
    end

    it "drains repeatedly and unblocks SIGPROF after interruption" do
      cleanup = Queue.new
      consumer_thread = nil
      capture_miteruby do
        consumer_thread = Thread.new do
          described_class._native_miteruby_consumer_consume_loop
        ensure
          cleanup << described_class::Testing._native_is_sigprof_blocked_in_current_thread
        end
        loop_until { consumer_thread.status == "sleep" }

        2.times do
          publish_miteruby_sample
          described_class::Testing._native_miteruby_wake_reader
          drained_samples = []
          loop_until do
            drained_samples = recorded_miteruby_samples
            drained_samples.flat_map(&:locations).any? { |frame| frame.label == "#{self.class.name}#publish_miteruby_sample" }
          end
          expect(drained_samples.flat_map(&:locations).map(&:label)).to include("#{self.class.name}#publish_miteruby_sample")
        end

        consumer_thread.kill.join
        expect(cleanup.pop).to be false
      end
    ensure
      consumer_thread&.kill&.join
    end

    it "records whether captured stacks are truncated" do
      capture_miteruby do
        publish_miteruby_sample
        recurse_for_miteruby(700)
        expect(described_class::Testing._native_miteruby_sample_event_publish_mask).to be true
      end

      headers = described_class::Testing._native_miteruby_read_sample_headers
      expect(headers.map { |header| header.fetch(:stack_truncated) }).to include(true, false)
      expect(headers.map { |header| header.fetch(:cpu_time_ns) }).to all(be >= 0)
    end

    it "stores the supplied CPU readings in buffered event headers" do
      [0, 5_000_000_000, -1].each do |cpu_time_ns|
        expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, cpu_time_ns)).to be true
      end

      headers = described_class::Testing._native_miteruby_read_sample_headers
      expect(headers.map { |header| header.fetch(:cpu_time_ns) }).to eq([0, 5_000_000_000, -1])
    end

    it "captures current-thread CPU time before the event is consumed" do
      cpu_before = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond)
      expect(described_class::Testing._native_miteruby_sample_event_publish_mask).to be true
      cpu_after = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond)
      50_000.times { Math.sqrt(2) }

      headers = described_class::Testing._native_miteruby_read_sample_headers
      expect(headers.size).to eq(1)
      # On macOS, miteruby reads thread_info(), which truncates user and system time to microseconds each.
      truncation = PlatformHelpers.mac? ? 2_000 : 0
      expect(headers.first.fetch(:cpu_time_ns)).to be_between(cpu_before - truncation, cpu_after)
    end

    it "publishes another thread's stack using the supplied signal mask" do
      ready = Queue.new
      finish = Queue.new
      sampled_thread = Thread.new do
        Thread.current.name = "miteruby masked publisher"
        ready << true
        finish.pop
      end
      ready.pop

      capture_miteruby do
        described_class::Testing._native_with_blocked_sigprof do
          expect(described_class::Testing._native_is_sigprof_blocked_in_current_thread).to be true
          expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, -1)).to be true
          expect(described_class::Testing._native_is_sigprof_blocked_in_current_thread).to be false
        end
      end
      consume_miteruby

      samples = samples_for_thread(recorded_miteruby_samples, sampled_thread)
      expect(samples.size).to eq(1)
      expect(samples.first.labels).to include("thread name": "miteruby masked publisher")
      expect(samples.first.locations.map(&:label)).to include("Thread::Queue#pop")
      expect(samples.first.locations.map(&:label)).to_not include("Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_testing")
      expect(samples.first.locations.map(&:label)).to_not include("(sampled by miteruby)", "(sampled in sighandler)")
    ensure
      finish << true if finish
      sampled_thread&.join
    end

    it "uses captured CPU deltas and monotonic timestamps, preserving the CPU baseline across unavailable readings" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      [-1, 0, 100, -1, 180].each do |cpu_time_ns|
        expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, cpu_time_ns)).to be true
      end
      consume_miteruby
      samples = samples_for_thread(recorded_miteruby_samples, Thread.current)
        .sort_by { |sample| sample.labels.fetch(:end_timestamp_ns) }

      expect(samples.map { |sample| sample.values.fetch(:"cpu-time") }).to eq([1_000_000, 0, 100, 0, 80])
      expect(samples.first.values.fetch(:"wall-time")).to eq(1_000_000)
      samples.each_cons(2) do |previous, current|
        expect(current.values.fetch(:"wall-time"))
          .to eq(current.labels.fetch(:end_timestamp_ns) - previous.labels.fetch(:end_timestamp_ns))
      end
    end

    it "emits the native fallback when the sampled thread has no stack" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      sampled_thread = Thread.new {}.join
      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, -1)).to be true
      consume_miteruby

      samples = recorded_miteruby_samples
      expect(samples.size).to eq(1)
      expect(samples.first.locations).to eq([
        ProfileHelpers::Frame.new("", "In native code", 0),
      ])
    end

    it "retains the last valid CPU baseline across drains" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      [100, -1].each do |cpu_time_ns|
        expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, cpu_time_ns)).to be true
      end
      consume_miteruby

      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 180)).to be true
      consume_miteruby
      samples = samples_for_thread(recorded_miteruby_samples, Thread.current)

      expect(samples.map { |sample| sample.values.fetch(:"cpu-time") }).to eq([1_000_000, 0, 80])
    end

    it "preserves independent thread baselines as more threads are recorded" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      finish = Queue.new
      threads = Array.new(64) { Thread.new { finish.pop } }

      threads.each_with_index do |thread, index|
        expect(described_class::Testing._native_miteruby_sample_event_publish_testing(thread, 100 + index)).to be true
      end
      consume_miteruby

      threads.each_with_index do |thread, index|
        expect(described_class::Testing._native_miteruby_sample_event_publish_testing(thread, 1000 + 2 * index)).to be true
      end
      consume_miteruby
      samples = recorded_miteruby_samples

      threads.each_with_index do |thread, index|
        expect(samples_for_thread(samples, thread).map(&:values)).to contain_exactly(
          include("cpu-time": 1_000_000, "wall-time": 1_000_000),
          include("cpu-time": 900 + index),
        )
      end
    ensure
      threads&.each { finish << true }
      threads&.each(&:join)
    end

    it "resets both baselines after a fork reset" do
      2.times do
        serializer.reset_after_fork
        capture_miteruby { 2.times { publish_miteruby_sample } }
        consume_miteruby
        samples = samples_for_thread(recorded_miteruby_samples, Thread.current)
          .sort_by { |sample| sample.labels.fetch(:end_timestamp_ns) }

        expect(samples.size).to be >= 2
        expect(samples.first.values).to include("cpu-time": 1_000_000, "wall-time": 1_000_000)
        expect(samples.last.values.fetch(:"wall-time")).to be > 0
      end
    end

    it "retains live unsampled threads without including their strings in the next profile" do
      finish = Queue.new
      sampled_thread = Thread.new { finish.pop }
      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, 100)).to be true
      consume_miteruby
      first = samples_for_thread(recorded_miteruby_samples, sampled_thread).first
      expect(first.values).to include("cpu-time": 1_000_000, "wall-time": 1_000_000)

      expect(recorded_miteruby_samples).to be_empty
      expect(ObjectSpace.reachable_objects_from(serializer)).to include(sampled_thread)
      GC.start
      GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)

      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(Thread.current, 200)).to be true
      consume_miteruby
      profile = recorded_miteruby_profile
      expect(decode_profile(profile).string_table).to_not include(sampled_thread.object_id.to_s)
      samples = samples_from_pprof(profile)
      expect(samples.map(&:labels)).to all(include("thread id": Thread.current.object_id.to_s))
      expect(samples.first.locations.map(&:label))
        .to include("Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_testing")

      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, 250)).to be true
      consume_miteruby
      last = samples_for_thread(recorded_miteruby_samples, sampled_thread).first
      expect(last.values.fetch(:"cpu-time")).to eq(150)
      expect(last.values.fetch(:"wall-time")).to be > 0
    ensure
      finish << true if finish
      sampled_thread&.join
    end

    it "marks dead sampled threads until a later profile has no samples for them" do
      sampled_thread = Thread.new {}.join
      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, 100)).to be true
      consume_miteruby
      expect(samples_for_thread(recorded_miteruby_samples, sampled_thread).size).to eq(1)
      expect(ObjectSpace.reachable_objects_from(serializer)).to include(sampled_thread)

      GC.start
      GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)

      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, 250)).to be true
      consume_miteruby
      samples = samples_for_thread(recorded_miteruby_samples, sampled_thread)
      expect(samples.first.values.fetch(:"cpu-time")).to eq(150)
      expect(ObjectSpace.reachable_objects_from(serializer)).to include(sampled_thread)

      expect(recorded_miteruby_samples).to be_empty
      expect(ObjectSpace.reachable_objects_from(serializer)).to_not include(sampled_thread)

      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, 300)).to be true
      consume_miteruby
      samples = samples_for_thread(recorded_miteruby_samples, sampled_thread)
      expect(samples.first.values).to include("cpu-time": 1_000_000, "wall-time": 1_000_000)
      serializer.reset_after_fork
      expect(ObjectSpace.reachable_objects_from(serializer)).to_not include(sampled_thread)
    end

    it "returns without recording when empty and does not record a sample twice" do
      consume_miteruby
      expect(recorded_miteruby_samples).to be_empty

      capture_miteruby { publish_miteruby_sample }
      consume_miteruby
      expect(recorded_miteruby_samples).to_not be_empty
      consume_miteruby
      expect(recorded_miteruby_samples).to be_empty
    end

    it "emits thread name and ID pairs before function strings" do
      original_name = Thread.current.name
      Thread.current.name = nil
      threads = []
      capture_miteruby do
        publish_miteruby_sample
        [nil, "miteruby named thread"].each do |name|
          threads << Thread.new do
            Thread.current.name = name
            publish_miteruby_sample
          end
          threads.last.join
        end
      end
      consume_miteruby
      thread_count = cpu_and_wall_time_worker.stats.fetch(:miteruby_interned_threads_entries)
      encoded_profile = recorded_miteruby_profile
      samples = samples_from_pprof(encoded_profile)
      profile = decode_profile(encoded_profile)
      empty_profile = decode_profile(recorded_miteruby_profile)
      fixed_strings = empty_profile.string_table.size
      pairs = profile.string_table.to_a.slice(fixed_strings, thread_count * 2).each_slice(2).to_a

      expect(pairs).to include(*samples.map { |sample| sample.labels.values_at(:"thread name", :"thread id") }.uniq)
      expect(pairs.map(&:first)).to include("main", "miteruby named thread")
      expect(pairs.map(&:last)).to include(*threads.map { |thread| thread.object_id.to_s })
      expect(profile.function[empty_profile.function.size].name).to eq(fixed_strings + thread_count * 2)
    ensure
      threads&.each { |thread| thread.kill.join }
      Thread.current.name = original_name
    end

    it "looks up thread names when recording instead of caching them" do
      original_name = Thread.current.name
      Thread.current.name = "miteruby first name"
      capture_miteruby { publish_miteruby_sample }
      consume_miteruby
      encoded_profile = recorded_miteruby_profile
      expect(samples_for_thread(samples_from_pprof(encoded_profile), Thread.current).map(&:labels))
        .to all(include("thread name": "miteruby first name"))
      expect(decode_profile(encoded_profile).string_table).to include("miteruby first name")

      capture_miteruby { publish_miteruby_sample }
      Thread.current.name = "miteruby second name"
      consume_miteruby
      encoded_profile = recorded_miteruby_profile
      expect(samples_for_thread(samples_from_pprof(encoded_profile), Thread.current).map(&:labels))
        .to all(include("thread name": "miteruby second name"))
      strings = decode_profile(encoded_profile).string_table
      expect(strings).to include("miteruby second name")
      expect(strings).to_not include("miteruby first name")
    ensure
      Thread.current.name = original_name
    end

    it "resolves a finished thread's buffered stack after GC and compaction" do
      sampled_thread = nil
      capture_miteruby do
        publish_miteruby_sample
        sampled_thread = Thread.new do
          Thread.current.name = "miteruby finished thread"
          2.times { publish_miteruby_sample }
        end
        sampled_thread.join
      end
      consume_miteruby
      GC.start
      GC.verify_compaction_references if GC.respond_to?(:verify_compaction_references)

      samples = samples_for_thread(recorded_miteruby_samples, sampled_thread)
        .sort_by { |sample| sample.labels.fetch(:end_timestamp_ns) }
      expect(samples.size).to be >= 2
      expect(samples.first.values).to include("cpu-time": 1_000_000, "wall-time": 1_000_000)
      expect(samples.sum { |sample| sample.values.fetch(:"cpu-time") }).to be > 0
      expect(samples.map(&:labels)).to all(include("thread name": "miteruby finished thread"))
      expect(samples.flat_map(&:locations).map(&:label)).to include("#{self.class.name}#publish_miteruby_sample")
    ensure
      sampled_thread&.join
    end

    it "shows a truncation placeholder for stacks exceeding the capture limit" do
      capture_miteruby { recurse_for_miteruby(700) }
      consume_miteruby

      truncated = recorded_miteruby_samples.find { |sample| sample.locations.first&.label == "Truncated Frames" }
      expect(truncated).to_not be_nil
      expect(truncated.locations.size).to eq(600)
      expect(truncated.locations.map(&:label)).to include("#{self.class.name}#recurse_for_miteruby")
    end

    it "keeps an exactly full stack complete and truncates one additional frame" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      stub_const("MiterubyRecursiveCapture", Class.new do
        def capture(depth)
          if depth.zero?
            Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_mask
          else
            capture(depth - 1)
          end
        end
      end)
      capture = lambda do |depth|
        sampled_thread = Thread.new { MiterubyRecursiveCapture.new.capture(depth) }
        sampled_thread.join
        consume_miteruby
        samples_for_thread(recorded_miteruby_samples, sampled_thread).fetch(0)
      ensure
        sampled_thread&.kill&.join
      end

      base_frames = capture.call(0).locations.size
      complete = capture.call(600 - base_frames)
      expect(complete.locations.size).to eq(600)
      expect(complete.locations.map(&:label)).to_not include("Truncated Frames")
      expect(complete.locations.first.label)
        .to eq("Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_mask")

      truncated = capture.call(601 - base_frames)
      expect(truncated.locations.size).to eq(600)
      expect(truncated.locations.first.label).to eq("Truncated Frames")
    end

    it "preserves frame identity with an unknown line beyond the bytecode position limit" do
      capture_miteruby {}
      described_class::Testing._native_miteruby_read_sample_headers
      stub_const("MiterubyLargeMethod", Class.new)
      MiterubyLargeMethod.class_eval(
        "def capture; value = 0; #{"value += 1; " * 20_000}" \
          "Datadog::Profiling::Collectors::CpuAndWallTimeWorker::Testing._native_miteruby_sample_event_publish_mask; end",
        __FILE__,
        __LINE__ - 3,
      )

      MiterubyLargeMethod.new.capture
      consume_miteruby

      expect(recorded_miteruby_samples.flat_map(&:locations)).to include(
        ProfileHelpers::Frame.new("MiterubyLargeMethod#capture", __FILE__, 0),
      )
    end

    it "reports a finished thread's stack as unavailable" do
      sampled_thread = Thread.new {}
      sampled_thread.join
      expect(described_class::Testing._native_miteruby_sample_event_publish_testing(sampled_thread, -1)).to be true

      expect(described_class::Testing._native_miteruby_read_sample_headers).to contain_exactly(
        stack_truncated: false,
        frame_count: 0,
        cpu_time_ns: -1,
      )
    end
  end

  describe "._native_hold_signals and _native_resume_signals" do
    it "blocks/unblocks interruptions for the current thread" do
      expect(described_class::Testing._native_is_sigprof_blocked_in_current_thread).to be false

      described_class._native_hold_signals

      expect(described_class::Testing._native_is_sigprof_blocked_in_current_thread).to be true

      described_class._native_resume_signals

      expect(described_class::Testing._native_is_sigprof_blocked_in_current_thread).to be false
    end
  end

  def wait_until_running
    cpu_and_wall_time_worker.wait_until_running
  end

  def start_miteruby_consumer_for_manual_samples
    sampling_threads = Queue.new
    allow(described_class).to receive(:_native_sampling_loop).and_wrap_original do |original, worker|
      sampling_threads << Thread.current
      original.call(worker)
    end

    cpu_and_wall_time_worker.start
    wait_until_running
    sampling_thread = sampling_threads.pop
    # A background sample arriving after a wakeup can stay below the buffer's notification threshold indefinitely.
    described_class._native_stop(cpu_and_wall_time_worker, sampling_thread)
    expect(sampling_thread.join(5)).to equal(sampling_thread)
    consumer_threads.pop
  end

  # This is useful because in a bunch of tests above we want to assert on properties of the samples, and having GC
  # and profiler overhead samples is a source of randomness which causes flakiness in the assertions.
  #
  # We have separate specs that assert on these behaviors.
  def samples_from_pprof_without_gc_and_overhead(encoded_profile)
    samples_from_pprof(encoded_profile)
      .reject { |it| it.locations&.first&.path == "Garbage Collection" }
      .reject { |it| it.labels.include?(:"profiler overhead") }
  end

  def build_another_instance
    described_class.new(**worker_settings)
  end

  def build_thread_context_collector(**options)
    Datadog::Profiling::Collectors::ThreadContext.for_testing(
      recorder: Datadog::Profiling::StackRecorder.for_testing(
        alloc_samples_enabled: true,
        heap_samples_enabled: heap_profiling_enabled,
        heap_size_enabled: heap_profiling_enabled,
        **stack_recorder_options,
      ),
      endpoint_collection_enabled: endpoint_collection_enabled,
      # The worker triggers the global reset itself when it starts, so we don't want `for_testing` to also do it here
      # (it would interfere with the state these tests carefully set up).
      trigger_global_reset: false,
      **options,
    )
  end
end

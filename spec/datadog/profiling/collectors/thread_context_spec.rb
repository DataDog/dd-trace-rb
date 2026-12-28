require "datadog/profiling/spec_helper"
require "datadog/profiling/collectors/thread_context"

RSpec.describe Datadog::Profiling::Collectors::ThreadContext do
  before do
    @clean_threads_required = false
    skip_if_profiling_not_supported

    @clean_threads_required = true
    testing_threads.each { ready_queue.pop }
    # Make sure all threads have reached the `sleep` before moving on
    loop_until { testing_threads.all? { |t| t.status == "sleep" } }
    expect(Thread.list).to include(*testing_threads)
  end

  # Not a let because prepare_serialize should run before every call to serialize
  def recorder
    described_class::Testing._native_prepare_serialize(thread_context_collector)
  end
  let(:ready_queue) { Queue.new }
  let(:t1) do
    Thread.new(ready_queue) do |ready_queue|
      inside_t1 do
        ready_queue << true
        sleep
      end
    end
  end
  let(:t2) do
    Thread.new(ready_queue) do |ready_queue|
      ready_queue << true
      sleep
    end
  end
  let(:t3) do
    Thread.new(ready_queue) do |ready_queue|
      ready_queue << true
      sleep
    end
  end
  let(:testing_threads) { [t1, t2, t3] }
  let(:testing_threads_and_current) { [*testing_threads, Thread.current] }
  let(:max_frames) { 600 }

  let(:pprof_result) { recorder.serialize! }
  let(:samples) { samples_from_pprof(pprof_result) }
  let(:invalid_time) { -1 }
  let(:one_second_in_ns) { 1_000_000_000 }
  let(:tracer) { nil }
  let(:endpoint_collection_enabled) { true }

  let(:waiting_for_gvl_threshold_ns) { 222_333_444 }
  let(:otel_context_enabled) { false }
  let(:native_filenames_enabled) { false }
  let(:show_classes) { true }

  subject(:thread_context_collector) do
    collector = described_class.new(
      recorder: Datadog::Profiling::StackRecorder.for_testing(alloc_samples_enabled: true),
      max_frames: max_frames,
      tracer: tracer,
      endpoint_collection_enabled: endpoint_collection_enabled,
      otel_context_enabled: otel_context_enabled,
      native_filenames_enabled: native_filenames_enabled,
      show_classes: show_classes,
    )
    # This simulates how every profiling start/restart also resets the state.
    described_class::Testing._native_global_reset_per_thread_context(collector)
    collector
  end

  after do
    if @clean_threads_required
      testing_threads.each do |thread|
        thread.kill
        thread.join
      end
    end
  end

  def sample(allow_exception: false)
    described_class::Testing._native_sample(thread_context_collector, allow_exception)
  end

  def remove_per_thread_context_for(thread)
    # We always touch the subject because initializing the collector will eagerly build/restore contexts (with reset)
    # and we want to still simulate a missing context (e.g. pretend as if it's a new thread that showed after the reset)
    thread_context_collector
    described_class::Testing._native_remove_per_thread_context_for(thread)
  end

  def global_reset_per_thread_context
    described_class::Testing._native_global_reset_per_thread_context(thread_context_collector)
  end

  def on_gc_start
    described_class::Testing._native_on_gc_start(thread_context_collector)
  end

  def on_gc_finish
    described_class::Testing._native_on_gc_finish(thread_context_collector)
  end

  def sample_after_gc
    described_class::Testing._native_sample_after_gc(thread_context_collector)
  end

  def sample_allocation(weight:, new_object: Object.new)
    described_class::Testing._native_sample_allocation(thread_context_collector, weight, new_object)
  end

  def sample_skipped_allocation_samples(skipped_samples)
    described_class::Testing._native_sample_skipped_allocation_samples(thread_context_collector, skipped_samples)
  end

  def on_gvl_waiting(thread)
    described_class::Testing._native_on_gvl_waiting(thread)
  end

  def gvl_waiting_at_for(thread)
    described_class::Testing._native_gvl_waiting_at_for(thread)
  end

  def on_gvl_running(thread, threshold_ns = waiting_for_gvl_threshold_ns)
    described_class::Testing._native_on_gvl_running(thread, threshold_ns)
  end

  def on_gvl_released(thread)
    described_class::Testing._native_on_gvl_released(thread)
  end

  def sample_after_gvl_running(thread)
    described_class::Testing._native_sample_after_gvl_running(thread_context_collector, thread)
  end

  def thread_list
    described_class::Testing._native_thread_list
  end

  def per_thread_context
    described_class::Testing._native_per_thread_context(thread_context_collector)
  end

  def stats
    described_class::Testing._native_stats(thread_context_collector)
  end

  def gc_tracking
    described_class::Testing._native_gc_tracking(thread_context_collector)
  end

  def apply_delta_to_cpu_time_at_previous_sample_ns(thread, delta_ns)
    described_class::Testing
      ._native_apply_delta_to_time_at_previous_sample_ns(thread, cpu_time: delta_ns)
  end

  def apply_delta_to_wall_time_at_previous_sample_ns(thread, delta_ns)
    described_class::Testing
      ._native_apply_delta_to_time_at_previous_sample_ns(thread, wall_time: delta_ns)
  end

  def apply_delta_to_gvl_waiting_at_for(thread, delta_ns)
    described_class::Testing._native_apply_delta_to_gvl_waiting_at_for(thread, delta_ns)
  end

  def prepare_sample_inside_signal_handler
    described_class::Testing._native_prepare_sample_inside_signal_handler
  end

  # What's the deal with the `profiler_system_epoch_time_now_ns`? Internally the profiler uses a monotonic clock
  # when measuring wall-time, and then needs to turn it into system time.
  #
  # Since there's no way (that I know of) to get both a monotonic and a system clock timestamp at once, our
  # conversion code gets both in sequence and then uses that for the conversions.
  #
  # For a while in our tests, we were using `Datadog::Core::Utils::Time.as_utc_epoch_ns(Time.now)` directly, but
  # this caused a bunch of flakiness since sometimes the conversion was slightly off from the measurements we got
  # when reading the system clock directly.
  #
  # To solve this flakiness once and for all, the tests were changed to **use the same clock source** as the profiler,
  # thus guaranteeing that if we get a timestamp here (call it t1), and then call the profiler and it gets a timestamp
  # (call it t2), that t2 >= t1 (and vice-versa).
  #
  # Just in case, we still expect any timestamp output by the profiler to very close to the system clock,
  # which is why there's that extra expectation there. (To avoid us missing any bugs if the system clock code
  # in the profiler is ever changed.)

  def profiler_system_epoch_time_now_ns
    result = described_class::Testing._native_system_epoch_time_now_ns(thread_context_collector)
    ten_seconds_ns = 10 * 1e9
    expect(result).to be_within(ten_seconds_ns).of(Datadog::Core::Utils::Time.as_utc_epoch_ns(Time.now))
    result
  end

  # This method exists only so we can look for its name in the stack trace in a few tests
  def inside_t1
    yield
  end

  describe ".new" do
    context "when otel_context_enabled has an invalid value" do
      it "raises an ArgumentError with the value formatted via PRIsVALUE" do
        expect {
          described_class.for_testing(recorder: Datadog::Profiling::StackRecorder.for_testing, otel_context_enabled: :invalid)
        }.to raise_error(ArgumentError, "Unexpected value for otel_context_enabled: :invalid")
      end
    end
  end

  describe "#sample" do
    it "samples all threads" do
      all_threads = Thread.list

      sample

      expect(Thread.list).to eq(all_threads), "Threads finished during this spec, causing flakiness!"

      seen_threads =
        samples
          .reject { |it| it.labels.key?(:"profiler overhead") }
          .map(&:labels).map { |it| it.fetch(:"thread id") }.uniq

      expect(seen_threads.size).to be all_threads.size
    end

    it "tags the samples with the object ids of the Threads they belong to" do
      sample

      expect(samples.map { |it| object_id_from(it.labels.fetch(:"thread id")) })
        .to include(*[Thread.main, t1, t2, t3].map(&:object_id))
    end

    it "includes the thread names" do
      t1.name = "thread t1"
      t2.name = "thread t2"

      sample

      t1_sample = samples_for_thread(samples, t1).first
      t2_sample = samples_for_thread(samples, t2).first

      expect(t1_sample.labels).to include("thread name": "thread t1")
      expect(t2_sample.labels).to include("thread name": "thread t2")
    end

    context "when no thread names are available" do
      # NOTE: As of this writing, the dd-trace-rb spec_helper.rb includes a monkey patch to Thread creation that we use
      # to track specs that leak threads. This means that the invoke_location of every thread will point at the
      # spec_helper in our test suite. Just in case you're looking at the output and being a bit confused :)
      it "uses the thread_invoke_location as a thread name" do
        t1.name = nil
        sample
        t1_sample = samples_for_thread(samples, t1).first

        expect(t1_sample.labels).to include("thread name": per_thread_context.fetch(t1).fetch(:thread_invoke_location))
        expect(t1_sample.labels).to include("thread name": match(/.+\.rb:\d+/))
      end
    end

    it "includes a fallback name for the main thread, when not set" do
      expect(Thread.main.name).to eq("Thread.main") # We set this in the spec_helper.rb

      Thread.main.name = nil

      sample

      expect(samples_for_thread(samples, Thread.main).first.labels).to include("thread name": "main")

      Thread.main.name = "Thread.main"
    end

    it "includes the wall-time elapsed between samples" do
      sample
      wall_time_at_first_sample =
        per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)

      sample
      wall_time_at_second_sample =
        per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)

      t1_samples = samples_for_thread(samples, t1)

      expect(t1_samples.last.values.fetch(:"wall-time")).to be(wall_time_at_second_sample - wall_time_at_first_sample)
    end

    it "tags samples with how many times they were seen" do
      5.times { sample }

      t1_samples = samples_for_thread(samples, t1)

      expect(t1_samples.map(&:values).map { |it| it.fetch(:"cpu-samples") }.reduce(:+)).to eq 5
    end

    context "when a thread is in the middle of garbage collection (on_gc_start called without on_gc_finish)" do
      it do
        on_gc_start

        expect { sample(allow_exception: true) }
          .to raise_error(RuntimeError, /BUG: Unexpected sample during GC/)
      end
    end

    context "cpu-time behavior" do
      it "includes the cpu-time for the samples" do
        t0 = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond)
        5.times { sample }
        samples # to trigger serialization
        t1 = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID, :nanosecond)
        rspec_thread_spent_cpu_time = t1 - t0

        total_cpu_for_rspec_thread =
          samples_for_thread(samples, Thread.current)
            .map { |it| it.values.fetch(:"cpu-time") }
            .reduce(:+)

        expect(total_cpu_for_rspec_thread).to be_between(1, rspec_thread_spent_cpu_time)
      end
    end

    describe "code hotspots" do
      let(:t1_sample) { samples_for_thread(samples, t1).first }

      shared_examples_for "samples without code hotspots information" do
        it "samples successfully" do
          sample

          expect(t1_sample).to_not be_nil
        end

        it 'does not include "local root span id" nor "span id" labels in the samples' do
          sample

          found_labels = t1_sample.labels.keys

          expect(found_labels).to_not include(:"local root span id")
          expect(found_labels).to_not include(:"span id")

          expect(found_labels).to include(:"thread id") # Sanity check
        end
      end

      context "when there is no tracer instance available" do
        let(:tracer) { nil }
        it_behaves_like "samples without code hotspots information"
      end

      context "when tracer has no provider API" do
        let(:tracer) { double("Tracer without provider API") }
        it_behaves_like "samples without code hotspots information"
      end

      context "when tracer provider is nil" do
        let(:tracer) { double("Tracer with nil provider", provider: nil) }
        it_behaves_like "samples without code hotspots information"
      end

      context "when there is a tracer instance available" do
        let(:tracer) { Datadog::Tracing.send(:tracer) }

        after { Datadog::Tracing.shutdown! }

        context "when thread does not have a tracer context" do
          # NOTE: Since t1 is newly created for this test, and never had any active trace, it won't have a context
          it_behaves_like "samples without code hotspots information"
        end

        context "when thread has a tracer context, but no trace is in progress" do
          before { tracer.active_trace(t1) } # Trigger context setting
          it_behaves_like "samples without code hotspots information"
        end

        context "when thread has a tracer context, and a trace is in progress" do
          let(:root_span_type) { "not-web" }
          let(:allow_invalid_ids) { false }

          let(:t1) do
            Thread.new(ready_queue) do |ready_queue|
              Datadog::Tracing.trace("profiler.test", type: root_span_type) do |_span, trace|
                @t1_trace = trace

                Datadog::Tracing.trace("profiler.test.inner") do |inner_span|
                  @t1_span_id = inner_span.id
                  @t1_local_root_span_id = trace.send(:root_span).id
                  ready_queue << true
                  sleep
                end
              end
            end
          end

          before do
            unless allow_invalid_ids
              expect(@t1_span_id.to_i).to be > 0
              expect(@t1_local_root_span_id.to_i).to be > 0
            end
          end

          it 'includes "local root span id" and "span id" labels in the samples' do
            expect(@t1_span_id).to_not be @t1_local_root_span_id

            sample

            expect(t1_sample.labels).to include(
              "local root span id": @t1_local_root_span_id.to_i,
              "span id": @t1_span_id.to_i,
            )
          end

          it 'does not include the "trace endpoint" label' do
            sample

            expect(t1_sample.labels).to_not include("trace endpoint": anything)
          end

          shared_examples_for "samples with code hotspots information" do
            it 'includes the "trace endpoint" label in the samples' do
              sample

              expect(t1_sample.labels).to include("trace endpoint": "profiler.test")
            end

            context "when endpoint_collection_enabled is false" do
              let(:endpoint_collection_enabled) { false }

              it 'still includes "local root span id" and "span id" labels in the samples' do
                sample

                expect(t1_sample.labels).to include(
                  "local root span id": @t1_local_root_span_id.to_i,
                  "span id": @t1_span_id.to_i,
                )
              end

              it 'does not include the "trace endpoint" label' do
                sample

                expect(t1_sample.labels).to_not include("trace endpoint": anything)
              end
            end

            describe "trace vs root span resource mutation" do
              let(:t1) do
                Thread.new(ready_queue) do |ready_queue|
                  Datadog::Tracing.trace("profiler.test", type: root_span_type) do |span, trace|
                    trace.resource = trace_resource
                    span.resource = root_span_resource

                    Datadog::Tracing.trace("profiler.test.inner") do |inner_span|
                      @t1_span_id = inner_span.id
                      @t1_local_root_span_id = trace.send(:root_span).id
                      ready_queue << true
                      sleep
                    end
                  end
                end
              end

              context "when the trace resource is nil but the root span resource is not nil" do
                let(:trace_resource) { nil }
                let(:root_span_resource) { "root_span_resource" }

                it 'includes the "trace endpoint" label in the samples with the root span resource' do
                  sample

                  expect(t1_sample.labels).to include("trace endpoint": "root_span_resource")
                end
              end

              context "when both the trace resource and the root span resource are specified" do
                let(:trace_resource) { "trace_resource" }
                let(:root_span_resource) { "root_span_resource" }

                it 'includes the "trace endpoint" label in the samples with the trace resource' do
                  sample

                  expect(t1_sample.labels).to include("trace endpoint": "trace_resource")
                end
              end

              context "when both the trace resource and the root span resource are nil" do
                let(:trace_resource) { nil }
                let(:root_span_resource) { nil }

                it 'does not include the "trace endpoint" label' do
                  sample

                  expect(t1_sample.labels.keys).to_not include(:"trace endpoint")
                end
              end
            end

            context "when resource is changed after a sample was taken" do
              before do
                sample
                @t1_trace.resource = "changed_after_first_sample"
              end

              it 'changes the "trace endpoint" label in all samples' do
                sample

                t1_samples = samples_for_thread(samples, t1)

                expect(t1_samples)
                  .to all have_attributes(labels: include("trace endpoint": "changed_after_first_sample"))
                expect(t1_samples.map(&:values).map { |it| it.fetch(:"cpu-samples") }.reduce(:+)).to eq 2
              end

              context "when the resource is changed multiple times" do
                it 'changes the "trace endpoint" label in all samples' do
                  sample

                  @t1_trace.resource = "changed_after_second_sample"

                  sample

                  t1_samples = samples_for_thread(samples, t1)

                  expect(t1_samples)
                    .to all have_attributes(labels: include("trace endpoint": "changed_after_second_sample"))
                  expect(t1_samples.map(&:values).map { |it| it.fetch(:"cpu-samples") }.reduce(:+)).to eq 3
                end
              end
            end
          end

          context "when local root span type is web" do
            let(:root_span_type) { "web" }

            it_behaves_like "samples with code hotspots information"
          end

          # Used by the rack integration with request_queuing: true
          context "when local root span type is proxy" do
            let(:root_span_type) { "proxy" }

            it_behaves_like "samples with code hotspots information"
          end

          context "when local root span type is worker" do
            let(:root_span_type) { "worker" }

            it_behaves_like "samples with code hotspots information"
          end

          def self.otel_sdk_available?
            require "opentelemetry/sdk"
            true
          rescue LoadError
            false
          end

          def self.otel_otlp_exporter_available?
            require "opentelemetry-exporter-otlp"
            true
          rescue LoadError
            false
          end

          # When opentelemetry-sdk is on the Gemfile, but not opentelemetry-exporter-otlp
          context "when trace comes from otel sdk", if: otel_sdk_available? && !otel_otlp_exporter_available? do
            let(:otel_tracer) do
              require "datadog/opentelemetry"

              OpenTelemetry::SDK.configure
              OpenTelemetry.tracer_provider.tracer("datadog-profiling-test")
            end

            let(:t1) do
              Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                otel_tracer.in_span("profiler.test") do
                  @t1_span_id = Datadog::Tracing.correlation.span_id
                  @t1_local_root_span_id = Datadog::Tracing.correlation.span_id
                  ready_queue << true
                  sleep
                end
              end
            end

            before do
              # The otel span key is only lazily extracted after the first sample, so we take that first sample and
              # throw it away to give it the opportunity to initialize.
              sample
              recorder.serialize!
            end

            it 'includes "local root span id" and "span id" labels in the samples' do
              sample

              expect(t1_sample.labels).to include(
                "local root span id": @t1_local_root_span_id.to_i,
                "span id": @t1_span_id.to_i,
              )
            end

            it 'does not include the "trace endpoint" label' do
              sample

              expect(t1_sample.labels).to_not include("trace endpoint": anything)
            end

            describe "accessing the current span" do
              before do
                allow(Datadog.logger).to receive(:error)

                # initialize otel context reading
                sample
                # clear samples
                recorder.serialize!
              end

              it "does not try to hash the CURRENT_SPAN_KEY" do
                inner_check_ran = false

                otel_tracer.in_span("profiler.test") do |_span|
                  expect(OpenTelemetry::Trace.const_get(:CURRENT_SPAN_KEY)).to_not receive(:hash)

                  sample_allocation(weight: 1)

                  inner_check_ran = true
                end

                expect(inner_check_ran).to be true
              end
            end

            context "when there are multiple otel spans nested" do
              let(:t1) do
                Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                  otel_tracer.in_span("profiler.test") do
                    @t1_local_root_span_id = Datadog::Tracing.correlation.span_id
                    otel_tracer.in_span("profiler.test.nested.1") do
                      otel_tracer.in_span("profiler.test.nested.2") do
                        otel_tracer.in_span("profiler.test.nested.3") do
                          @t1_span_id = Datadog::Tracing.correlation.span_id
                          ready_queue << true
                          sleep
                        end
                      end
                    end
                  end
                end
              end

              it 'includes "local root span id" and "span id" labels in the samples' do
                sample

                expect(t1_sample.labels).to include(
                  "local root span id": @t1_local_root_span_id.to_i,
                  "span id": @t1_span_id.to_i,
                )
              end
            end

            context "mixing of otel sdk and datadog" do
              context "when top-level span is started from datadog" do
                let(:t1) do
                  Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                    Datadog::Tracing.trace("profiler.test", type: :web) do |_span, trace|
                      trace.resource = "example_resource"

                      @t1_local_root_span_id = Datadog::Tracing.correlation.span_id
                      otel_tracer.in_span("profiler.test.nested.1") do
                        Datadog::Tracing.trace("profiler.test.nested.2") do
                          otel_tracer.in_span("profiler.test.nested.3") do
                            Datadog::Tracing.trace("profiler.test.nested.4") do
                              @t1_span_id = Datadog::Tracing.correlation.span_id
                              ready_queue << true
                              sleep
                            end
                          end
                        end
                      end
                    end
                  end
                end

                it "uses the local root span id from the top-level span, and the span id from the leaf span" do
                  sample

                  expect(t1_sample.labels).to include(
                    "local root span id": @t1_local_root_span_id.to_i,
                    "span id": @t1_span_id.to_i,
                  )
                end

                it 'includes the "trace endpoint" label in the samples with the trace resource' do
                  sample

                  expect(t1_sample.labels).to include("trace endpoint": "example_resource")
                end
              end

              context "when top-level span is started from otel" do
                let(:t1) do
                  Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                    otel_tracer.in_span("profiler.test") do
                      @t1_local_root_span_id = Datadog::Tracing.correlation.span_id
                      otel_tracer.in_span("profiler.test.nested.1") do
                        Datadog::Tracing.trace("profiler.test.nested.2") do
                          otel_tracer.in_span("profiler.test.nested.3") do
                            Datadog::Tracing.trace("profiler.test.nested.4") do
                              @t1_span_id = Datadog::Tracing.correlation.span_id
                              ready_queue << true
                              sleep
                            end
                          end
                        end
                      end
                    end
                  end
                end

                it "uses the local root span id from the top-level span, and the span id from the leaf span" do
                  sample

                  expect(t1_sample.labels).to include(
                    "local root span id": @t1_local_root_span_id.to_i,
                    "span id": @t1_span_id.to_i,
                  )
                end
              end
            end
          end

          # When opentelemetry-sdk AND opentelemetry-exporter-otlp are on the Gemfile
          context(
            "when trace comes from otel sdk and the ddtrace otel support is not loaded",
            if: otel_sdk_available? && otel_otlp_exporter_available?,
          ) do
            let(:otel_tracer) do
              if defined?(Datadog::OpenTelemetry::LOADED)
                raise "This test should not be run with the ddtrace otel support loaded. " \
                  "Make sure that no `require 'datadog/opentelemetry'` runs when testing this spec."
              end

              OpenTelemetry::SDK.configure
              OpenTelemetry.tracer_provider.tracer("ddtrace-profiling-test")
            end
            let(:otel_context_enabled) { :both }
            let(:t1) do
              Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                otel_tracer.in_span("profiler.test") do |span|
                  @t1_span_id = otel_span_id_to_i(span.context.span_id)
                  @t1_local_root_span_id = @t1_span_id
                  ready_queue << true
                  sleep
                end
              end
            end

            let(:otel_span_key_warmup) { true }

            before do
              # The otel span key is only lazily extracted after the first sample, so we take that first sample and
              # throw it away to give it the opportunity to initialize.
              if otel_span_key_warmup
                sample
                recorder.serialize!
              end
            end

            after do
              OpenTelemetry.tracer_provider.shutdown
            end

            def otel_span_id_to_i(span_id)
              span_id.unpack1("Q>").to_i
            end

            it 'includes "local root span id" and "span id" labels in the samples' do
              sample

              expect(t1_sample.labels).to include(
                "local root span id": @t1_local_root_span_id.to_i,
                "span id": @t1_span_id.to_i,
              )
            end

            it 'does not include the "trace endpoint" label' do
              sample

              expect(t1_sample.labels).to_not include("trace endpoint": anything)
            end

            describe "reading CURRENT_SPAN_KEY into otel_current_span_key" do
              let(:otel_span_key_warmup) { false }

              let!(:ran_log) { [] }

              let(:setup_failure) do
                log = ran_log

                stub_const(
                  "OpenTelemetry::Trace",
                  Module.new do
                    define_singleton_method(:const_missing) do |_value|
                      log << :ran_code
                      raise "Simulated failure"
                    end
                  end,
                )
              end

              context "when an exception is raised" do
                it "does not leave the exception pending" do
                  setup_failure

                  sample

                  expect($!).to be nil
                  expect(ran_log).to eq [:ran_code]
                end
              end
            end

            describe "accessing the current span" do
              before do
                allow(OpenTelemetry.logger).to receive(:error)

                # initialize otel context reading
                sample
                # clear samples
                recorder.serialize!
              end

              it "does not try to hash the CURRENT_SPAN_KEY" do
                inner_check_ran = false

                otel_tracer.in_span("profiler.test") do |_span|
                  expect(OpenTelemetry::Trace.const_get(:CURRENT_SPAN_KEY)).to_not receive(:hash)

                  sample_allocation(weight: 1)

                  inner_check_ran = true
                end

                expect(inner_check_ran).to be true
              end

              context "when there are more than MAX_SAFE_LOOKUP_SIZE entries in the otel context" do
                let(:max_safe_lookup_size) { 16 } # Value of MAX_SAFE_LOOKUP_SIZE in C code

                it "does not try to look up the context" do
                  otel_tracer.in_span("profiler.test") do |_span|
                    current_size = OpenTelemetry::Context.current.instance_variable_get(:@entries).size

                    OpenTelemetry::Context.with_values(
                      Array.new(max_safe_lookup_size + 1 - current_size) { |it| ["key_#{it}", it] }.to_h,
                    ) do
                      sample_allocation(weight: 12)
                    end

                    OpenTelemetry::Context.with_values(
                      Array.new(max_safe_lookup_size - current_size) { |it| ["key_#{it}", it] }.to_h,
                    ) do
                      sample_allocation(weight: 34)
                    end
                  end

                  result = samples_for_thread(samples, Thread.current)

                  expect(result.size).to be 2
                  expect(result.find { |it| it.values.fetch(:"alloc-samples") == 12 }.labels.keys)
                    .to_not include(:"local root span id", :"span id")
                  expect(result.find { |it| it.values.fetch(:"alloc-samples") == 34 }.labels.keys)
                    .to include(:"local root span id", :"span id")
                end
              end
            end

            context "when otel_context_enabled is false" do
              let(:otel_context_enabled) { false }

              it 'does not include "local root span id" or "span id" labels in the samples' do
                sample

                expect(t1_sample.labels.keys).to_not include(:"local root span id", :"span id")
              end
            end

            context "when there are multiple otel spans nested" do
              let(:t1) do
                Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                  otel_tracer.in_span("profiler.test") do |root_span|
                    @t1_local_root_span_id = otel_span_id_to_i(root_span.context.span_id)
                    otel_tracer.in_span("profiler.test.nested.1") do
                      otel_tracer.in_span("profiler.test.nested.2") do
                        otel_tracer.in_span("profiler.test.nested.3") do |leaf_span|
                          @t1_span_id = otel_span_id_to_i(leaf_span.context.span_id)
                          ready_queue << true
                          sleep
                        end
                      end
                    end
                  end
                end
              end

              it 'includes "local root span id" and "span id" labels in the samples' do
                sample

                expect(t1_sample.labels).to include(
                  "local root span id": @t1_local_root_span_id.to_i,
                  "span id": @t1_span_id.to_i,
                )
              end
            end

            context "when the context storage contains spans related to multiple traces" do
              let(:t1) do
                Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                  otel_tracer.in_span("another.trace") do # <-- Is ignored
                    OpenTelemetry::Trace.with_span(
                      otel_tracer.start_span("profiler.test", with_parent: OpenTelemetry::Context.empty),
                    ) do |root_span|
                      @t1_local_root_span_id = otel_span_id_to_i(root_span.context.span_id)
                      otel_tracer.in_span("profiler.test.nested.1") do |leaf_span|
                        @t1_span_id = otel_span_id_to_i(leaf_span.context.span_id)
                        ready_queue << true
                        sleep
                      end
                    end
                  end
                end
              end

              it 'includes "local root span id" and "span id" labels in the samples' do
                sample

                expect(t1_sample.labels).to include(
                  "local root span id": @t1_local_root_span_id.to_i,
                  "span id": @t1_span_id.to_i,
                )
              end
            end

            context "when local root span kind is :server" do
              let(:t1) do
                Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                  otel_tracer.in_span("profiler.test", kind: :server) do |span|
                    @t1_span_id = otel_span_id_to_i(span.context.span_id)
                    @t1_local_root_span_id = @t1_span_id
                    ready_queue << true
                    sleep
                  end
                end
              end

              it 'includes the "trace endpoint" label' do
                sample

                expect(t1_sample.labels).to include("trace endpoint": "profiler.test")
              end

              context "when there are multiple otel spans nested" do
                let(:t1) do
                  Thread.new(ready_queue, otel_tracer) do |ready_queue, otel_tracer|
                    otel_tracer.in_span("profiler.test", kind: :server) do |root_span|
                      @t1_local_root_span_id = otel_span_id_to_i(root_span.context.span_id)
                      otel_tracer.in_span("profiler.test.nested.1") do
                        otel_tracer.in_span("profiler.test.nested.2") do
                          otel_tracer.in_span("profiler.test.nested.3") do |leaf_span|
                            @t1_span_id = otel_span_id_to_i(leaf_span.context.span_id)
                            ready_queue << true
                            sleep
                          end
                        end
                      end
                    end
                  end
                end

                it 'includes the "trace endpoint" label set to the root span name' do
                  sample

                  expect(t1_sample.labels).to include("trace endpoint": "profiler.test")
                end
              end

              context "when endpoint_collection_enabled is false" do
                let(:endpoint_collection_enabled) { false }

                it 'still includes "local root span id" and "span id" labels in the samples' do
                  sample

                  expect(t1_sample.labels).to include(
                    "local root span id": @t1_local_root_span_id.to_i,
                    "span id": @t1_span_id.to_i,
                  )
                end

                it 'does not include the "trace endpoint" label' do
                  sample

                  expect(t1_sample.labels).to_not include("trace endpoint": anything)
                end
              end
            end

            context "when current span is invalid" do
              let(:allow_invalid_ids) { true }

              let(:t1) do
                Thread.new(ready_queue, otel_tracer) do |ready_queue, _otel_tracer|
                  OpenTelemetry::Trace.with_span(OpenTelemetry::Trace::Span::INVALID) do |span|
                    @t1_span_id = otel_span_id_to_i(span.context.span_id)
                    @t1_local_root_span_id = @t1_span_id
                    ready_queue << true
                    sleep
                  end
                end
              end

              before do
                expect(@t1_span_id).to be 0
              end

              it 'does not include the "local root span id" and "span id" labels in the samples' do
                sample

                expect(t1_sample.labels).to_not include(
                  "local root span id": anything,
                  "span id": anything,
                )
              end
            end
          end

          context "when trace comes from otel sdk (warning)", unless: otel_sdk_available? do
            it "is not being tested" do
              skip "Skipping OpenTelemetry tests because `opentelemetry-sdk` gem is not available"
            end
          end

          context "when trace comes from otel sdk (warning)", if: otel_sdk_available? do
            not_being_tested = otel_otlp_exporter_available? ? "otel sdk WITH ddtrace" : "otel sdk WITHOUT ddtrace"

            it "#{not_being_tested} is not being tested" do
              skip "The tests for otel sdk WITH and WITHOUT ddtrace are mutually exclusive, because ddtrace monkey " \
                "patches the otel sdk in a way that makes it hard to remove. To test both configurations, run this " \
                "spec with and without `opentelemetry-exporter-otlp` on your Gemfile (hint: can be done using appraisals)."
            end
          end
        end
      end
    end

    it "records profiler overhead as a placeholder stack" do
      sample

      profiler_overhead_samples = samples.select { |it| it.labels.key?(:"profiler overhead") }

      expect(profiler_overhead_samples.size).to be 1

      overhead_sample = profiler_overhead_samples.first
      expect(overhead_sample.locations.map(&:label)).to eq ["sampling"]
      root = File.expand_path("../../../..", __dir__)
      expect(overhead_sample.locations.map(&:path)).to eq ["#{root}/lib/datadog/profiling/collectors/thread_context.rb"]
      expect(overhead_sample.labels).to include("profiler overhead": 1, "thread id": "0", "thread name": "Datadog::Profiling::Sampling")
      expect(overhead_sample.values.fetch(:"wall-time")).to be >= 0
      expect(overhead_sample.values.fetch(:"cpu-time")).to be >= 0
    end

    describe "timeline support" do
      it "includes a end_timestamp_ns containing epoch time in every sample" do
        time_before = profiler_system_epoch_time_now_ns
        sample
        time_after = profiler_system_epoch_time_now_ns

        expect(samples.first.labels).to include(end_timestamp_ns: be_between(time_before, time_after))
      end

      context "when thread starts Waiting for GVL" do
        before do
          skip_if_gvl_profiling_not_supported(self)

          sample # trigger context creation
          recorder.serialize! # flush sample

          @previous_sample_timestamp_ns = per_thread_context.dig(t1, :wall_time_at_previous_sample_ns)

          @time_before_gvl_waiting = profiler_system_epoch_time_now_ns
          on_gvl_waiting(t1)
          @time_after_gvl_waiting = profiler_system_epoch_time_now_ns

          @gvl_waiting_at = gvl_waiting_at_for(t1)

          expect(@gvl_waiting_at).to be >= @previous_sample_timestamp_ns
        end

        it "records a first sample to represent the time between the previous sample and the start of Waiting for GVL" do
          sample

          first_sample = samples_for_thread(samples, t1, expected_size: 2).first

          expect(first_sample.values.fetch(:"wall-time")).to be(@gvl_waiting_at - @previous_sample_timestamp_ns)
          expect(first_sample.labels).to include(
            state: "sleeping",
            end_timestamp_ns: be_between(@time_before_gvl_waiting, @time_after_gvl_waiting),
          )
        end

        it "records a second sample to represent the time spent Waiting for GVL" do
          time_before_sample = profiler_system_epoch_time_now_ns
          sample
          time_after_sample = profiler_system_epoch_time_now_ns

          second_sample = samples_for_thread(samples, t1, expected_size: 2).last

          expect(second_sample.values.fetch(:"wall-time"))
            .to be(per_thread_context.dig(t1, :wall_time_at_previous_sample_ns) - @gvl_waiting_at)
          expect(second_sample.labels).to include(
            state: "waiting for gvl",
            end_timestamp_ns: be_between(time_before_sample, time_after_sample),
          )
        end

        context "cpu-time behavior" do
          before do
            apply_delta_to_cpu_time_at_previous_sample_ns(t1, -12345) # Rewind back cpu-clock since previous sample
          end

          it "assigns all the cpu-time to the sample before Waiting for GVL started" do
            sample

            first_sample, second_sample = samples_for_thread(samples, t1, expected_size: 2)

            expect(first_sample.values.fetch(:"cpu-time")).to be >= 12345
            expect(second_sample.values.fetch(:"cpu-time")).to be 0
          end
        end
      end

      context "when thread is Waiting for GVL" do
        before do
          skip_if_gvl_profiling_not_supported(self)

          sample # trigger context creation
          on_gvl_waiting(t1)
          sample # trigger creation of sample representing the period before Waiting for GVL
          recorder.serialize! # flush previous samples
        end

        def sample_and_check(expected_state:)
          monotonic_time_before_sample = per_thread_context.dig(t1, :wall_time_at_previous_sample_ns)
          time_before_sample = profiler_system_epoch_time_now_ns
          monotonic_time_sanity_check = Datadog::Core::Utils::Time.get_time(:nanosecond)

          sample

          time_after_sample = profiler_system_epoch_time_now_ns
          monotonic_time_after_sample = per_thread_context.dig(t1, :wall_time_at_previous_sample_ns)

          expect(monotonic_time_after_sample).to be >= monotonic_time_sanity_check

          latest_sample = sample_for_thread(samples_from_pprof(recorder.serialize!), t1)

          expect(latest_sample.values.fetch(:"wall-time"))
            .to be(monotonic_time_after_sample - monotonic_time_before_sample)
          expect(latest_sample.labels).to include(
            state: expected_state,
            end_timestamp_ns: be_between(time_before_sample, time_after_sample),
          )

          latest_sample
        end

        it "records a new Waiting for GVL sample on every subsequent sample" do
          3.times { sample_and_check(expected_state: "waiting for gvl") }
        end

        it "does not change the gvl_waiting_at" do
          value_before = gvl_waiting_at_for(t1)

          sample

          expect(gvl_waiting_at_for(t1)).to be value_before
          expect(gvl_waiting_at_for(t1)).to be > 0
        end

        context "cpu-time behavior" do
          before do
            apply_delta_to_cpu_time_at_previous_sample_ns(t1, -12345) # Rewind back cpu-clock since previous sample
          end

          it "does not assign any cpu-time to the Waiting for GVL samples" do
            3.times do
              latest_sample = sample_and_check(expected_state: "waiting for gvl")

              expect(latest_sample.values.fetch(:"cpu-time")).to be 0
            end
          end
        end

        context "when thread is ready to run again" do
          before { on_gvl_running(t1) }

          context "when Waiting for GVL duration >= the threshold" do
            let(:waiting_for_gvl_threshold_ns) { 0 }

            it "records a last Waiting for GVL sample" do
              sample_and_check(expected_state: "waiting for gvl")
            end

            it "resets the gvl_waiting_at to 0 (not waiting)" do
              expect(gvl_waiting_at_for(t1)).to be < 0

              expect { sample }.to change { gvl_waiting_at_for(t1) }
                .from(gvl_waiting_at_for(t1))
                .to(0)
            end

            it "does not record a new Waiting for GVL sample afterwards" do
              sample # last Waiting for GVL sample
              recorder.serialize! # flush previous samples

              3.times { sample_and_check(expected_state: "sleeping") }
            end

            context "cpu-time behavior" do
              it "assigns all the cpu-time to samples only after Waiting for GVL ends" do
                apply_delta_to_cpu_time_at_previous_sample_ns(t1, -12345) # Rewind back cpu-clock since previous sample

                sample # last Waiting for GVL sample

                latest_sample = sample_for_thread(samples_from_pprof(recorder.serialize!), t1)
                expect(latest_sample.values.fetch(:"cpu-time")).to be 0

                latest_sample = sample_and_check(expected_state: "had cpu")
                # This is >= and not == because while we "wait" for the thread to be marked as sleeping, we can't control
                # if it was already completely done and stays put with no extra CPU. This caused flakiness (with valgrind) in
                # https://github.com/DataDog/ruby-guild/issues/329 .
                expect(latest_sample.values.fetch(:"cpu-time")).to be >= 12345
              end
            end
          end

          context "when Waiting for GVL duration < the threshold" do
            let(:waiting_for_gvl_threshold_ns) { 1_000_000_000 }

            it "records a regular sample" do
              expect(gvl_waiting_at_for(t1)).to eq 0

              # This is a rare situation (but can still happen) -- the thread was Waiting for GVL on the previous sample,
              # but the overall duration of the Waiting for GVL was below the threshold. This means that on_gvl_running
              # clears the Waiting for GVL state, and the next sample is immediately back to being a regular sample.
              #
              # Because the state has been cleared immediately, the next sample is a regular one. We effectively ignore
              # a small time period that was still Waiting for GVL as a means to reduce overhead.

              sample_and_check(expected_state: "sleeping")
            end
          end
        end

        context "when a thread's 'Waiting for GVL' starts concurrent with/in the middle of a sample" do
          let(:one_hour_in_ns) { 60 * 60 * one_second_in_ns }

          before do
            skip_if_gvl_profiling_not_supported(self)

            thread_context_collector # trigger context creation

            @wall_time_at_context_creation = per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)

            # Simulate a "Waiting for GVL" that started "after" our sample below by just pushing it to the future
            on_gvl_waiting(t1)
            @on_gvl_waiting_at = per_thread_context.fetch(t1).fetch(:gvl_waiting_at)
            apply_delta_to_gvl_waiting_at_for(t1, one_hour_in_ns)

            expect(gvl_waiting_at_for(t1)).to eq(@on_gvl_waiting_at + one_hour_in_ns)
          end

          it "records a single sample with the elapsed time up to the (fake) start of the wait, and doesn't advance the clock" do
            # We don't expect an exception here if this is correct, but if it's not, we want to see an exception
            # rather than the unsafe API call checker firing
            sample(allow_exception: true)

            expect(sample_for_thread(samples, t1).values.fetch(:"wall-time")).to eq(
              (@on_gvl_waiting_at - @wall_time_at_context_creation) + one_hour_in_ns,
            )

            expect(per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)).to eq gvl_waiting_at_for(t1)
          end
        end
      end
    end

    context "when a thread is frozen" do
      it "samples the frozen thread using the per-thread context created before freeze" do
        t1.freeze

        sample

        expect(samples_for_thread(samples, t1)).to_not be_empty
      end

      it "raises FrozenError if the thread is frozen before the first ThreadContext.new or before the TracePoint runs" do
        remove_per_thread_context_for(t1)
        t1.freeze

        expect {
          sample(allow_exception: true)
        }.to raise_error(FrozenError, "Cannot setup profiler state for Thread #{t1} because it is frozen. Please avoid freezing Thread instances and/or report the issue to dd-trace-rb")
      end
    end

    context "when cpu-time goes backwards" do
      before do
        sample

        # Make it look like the previous sample took place in the future
        apply_delta_to_cpu_time_at_previous_sample_ns(t1, 60 * 60 * one_second_in_ns)
      end

      it "raises an exception" do
        expect { sample(allow_exception: true) }.to raise_error(RuntimeError, /CPU time going backwards/)
      end
    end

    context "when wall-time goes backwards" do
      before do
        sample

        # Make it look like the previous sample took place in the future
        apply_delta_to_wall_time_at_previous_sample_ns(t1, 60 * 60 * one_second_in_ns)
      end

      it "raises an exception" do
        expect { sample(allow_exception: true) }.to raise_error(RuntimeError, /wall time going backwards/)
      end
    end

    context "when a thread's per-thread context was removed before sampling" do
      before do
        sample # Trigger context creation, and some regular sampling work, for all threads

        remove_per_thread_context_for(t1)
      end

      it "does not raise an exception when the context gets lazily recreated mid-sample" do
        expect { sample(allow_exception: true) }.to_not raise_error
      end
    end
  end

  describe "#on_gc_start" do
    context "if a thread does not have per-thread context" do
      before { remove_per_thread_context_for(Thread.current) }

      it "does not record anything in the caller thread's context" do
        on_gc_start

        expect(per_thread_context.keys).to_not include(Thread.current)
      end

      it "increments the gc_samples_missed_due_to_missing_context stat" do
        expect { on_gc_start }.to change { stats.fetch(:gc_samples_missed_due_to_missing_context) }.from(0).to(1)
      end
    end

    context "after the first sample" do
      before { sample }

      it "records the wall-time when garbage collection started in the caller thread's context" do
        wall_time_before_on_gc_start_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)
        on_gc_start
        wall_time_after_on_gc_start_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)

        expect(per_thread_context.fetch(Thread.current)).to include(
          "gc_tracking.wall_time_at_start_ns": be_between(wall_time_before_on_gc_start_ns, wall_time_after_on_gc_start_ns),
        )
      end

      it "records the cpu-time when garbage collection started in the caller thread's context" do
        on_gc_start

        cpu_time_at_previous_sample_ns = per_thread_context.fetch(Thread.current).fetch(:cpu_time_at_previous_sample_ns)

        expect(per_thread_context.fetch(Thread.current))
          .to include("gc_tracking.cpu_time_at_start_ns": (be > cpu_time_at_previous_sample_ns))
      end
    end
  end

  describe "#on_gc_finish" do
    context "when thread does not have per-thread context" do
      before { remove_per_thread_context_for(Thread.current) }

      it "does not record anything in the caller thread's context" do
        on_gc_finish

        expect(per_thread_context.keys).to_not include(Thread.current)
      end
    end

    context "when thread has been sampled before" do
      before { sample }

      context "when on_gc_start was not called before" do
        # See comment in the actual implementation on when/why this can happen

        it "does not change the wall_time_at_previous_gc_ns" do
          on_gc_finish

          expect(gc_tracking.fetch(:wall_time_at_previous_gc_ns)).to be invalid_time
        end
      end

      context "when on_gc_start was previously called" do
        before { on_gc_start }

        it "records the wall-time when garbage collection finished in the gc_tracking" do
          wall_time_before_on_gc_finish_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)
          on_gc_finish
          wall_time_after_on_gc_finish_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)

          expect(gc_tracking.fetch(:wall_time_at_previous_gc_ns))
            .to be_between(wall_time_before_on_gc_finish_ns, wall_time_after_on_gc_finish_ns)
        end

        it "resets the gc tracking fields back to invalid_time" do
          on_gc_finish

          expect(per_thread_context.fetch(Thread.current)).to include(
            "gc_tracking.cpu_time_at_start_ns": invalid_time,
            "gc_tracking.wall_time_at_start_ns": invalid_time,
          )
        end

        it "records the wall-time time spent between calls to on_gc_start and on_gc_finish" do
          wall_time_at_start_ns = per_thread_context.fetch(Thread.current).fetch(:"gc_tracking.wall_time_at_start_ns")

          wall_time_before_on_gc_finish_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)
          on_gc_finish

          expect(gc_tracking.fetch(:accumulated_wall_time_ns))
            .to be >= (wall_time_before_on_gc_finish_ns - wall_time_at_start_ns)
        end

        context "cpu-time behavior" do
          it "records the cpu-time spent between calls to on_gc_start and on_gc_finish" do
            on_gc_finish

            expect(gc_tracking.fetch(:accumulated_cpu_time_ns)).to be > 0
          end

          it "advances the cpu_time_at_previous_sample_ns for the sampled thread by the time spent in GC" do
            cpu_time_at_previous_sample_ns_before =
              per_thread_context.fetch(Thread.current).fetch(:cpu_time_at_previous_sample_ns)

            on_gc_finish

            expect(per_thread_context.fetch(Thread.current)).to include(
              cpu_time_at_previous_sample_ns: be > cpu_time_at_previous_sample_ns_before,
            )
          end
        end
      end

      context "when going through multiple cycles of on_gc_start/on_gc_finish without sample_after_gc getting called" do
        let(:context_tracking) { [] }

        before do
          trigger_gc = proc do
            on_gc_start
            on_gc_finish
            context_tracking << gc_tracking
          end

          # Loop until accumulated_cpu_time_ns strictly increases across snapshots.
          # This handles platforms whose CPU clock has microsecond resolution (macOS
          # Mach `thread_info`) where fast back-to-back cycles can land in the same
          # microsecond bucket.
          loop_until do
            trigger_gc.call
            context_tracking.first.fetch(:accumulated_cpu_time_ns) <
              context_tracking.last.fetch(:accumulated_cpu_time_ns)
          end
        end

        it "accumulates the cpu-time and wall-time from the multiple GCs" do
          all_accumulated_wall_time = context_tracking.map { |it| it.fetch(:accumulated_wall_time_ns) }

          expect(all_accumulated_wall_time).to eq all_accumulated_wall_time.sort
          expect(all_accumulated_wall_time.first).to be <= all_accumulated_wall_time.last

          all_accumulated_cpu_time = context_tracking.map { |it| it.fetch(:accumulated_cpu_time_ns) }
          expect(all_accumulated_cpu_time).to eq all_accumulated_cpu_time.sort

          expect(all_accumulated_cpu_time.first).to be < all_accumulated_cpu_time.last if all_accumulated_cpu_time.first > 0
        end

        it "updates the wall_time_at_previous_gc_ns with the latest one" do
          all_wall_time_at_previous_gc_ns = context_tracking.map { |it| it.fetch(:wall_time_at_previous_gc_ns) }

          expect(all_wall_time_at_previous_gc_ns.last).to be all_wall_time_at_previous_gc_ns.max
        end
      end
    end
  end

  describe "#sample_after_gc" do
    before { sample }

    context "when called before on_gc_start/on_gc_finish" do
      it "does not record a Garbage Collection sample" do
        sample_after_gc

        expect(samples.select { |it| it.labels[:"thread name"] == "Garbage Collection" }).to be_empty
      end

      it "does not increment the gc_samples counter" do
        expect { sample_after_gc }.to_not change { stats.fetch(:gc_samples) }
      end

      it "increments the gc_samples_skipped_nothing_to_flush counter" do
        expect { sample_after_gc }
          .to change { stats.fetch(:gc_samples_skipped_nothing_to_flush) }.from(0).to(1)
      end
    end

    context "when there is gc information to record" do
      let(:gc_sample) { samples.find { |it| it.labels.fetch(:"thread name") == "Garbage Collection" } }

      before do
        on_gc_start
        @time_before = profiler_system_epoch_time_now_ns
        on_gc_finish
        @time_after = profiler_system_epoch_time_now_ns
      end

      # Ruby clears the "pending" flag for an entire batch of postponed jobs before running any of them, so it's
      # expected for us to sometimes get called an extra time with nothing left to flush.
      context "when called more than once in a row" do
        it "only records one Garbage Collection sample" do
          sample_after_gc
          sample_after_gc

          expect(samples.count { |it| it.labels.fetch(:"thread name") == "Garbage Collection" }).to be 1
          expect(stats.fetch(:gc_samples)).to be 1
          expect(stats.fetch(:gc_samples_skipped_nothing_to_flush)).to be 1
        end
      end

      it "increments the gc_samples counter" do
        expect { sample_after_gc }.to change { stats.fetch(:gc_samples) }.from(0).to(1)
      end

      it "sets the wall_time_at_last_flushed_gc_event_ns from the wall_time_at_previous_gc_ns" do
        wall_time_at_previous_gc_ns = gc_tracking.fetch(:wall_time_at_previous_gc_ns)

        sample_after_gc

        expect(gc_tracking.fetch(:wall_time_at_last_flushed_gc_event_ns)).to be wall_time_at_previous_gc_ns
      end

      it "resets the wall_time_at_previous_gc_ns to invalid_time" do
        sample_after_gc

        expect(gc_tracking.fetch(:wall_time_at_previous_gc_ns)).to be invalid_time
      end

      it "creates a Garbage Collection sample" do
        sample_after_gc

        expect(gc_sample.values.fetch(:"cpu-samples")).to be 1
        expect(gc_sample.labels).to match a_hash_including(
          state: "had cpu",
          "thread id": "GC",
          "thread name": "Garbage Collection",
          event: "gc",
          "gc cause": an_instance_of(String),
          "gc type": an_instance_of(String),
        )
        expect(gc_sample.locations.first.path).to eq "Garbage Collection"
      end

      it "creates a Garbage Collection sample using the accumulated_cpu_time_ns and accumulated_wall_time_ns" do
        accumulated_cpu_time_ns = gc_tracking.fetch(:accumulated_cpu_time_ns)
        accumulated_wall_time_ns = gc_tracking.fetch(:accumulated_wall_time_ns)

        sample_after_gc

        expect(gc_sample.values).to match a_hash_including(
          "cpu-time": accumulated_cpu_time_ns,
          "wall-time": accumulated_wall_time_ns,
        )
      end

      it "creates a Garbage Collection sample using the accumulated_wall_time_ns as the timeline duration" do
        accumulated_wall_time_ns = gc_tracking.fetch(:accumulated_wall_time_ns)

        sample_after_gc

        expect(gc_sample.values.fetch(:timeline)).to be accumulated_wall_time_ns
      end

      it "creates a Garbage Collection sample using the timestamp set by on_gc_finish, converted to epoch ns" do
        sample_after_gc

        expect(gc_sample.labels.fetch(:end_timestamp_ns)).to be_between(@time_before, @time_after)
      end
    end
  end

  describe "#sample_allocation" do
    let(:single_sample) do
      sample_for_thread(samples, Thread.current)
    end

    it "samples the caller thread" do
      sample_allocation(weight: 123)

      expect(object_id_from(single_sample.labels.fetch(:"thread id"))).to be Thread.current.object_id
    end

    it "tags the sample with the provided weight" do
      sample_allocation(weight: 123)

      expect(single_sample.values).to include("alloc-samples": 123)
    end

    it "tags the sample with the unscaled weight" do
      sample_allocation(weight: 123)

      expect(single_sample.values).to include("alloc-samples-unscaled": 1)
    end

    it "includes the thread names, if available" do
      thread_with_name = Thread.new do
        Thread.current.name = "thread_with_name"
        sample_allocation(weight: 123)
      end.join

      sample_with_name = samples_for_thread(samples, thread_with_name).first

      expect(sample_with_name.labels).to include("thread name": "thread_with_name")
    end

    describe "code hotspots" do
      # NOTE: To avoid duplicating all of the similar-but-slightly different tests from `#sample` (due to how
      # `#sample` includes every thread, but `#sample_allocation` includes only the caller thread), here is a simpler
      # test to make sure this works in the common case
      context "when there is an active trace on the sampled thread" do
        let(:tracer) { Datadog::Tracing.send(:tracer) }
        let(:t1) do
          Thread.new(ready_queue) do |ready_queue|
            inside_t1 do
              Datadog::Tracing.trace("profiler.test", type: "web") do |_span, trace|
                trace.resource = "trace_resource"

                Datadog::Tracing.trace("profiler.test.inner") do |inner_span|
                  @t1_span_id = inner_span.id
                  @t1_local_root_span_id = trace.send(:root_span).id
                  sample_allocation(weight: 456)
                  ready_queue << true
                  sleep
                end
              end
            end
          end
        end

        after { Datadog::Tracing.shutdown! }

        it 'gathers the "local root span id", "span id" and "trace endpoint"' do
          expect(sample_for_thread(samples, t1).labels).to include(
            "local root span id": @t1_local_root_span_id.to_i,
            "span id": @t1_span_id.to_i,
            "trace endpoint": "trace_resource",
          )
        end
      end
    end

    it "does not include end_timestamp_ns labels in GC samples" do
      sample_allocation(weight: 123)

      expect(single_sample.labels.keys).to_not include(:end_timestamp_ns)
    end

    [
      {expected_type: :T_OBJECT, object: Object.new, klass: "Object"},
      {expected_type: :T_CLASS, object: Object, klass: "Class"},
      {expected_type: :T_MODULE, object: Kernel, klass: "Module"},
      {expected_type: :T_FLOAT, object: 1.0, klass: "Float"},
      {expected_type: :T_STRING, object: "Hello!", klass: "String"},
      {expected_type: :T_REGEXP, object: /Hello/, klass: "Regexp"},
      {expected_type: :T_ARRAY, object: [], klass: "Array"},
      {expected_type: :T_HASH, object: {}, klass: "Hash"},
      {expected_type: :T_BIGNUM, object: 2**256, klass: "Integer"},
      # ThreadContext is a T_DATA; we create here a dummy instance just as an example
      {expected_type: :T_DATA, object: described_class.allocate, klass: "Datadog::Profiling::Collectors::ThreadContext"},
      {expected_type: :T_MATCH, object: "a".match(Regexp.new("a")), klass: "MatchData"},
      {expected_type: :T_COMPLEX, object: Complex(1), klass: "Complex"},
      {expected_type: :T_RATIONAL, object: 1/2r, klass: "Rational"},
      {expected_type: :T_NIL, object: nil, klass: "NilClass"},
      {expected_type: :T_TRUE, object: true, klass: "TrueClass"},
      {expected_type: :T_FALSE, object: false, klass: "FalseClass"},
      {expected_type: :T_SYMBOL, object: :hello, klass: "Symbol"},
      {expected_type: :T_FIXNUM, object: 1, klass: "Integer"},
    ].each do |type|
      expected_type = type.fetch(:expected_type)
      object = type.fetch(:object)
      klass = type.fetch(:klass)

      context "when sampling a #{expected_type}" do
        it "includes the correct ruby vm type for the passed object" do
          sample_allocation(weight: 123, new_object: object)

          expect(single_sample.labels.fetch(:"ruby vm type")).to eq expected_type.to_s
        end

        it "includes the correct class for the passed object" do
          sample_allocation(weight: 123, new_object: object)

          expect(single_sample.labels.fetch(:"allocation class")).to eq klass
        end
      end
    end

    context "when sampling a T_FILE" do
      it "includes the correct ruby vm type for the passed object" do
        File.open(__FILE__) do |file|
          sample_allocation(weight: 123, new_object: file)
        end

        expect(single_sample.labels.fetch(:"ruby vm type")).to eq "T_FILE"
      end

      it "includes the correct class for the passed object" do
        File.open(__FILE__) do |file|
          sample_allocation(weight: 123, new_object: file)
        end

        expect(single_sample.labels.fetch(:"allocation class")).to eq "File"
      end
    end

    context "when sampling a Struct" do
      before do
        stub_const("ThreadContextSpec::TestStruct", Struct.new(:a))
      end

      it "includes the correct ruby vm type for the passed object" do
        sample_allocation(weight: 123, new_object: ThreadContextSpec::TestStruct.new)

        expect(single_sample.labels.fetch(:"ruby vm type")).to eq "T_STRUCT"
      end

      it "includes the correct class for the passed object" do
        sample_allocation(weight: 123, new_object: ThreadContextSpec::TestStruct.new)

        expect(single_sample.labels.fetch(:"allocation class")).to eq "ThreadContextSpec::TestStruct"
      end
    end

    context "when sampling an instance of an anonymous class" do
      let(:anonymous_class) { Class.new }

      it "includes the correct ruby vm type for the passed object" do
        sample_allocation(weight: 123, new_object: anonymous_class.new)

        expect(single_sample.labels.fetch(:"ruby vm type")).to eq "T_OBJECT"
      end

      # Anonymous classes have no name, so we fall back to the name of the VM type instead of the
      # `#<Class:0x0000...>` form, which would need an allocation and we should not allocate in on_newobj_event().
      # Also the address differs across processes/runs and thus would break aggregation.
      it "reports the class name of the VM type for the passed object" do
        sample_allocation(weight: 123, new_object: anonymous_class.new)

        expect(single_sample.labels.fetch(:"allocation class")).to eq "Object"
      end

      context "when the anonymous class has a named superclass" do
        let(:anonymous_class) { Class.new(ThreadContextSpec::TestClass) }

        before { stub_const("ThreadContextSpec::TestClass", Class.new) }

        it "reports the class name of the VM type, not the name of the superclass" do
          sample_allocation(weight: 123, new_object: anonymous_class.new)

          expect(single_sample.labels.fetch(:"allocation class")).to eq "Object"
        end
      end
    end

    context "when a prepared signal handler sample existed" do
      it "attributes the allocation to the current stack" do
        thread_context_collector # trigger context reset
        prepare_sample_inside_signal_handler

        expect { sample_allocation(weight: 123) }
          .to change { per_thread_context.fetch(Thread.current).fetch(:"sampling_buffer.pending_sample") }.from(true).to(false)

        expect(single_sample.locations.first).to have_attributes(
          label: "Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample_allocation",
        )
        expect(single_sample.values).to include("alloc-samples": 123, "alloc-samples-unscaled": 1)
      end
    end

    context "when a prepared gvl sample existed" do
      it "attributes the allocation to the current stack" do
        skip_if_gvl_profiling_not_supported(self)

        thread_context_collector # trigger context reset
        on_gvl_waiting(Thread.current)
        on_gvl_running(Thread.current, 0)

        expect { sample_allocation(weight: 123) }
          .to change { per_thread_context.fetch(Thread.current).fetch(:"sampling_buffer.pending_sample") }.from(true).to(false)

        expect(single_sample.locations.first).to have_attributes(
          label: "Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample_allocation",
        )
        expect(single_sample.values).to include("alloc-samples": 123, "alloc-samples-unscaled": 1)
      end
    end
  end

  describe "#sample_skipped_allocation_samples" do
    let(:single_sample) do
      alloc_samples = samples.select { |s| s.values[:"alloc-samples"]&.positive? }
      expect(alloc_samples.size).to be 1
      alloc_samples.first
    end
    before { sample_skipped_allocation_samples(123) }

    it "records the number of skipped allocations" do
      expect(single_sample.values).to include("alloc-samples": 123)
    end

    it 'attributes the skipped samples to a "Skipped Samples" thread' do
      expect(single_sample.labels).to include("thread id": "SS", "thread name": "Skipped Samples")
    end

    it 'attributes the skipped samples to a "(Skipped Samples)" allocation class' do
      expect(single_sample.labels).to include("allocation class": "(Skipped Samples)")
    end

    it 'includes a placeholder stack attributed to "Skipped Samples"' do
      expect(single_sample.locations.size).to be 1
      expect(single_sample.locations.first.path).to eq "Skipped Samples"
    end
  end

  describe "#on_gvl_waiting" do
    before { skip_if_gvl_profiling_not_supported(self) }

    context "if thread does not have per-thread context" do
      before { remove_per_thread_context_for(t1) }

      it "does not trigger the creation of the thread context" do
        on_gvl_waiting(t1)

        expect(gvl_waiting_at_for(t1)).to be_nil
      end
    end

    context "after the first sample" do
      before { sample }

      it "records the wall-time when gvl waiting started in the thread's internal_thread_specific value" do
        wall_time_before_on_gvl_waiting_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)
        on_gvl_waiting(t1)
        wall_time_after_on_gvl_waiting_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)

        expect(per_thread_context.fetch(t1)).to include(
          gvl_waiting_at: be_between(wall_time_before_on_gvl_waiting_ns, wall_time_after_on_gvl_waiting_ns),
        )
      end
    end
  end

  describe "#on_gvl_running" do
    before { skip_if_gvl_profiling_not_supported(self) }

    context "if thread does not have per-thread context" do
      before { remove_per_thread_context_for(t1) }

      it "does not trigger the creation of the thread context" do
        on_gvl_running(t1)

        expect(gvl_waiting_at_for(t1)).to be_nil
      end
    end

    context "when the internal_thread_specific value is 0 (not waiting)" do
      before do
        sample
        expect(gvl_waiting_at_for(t1)).to eq 0
      end

      it do
        expect { on_gvl_running(t1) }.to_not(change { gvl_waiting_at_for(t1) })
      end

      it "does not flag that a sample is needed" do
        expect(on_gvl_running(t1)).to be false
      end
    end

    context "when the thread was Waiting on GVL" do
      before do
        sample
        on_gvl_waiting(t1)
        @gvl_waiting_at = gvl_waiting_at_for(t1)
        expect(@gvl_waiting_at).to be > 0
      end

      context "when Waiting for GVL duration >= the threshold" do
        let(:waiting_for_gvl_threshold_ns) { 0 }

        it "flips the value of gvl_waiting_at to negative" do
          expect { on_gvl_running(t1) }
            .to change { gvl_waiting_at_for(t1) }
            .from(@gvl_waiting_at)
            .to(-@gvl_waiting_at)
        end

        it "flags that a sample is needed" do
          expect(on_gvl_running(t1)).to be true
        end

        context "when called several times in a row" do
          before { on_gvl_running(t1) }

          it "flags that a sample is needed" do
            expect(on_gvl_running(t1)).to be true
          end

          it "keeps the value of gvl_waiting_at as negative" do
            on_gvl_running(t1)

            expect(gvl_waiting_at_for(t1)).to be(-@gvl_waiting_at)
          end
        end
      end

      context "when Waiting for GVL duration < the threshold" do
        let(:waiting_for_gvl_threshold_ns) { 1_000_000_000 }

        it "resets the value of gvl_waiting_at back to 0 (not waiting)" do
          expect { on_gvl_running(t1) }
            .to change { gvl_waiting_at_for(t1) }
            .from(@gvl_waiting_at)
            .to(0)
        end

        it "flags that a sample is not needed" do
          expect(on_gvl_running(t1)).to be false
        end
      end
    end

    context "when thread had skipped samples (was_skipped_at_last_sample)" do
      let(:waiting_for_gvl_threshold_ns) { 1_000_000_000 }

      before do
        sample
        on_gvl_released(t1)
        sample # first sample updates the snapshot to the suspended counter
        sample # second sample sees unchanged counter, skips and sets was_skipped_at_last_sample
        expect(per_thread_context.fetch(t1).fetch(:was_skipped_at_last_sample)).to be true

        on_gvl_waiting(t1)
      end

      it "flags that a sample is needed to cut the accumulated idle wall-time" do
        expect(on_gvl_running(t1)).to be true
      end

      it "produces a sample via sample_after_gvl_running that consumes the accumulated idle wall-time" do
        wall_time_before = per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)

        on_gvl_running(t1)
        sample_after_gvl_running(t1)

        wall_time_after = per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)
        expect(wall_time_after).to be > wall_time_before
      end

      it "produces a sample via sample_after_gvl_running that consumes the accumulated CPU time" do
        apply_delta_to_cpu_time_at_previous_sample_ns(t1, -12345) # Rewind back to ensure it's > 0

        on_gvl_running(t1)
        sample_after_gvl_running(t1)

        latest_sample = samples_for_thread(samples_from_pprof(recorder.serialize!), t1).last
        expect(latest_sample.values.fetch(:"cpu-time")).to be >= 12345
      end
    end
  end

  describe "#sample_after_gvl_running" do
    before { skip_if_gvl_profiling_not_supported(self) }

    context "if thread does not have per-thread context" do
      before { remove_per_thread_context_for(t1) }

      it do
        expect(sample_after_gvl_running(t1)).to be false
      end

      it "does not sample the thread" do
        sample_after_gvl_running(t1)

        expect(samples).to be_empty
      end
    end

    # @ivoanjo: The behavior here is expected to be (in terms of wall-time accounting and timestamps) exactly the same
    # as for #sample. That's because both call the same underlying `update_metrics_and_sample` method to do the work.
    #
    # See the big comment next to the definition of `thread_context_collector_sample_after_gvl_running`
    # for why we need a separate `sample_after_gvl_running`.
    #
    # Thus, I chose to not repeat the extensive Waiting for GVL specs we already have in #sample, and do a smaller pass.
    context "when thread is at the end of a Waiting for GVL period" do
      let(:waiting_for_gvl_threshold_ns) { 0 }

      before do
        sample # trigger context creation
        on_gvl_waiting(t1)

        sample if record_start

        on_gvl_running(t1)
        recorder.serialize! # flush samples

        expect(gvl_waiting_at_for(t1)).to be < 0
      end

      context "when a start was not yet recorded" do
        let(:record_start) { false }

        it do
          expect(sample_after_gvl_running(t1)).to be true
        end

        it "records a sample to represent the time prior to Waiting for GVL, and another to represent the waiting" do
          sample_after_gvl_running(t1)

          expect(samples.size).to be 2

          expect(samples.first.labels).to include(state: "sleeping")
          expect(samples.last.labels).to include(state: "waiting for gvl")
        end
      end

      context "when a start was already recorded" do
        let(:record_start) { true }

        it do
          expect(sample_after_gvl_running(t1)).to be true
        end

        it "records a sample to represent the Waiting for GVL" do
          sample_after_gvl_running(t1)

          expect(samples.size).to be 1

          expect(samples.first.labels).to include(state: "waiting for gvl")
        end
      end
    end
  end

  describe "SUSPENDED-skip optimization" do
    before { skip_if_gvl_profiling_not_supported(self) }

    context "when a thread is suspended (does not hold the GVL)" do
      before do
        sample # create thread context
        recorder.serialize! # flush the initial sample
        on_gvl_released(t1)
      end

      it "skips per-tick samples for the suspended thread" do
        ctx = per_thread_context.fetch(t1)
        expect(ctx.fetch(:gvl_state_change_count_at_previous_sample)).to_not eq(ctx.fetch(:gvl_state_change_count))

        # first sample updates the snapshot to the suspended counter
        sample
        ctx = per_thread_context.fetch(t1)
        gvl_state_change_count = ctx.fetch(:gvl_state_change_count)
        expect(ctx.fetch(:gvl_state_change_count_at_previous_sample)).to eq(gvl_state_change_count)
        expect(ctx.fetch(:was_skipped_at_last_sample)).to be false

        # second sample sees unchanged counter and skips
        sample
        ctx = per_thread_context.fetch(t1)
        expect(ctx.fetch(:gvl_state_change_count)).to eq(gvl_state_change_count)
        expect(ctx.fetch(:gvl_state_change_count_at_previous_sample)).to eq(gvl_state_change_count)
        expect(ctx.fetch(:was_skipped_at_last_sample)).to be true
      end

      it "still records at least one sample per profile period via serialize" do
        # We test that the optimization applies with consecutive samples, that serialize causes an extra sample,
        # and also that the optimization applies again after serialize,
        # causing only 1 sample per profile period if the thread does not acquire the GVL

        sample # updates the snapshot
        expect(per_thread_context.fetch(t1).fetch(:was_skipped_at_last_sample)).to be false

        sample # skips, sets was_skipped_at_last_sample
        expect(per_thread_context.fetch(t1).fetch(:was_skipped_at_last_sample)).to be true

        # End of profile period 1: serialize flushes the skipped thread
        result = recorder.serialize!
        expect(per_thread_context.fetch(t1).fetch(:was_skipped_at_last_sample)).to be false
        t1_samples = samples_for_thread(samples_from_pprof(result), t1)
        # 2 samples: the first sample (updates snapshot) + prepare_serialize
        expect(t1_samples.size).to eq(2)
        expect(t1_samples.sum { |s| s.values.fetch(:"wall-time") }).to be > 0

        # All of these are skipped
        10.times {
          sample
          expect(per_thread_context.fetch(t1).fetch(:was_skipped_at_last_sample)).to be true
        }

        # End of profile period 2: serialize again flushes the skipped thread
        result = recorder.serialize!
        expect(per_thread_context.fetch(t1).fetch(:was_skipped_at_last_sample)).to be false
        t1_samples = samples_for_thread(samples_from_pprof(result), t1)
        # Exactly 1 sample from prepare_serialize
        expect(t1_samples.size).to eq(1)
        expect(t1_samples.sum { |s| s.values.fetch(:"wall-time") }).to be > 0
      end
    end
  end

  describe "profiler-internal thread skipping" do
    def mark_thread_as_profiler_internal(thread)
      described_class::Testing._native_mark_thread_as_profiler_internal(thread)
    end

    before do
      mark_thread_as_profiler_internal(t1)
    end

    it "skips per-tick samples for profiler-internal threads" do
      expect { sample }.to change { stats.fetch(:profiler_thread_samples_skipped) }.by(1)
      expect(per_thread_context.fetch(t1).fetch(:is_profiler_internal_thread)).to be true
    end

    it "does not go through the inactive-thread skip path" do
      sample
      expect(per_thread_context.fetch(t1).fetch(:was_skipped_at_last_sample)).to be false
    end

    it "reports profiler-internal threads in the first reporting period" do
      # Timestamps are seeded by initialize_context, so the first prepare_serialize
      # produces a real wall-time delta even without any prior sample.
      t2 = Thread.new { sleep }
      mark_thread_as_profiler_internal(t2)

      sample
      result = recorder.serialize!
      t2_samples = samples_for_thread(samples_from_pprof(result), t2)
      expect(t2_samples.size).to eq(1)
      expect(t2_samples.first.values.fetch(:"wall-time")).to be > 0
    ensure
      t2&.kill
      t2&.join
    end

    it "still records one sample per profile period via serialize" do
      cpu_before = per_thread_context.fetch(t1).fetch(:cpu_time_at_previous_sample_ns)
      wall_before = per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)

      # Rewind cpu-clock by a known amount so we can verify the final sample covers it
      apply_delta_to_cpu_time_at_previous_sample_ns(t1, -1_000_000)

      10.times { sample }

      # Timestamps are never updated by per-tick sampling since the thread is skipped
      expect(per_thread_context.fetch(t1).fetch(:cpu_time_at_previous_sample_ns)).to eq(cpu_before - 1_000_000)
      expect(per_thread_context.fetch(t1).fetch(:wall_time_at_previous_sample_ns)).to eq(wall_before)

      result = recorder.serialize!
      t1_samples = samples_for_thread(samples_from_pprof(result), t1)
      expect(t1_samples.size).to eq(1)
      expect(t1_samples.first.values.fetch(:"cpu-time")).to be >= 1_000_000
      expect(t1_samples.first.values.fetch(:"wall-time")).to be > 0
    end
  end

  describe "#prepare_sample_inside_signal_handler" do
    def prepare_and_sample
      sample

      prepare_sample_inside_signal_handler
      recorder.serialize! # ensure there are no samples recorded

      sample
    end

    it "samples the stack into the sampling_buffer" do
      prepare_and_sample

      result = sample_for_thread(samples, Thread.current)

      # Because the sample was prepared inside the `_native_prepare_sample_inside_signal_handler`, that should be
      # the method at the top of the stack, even though the sample was only recorded later, inside
      # `sample` -> `_native_sample`.
      expect(result.locations.first).to have_attributes(label: "Datadog::Profiling::Collectors::ThreadContext::Testing._native_prepare_sample_inside_signal_handler")
    end

    it "only uses the recorded stack once" do
      prepare_and_sample
      sample

      results = samples_for_thread(samples, Thread.current)

      expect(results).to contain_exactly(
        have_attributes(locations: include(have_attributes(label: "Datadog::Profiling::Collectors::ThreadContext::Testing._native_prepare_sample_inside_signal_handler"))),
        have_attributes(locations: include(have_attributes(label: "Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample"))),
      )
    end

    context "when thread does not have per-thread context" do
      it "does not sample the stack" do
        remove_per_thread_context_for(Thread.current)

        prepare_sample_inside_signal_handler
        recorder.serialize!

        sample

        result = sample_for_thread(samples, Thread.current)

        expect(result.locations.first).to have_attributes(label: "Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample")
      end
    end

    context "when a C method in the prepared stack gets refined before sampling" do
      let(:klass) do
        Class.new { define_method(:catch, Kernel.instance_method(:catch)) }
      end

      it "still names the C frame" do
        sample

        refined_class = klass
        klass.new.catch do
          prepare_sample_inside_signal_handler
          # Turns the method entry captured for the `catch` frame into a VM_METHOD_TYPE_REFINED one
          Module.new do
            refine(refined_class) do
              def catch(*)
              end
            end
          end
        end
        recorder.serialize!

        sample

        result = sample_for_thread(samples, Thread.current)
        expect(result.locations).to include(have_attributes(label: "catch"))
      end
    end
  end

  describe "show_classes" do
    let(:top_frame) { sample_for_thread(samples, Thread.current).locations.first }

    context "when enabled" do
      let(:show_classes) { true }

      it "qualifies method names with the class/module name" do
        sample

        expect(top_frame).to have_attributes(
          label: "Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample",
        )
      end
    end

    context "when disabled" do
      let(:show_classes) { false }

      it "uses bare method names" do
        sample

        expect(top_frame).to have_attributes(label: "_native_sample")
      end
    end
  end

  describe "#thread_list" do
    it "returns the same as Ruby's Thread.list" do
      expect(thread_list).to eq Thread.list
    end
  end

  describe "#per_thread_context" do
    context "when threads are sampled right after being created" do
      # A new thread may get sampled before its native thread starts running and records its ids. We can't control when
      # that happens, so we try with many threads to make it likely.
      let(:new_threads_and_contexts) do
        thread_context_collector

        Array.new(300) do
          started = Queue.new
          thread = Thread.new do
            started << (Thread.current.native_thread_id if Thread.current.respond_to?(:native_thread_id))
            sleep
          end
          sample
          native_thread_id = started.pop
          context = per_thread_context.fetch(thread)
          thread.kill
          thread.join

          {native_thread_id: native_thread_id, context: context}
        end
      end

      it "tracks their cpu time" do
        expect(new_threads_and_contexts.map { |it| it.fetch(:context) }).to all(include(thread_cpu_time_id_valid?: true))
      end

      it "identifies them by their native thread id" do
        skip "Behavior does not apply to current Ruby version" if RubyVersion.is?("< 3.1")

        native_ids = new_threads_and_contexts.map { |it| it.fetch(:context).fetch(:thread_id).split.first }

        expect(native_ids).to eq(new_threads_and_contexts.map { |it| it.fetch(:native_thread_id).to_s })
      end
    end

    context "when a thread is sampled by a thread_begin hook that runs before the profiler's" do
      # The most recently enabled TracePoint runs first, so creating the collector must come before enabling the hook
      it "does not discard the cpu time used by the thread since it was sampled" do
        thread_context_collector
        cpu_time_at_sample = nil
        hook = TracePoint.new(:thread_begin) do
          sample
          cpu_time_at_sample = per_thread_context.fetch(Thread.current).fetch(:cpu_time_at_previous_sample_ns)
        end

        started = Queue.new
        hook.enable
        thread = Thread.new do
          started << true
          sleep
        end
        started.pop
        hook.disable

        expect(per_thread_context.fetch(thread)).to include(
          thread_cpu_time_id_valid?: true,
          cpu_time_at_previous_sample_ns: cpu_time_at_sample,
        )
      ensure
        hook&.disable
        thread&.kill
        thread&.join
      end
    end

    context "after sampling" do
      before do
        @wall_time_before_sample_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)
        sample
        @wall_time_after_sample_ns = Datadog::Core::Utils::Time.get_time(:nanosecond)
      end

      it "contains all the sampled threads" do
        expect(per_thread_context.keys).to include(Thread.main, t1, t2, t3)
      end

      describe ":thread_id" do
        it "contains the object ids of all sampled threads" do
          per_thread_context.each do |thread, context|
            expect(object_id_from(context.fetch(:thread_id))).to eq thread.object_id
          end
        end

        context "on Ruby >= 3.1" do
          before { skip "Behavior does not apply to current Ruby version" if RubyVersion.is?("< 3.1") }

          # Thread#native_thread_id was added on 3.1
          it "contains the native thread ids of all sampled threads" do
            per_thread_context.each do |thread, context|
              expect(context.fetch(:thread_id).split.first).to eq thread.native_thread_id.to_s
            end
          end
        end

        context "on Ruby < 3.1" do
          before { skip "Behavior does not apply to current Ruby version" if RubyVersion.is?(">= 3.1") }

          it "contains a fallback native thread id" do
            per_thread_context.each do |_thread, context|
              expect(Integer(context.fetch(:thread_id).split.first)).to be > 0
            end
          end
        end
      end

      it "sets the wall_time_at_previous_sample_ns to the current wall clock value" do
        not_skipped = per_thread_context.values.reject { |ctx| ctx.fetch(:was_skipped_at_last_sample) }
        expect(not_skipped).to all(
          include(wall_time_at_previous_sample_ns: be_between(@wall_time_before_sample_ns, @wall_time_after_sample_ns)),
        )
      end

      context "cpu time behavior" do
        it "sets the cpu_time_at_previous_sample_ns to the current cpu clock value" do
          # It's somewhat difficult to validate the actual value since this is an operating system-specific value
          # which should only be assessed in relation to other values for the same thread, not in absolute
          expect(per_thread_context.values).to all(
            include(cpu_time_at_previous_sample_ns: not_be(0)),
          )
        end

        it "returns a bigger value for each sample" do
          sample_values = []

          3.times do
            sample

            sample_values <<
              per_thread_context[Thread.main].fetch(:cpu_time_at_previous_sample_ns)
          end

          expect(sample_values.uniq.size).to be(3), "Every sample is expected to have a differ cpu time value"
          expect(sample_values).to eq(sample_values.sort), "Samples are expected to be in ascending order"
        end

        it "marks the thread_cpu_time_ids as valid" do
          expect(per_thread_context.values).to all(
            include(thread_cpu_time_id_valid?: true),
          )
        end
      end

      describe ":thread_invoke_location" do
        it "is empty for the main thread" do
          expect(per_thread_context.fetch(Thread.main).fetch(:thread_invoke_location)).to be_empty
        end

        # NOTE: As of this writing, the dd-trace-rb spec_helper.rb includes a monkey patch to Thread creation that we use
        # to track specs that leak threads. This means that the invoke_location of every thread will point at the
        # spec_helper in our test suite. Just in case you're looking at the output and being a bit confused :)
        it "contains the file and line for the started threads" do
          [t1, t2, t3].each do |thread|
            invoke_location = per_thread_context.fetch(thread).fetch(:thread_invoke_location)

            expect(thread.inspect).to include(invoke_location)
            expect(invoke_location).to match(/.+\.rb:\d+/)
          end
        end

        it "contains a fallback for threads started in native code" do
          native_thread = described_class::Testing._native_new_empty_thread

          sample

          invoke_location = per_thread_context.fetch(native_thread).fetch(:thread_invoke_location)
          expect(invoke_location).to eq "(Unnamed thread from native code)"

          native_thread.kill
          native_thread.join
        end

        context "when the `logging` gem has monkey patched thread creation" do
          # rubocop:disable Style/GlobalVars
          before do
            load("#{__dir__}/helper/lib/logging/diagnostic_context.rb")
            $simulated_logging_gem_monkey_patched_thread_ready_queue.pop
          end

          after do
            $simulated_logging_gem_monkey_patched_thread.kill
            $simulated_logging_gem_monkey_patched_thread.join
            $simulated_logging_gem_monkey_patched_thread = nil
            $simulated_logging_gem_monkey_patched_thread_ready_queue = nil
          end

          # We detect logging gem monkey patching by checking the invoke location of a thread and not using it when
          # it belongs to the logging gem. This matching is done by matching the partial path
          # `lib/logging/diagnostic_context.rb`, which is where the monkey patching is implemented.
          #
          # To simulate this on our test suite without having to bring in the `logging` gem (and monkey patch our
          # threads), a helper was created that has a matching partial path.
          it "contains a placeholder only" do
            sample

            invoke_location =
              per_thread_context.fetch($simulated_logging_gem_monkey_patched_thread).fetch(:thread_invoke_location)
            expect(invoke_location).to eq "(Unnamed thread)"
          end
          # rubocop:enable Style/GlobalVars
        end
      end

      describe ":gvl_waiting_at" do
        it "is initialized to 0" do
          per_thread_context.each do |thread, context|
            if testing_threads_and_current.include?(thread)
              expect(context[:gvl_waiting_at]).to eq 0
            end
          end
        end
      end
    end

    context "after sampling multiple times" do
      it "contains only the threads still alive" do
        sample

        # All alive threads still in there
        expect(per_thread_context.keys).to include(Thread.main, t1, t2, t3)

        # Get rid of t2
        t2.kill
        t2.join

        # Currently the clean-up gets triggered only every 100th sample, so we need to do this to trigger the
        # clean-up. This can probably be improved (see TODO on the actual implementation)
        100.times { sample }

        expect(per_thread_context.keys).to_not include(t2)
        expect(per_thread_context.keys).to include(Thread.main, t1, t3)
      end
    end
  end

  describe "#reset_after_fork" do
    subject(:reset_after_fork) { thread_context_collector.reset_after_fork }

    before do
      sample
    end

    it "clears the stats" do
      # Simulate a GC sample, so the gc_samples stat will go to 1
      on_gc_start
      on_gc_finish
      sample_after_gc

      expect { reset_after_fork }.to change { stats.fetch(:gc_samples) }.from(1).to(0)
    end

    it "resets the stack recorder" do
      expect(recorder).to receive(:reset_after_fork)

      reset_after_fork
    end
  end

  describe "when a new collector is created with a smaller max_frames" do
    let(:max_frames) { 400 }

    def sample_at_depth(depth)
      (caller.size < depth) ? sample_at_depth(depth) : sample
    end

    it "caps the number of frames to the new max_frames" do
      sample_at_depth(max_frames + 100)

      main_sample = sample_for_thread(samples, Thread.current)
      expect(main_sample.locations.size).to eq(max_frames)
    end
  end

  describe "#thread_context_collector_reset_all_per_thread_contexts" do
    before do
      sample

      [t1, Thread.current].each do |thread|
        on_gvl_released(thread)
        on_gvl_waiting(thread)

        expect(per_thread_context.fetch(thread)).to include(
          gvl_waiting_at: be > 0,
          gvl_state_change_count: be > 0,
        )
      end
    end

    it "resets every existing per-thread context" do
      global_reset_per_thread_context

      [t1, Thread.current].each do |thread|
        expect(per_thread_context.fetch(thread)).to include(
          gvl_waiting_at: 0,
          gvl_state_change_count: 0,
        )
      end
    end

    it "keeps the is_profiler_internal_thread flag value" do
      expect(per_thread_context.fetch(t1)).to include(is_profiler_internal_thread: false)

      described_class::Testing._native_mark_thread_as_profiler_internal(t1)

      global_reset_per_thread_context

      expect(per_thread_context.fetch(t1)).to include(
        is_profiler_internal_thread: true,
        gvl_waiting_at: 0,
      )
    end

    # This asserts on everything by design -- this makes sure if we add or remove fields that we're happy with the
    # reset semantics
    it "resets the context to the starting state" do
      before_reset = per_thread_context

      global_reset_per_thread_context

      expect(per_thread_context.fetch(t1)).to match(
        "sampling_buffer.pending_sample": false,
        cpu_time_at_previous_sample_ns: be > 0,
        wall_time_at_previous_sample_ns: be > 0,
        "gc_tracking.cpu_time_at_start_ns": invalid_time,
        "gc_tracking.wall_time_at_start_ns": invalid_time,
        gvl_waiting_at: 0,
        is_profiler_internal_thread: false,
        gvl_state_change_count: 0,
        gvl_state_change_count_at_previous_sample: 0,
        was_skipped_at_last_sample: false,
        thread_id: include(t1.object_id.to_s),
        thread_invoke_location: before_reset.fetch(t1).fetch(:thread_invoke_location),
        thread_cpu_time_id_valid?: true,
        thread_cpu_time_id: before_reset.fetch(t1).fetch(:thread_cpu_time_id),
      )
    end
  end
end

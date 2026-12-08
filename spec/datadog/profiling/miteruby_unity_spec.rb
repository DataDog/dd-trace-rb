require "datadog/profiling/spec_helper"
require "open3"
require_relative "miteruby_unity_spec_helper"

RSpec.describe "miteruby_unity.o" do
  before(:context) { skip_if_profiling_not_supported }

  def build_dir
    extension = "datadog_profiling_native_extension.#{RUBY_VERSION}_#{RUBY_PLATFORM}"
    File.expand_path("../../../tmp/#{RUBY_PLATFORM}/#{extension}/#{RUBY_VERSION}", __dir__)
  end

  describe "miteruby unity build correctness checks" do
    before(:context) do
      skip "clang is unavailable" if system("clang", "--version", out: File::NULL).nil?

      @findings = MiterubyUnitySpecHelper.new(build_dir).analyze
    end

    it "keeps private functions and variables local to their source file" do
      expect(@findings.private_linkage).to be_empty, @findings.private_linkage.join("\n")
    end

    it "preserves per-file state and object identity in shared headers" do
      expect(@findings.header_state).to be_empty, @findings.header_state.join("\n")
    end

    it "keeps file-local macros and build settings from leaking across includes" do
      expect(@findings.macro_leaks).to be_empty, @findings.macro_leaks.join("\n")
    end
  end

  # Allow-list of functions that get exposed outside of miteruby for other parts of the profiler to call.
  # If this and you want something new to be called from the outside, add it here.
  # If this fails and you didn't expect something to be called from the outside, add `static` or `MITERUBY_INTERNAL` to it.
  it "defines only the global symbols used by the rest of the profiling extension" do
    object = File.join(build_dir, "miteruby_unity.o")
    defined_only = PlatformHelpers.mac? ? "-U" : "--defined-only"
    output, error, status = Open3.capture3("nm", "-g", "-P", defined_only, object)
    expect(status).to be_success, error

    symbols = output.lines.map { |line| line.split.first }
    symbols.map! { |name| name.delete_prefix("_") } if PlatformHelpers.mac?
    expect(symbols).to match_array(%w[
      miteruby_allocator_alloc
      miteruby_allocator_alloc_size
      miteruby_allocator_currently_allocated_bytes_stat
      miteruby_allocator_free
      miteruby_allocator_init
      miteruby_consumer_consume_loop
      miteruby_consumer_drain
      miteruby_consumer_init
      miteruby_consumer_prepare_serialize
      miteruby_consumer_reset
      miteruby_consumer_stats
      miteruby_init_can_overflow
      miteruby_intern_gvl_period_now
      miteruby_publish_gc_step
      miteruby_publish_gvl_period
      miteruby_raw_events_queue_destroy
      miteruby_raw_events_queue_init
      miteruby_raw_events_queue_read
      miteruby_raw_events_queue_reset_after_fork
      miteruby_raw_events_queue_wake_consumer
      miteruby_sample_event_publish_mask
      miteruby_sample_event_publish_sighandler
      miteruby_sample_event_publish_testing
      miteruby_serializer_init
    ])
  end
end

require "datadog/profiling"
if Datadog::Profiling.supported?
  require "datadog/profiling/pprof/pprof_pb"
  require "zstd-ruby"
end

module ProfileHelpers
  Sample = Struct.new(:locations, :values, :labels) do |_sample_class| # rubocop:disable Lint/StructNewOverride
    def value?(type)
      (values[type] || 0) > 0
    end

    def has_location?(path:, line:)
      locations.any? do |location|
        location.path == path && location.lineno == line
      end
    end
  end
  Frame = Struct.new(:label, :path, :lineno)

  def skip_if_profiling_not_supported
    skip_if_libdatadog_not_supported

    return if Datadog::Profiling.supported?

    # Ensure profiling was loaded correctly
    raise "Profiling does not seem to be available: #{Datadog::Profiling.unsupported_reason}. " \
      "Try running `bundle exec rake clean compile` before running this test."
  end

  def decode_profile(encoded_profile)
    ::Perftools::Profiles::Profile.decode(Zstd.decompress(encoded_profile._native_bytes))
  end

  def samples_from_pprof(encoded_profile)
    decoded_profile = decode_profile(encoded_profile)

    string_table = decoded_profile.string_table
    pretty_sample_types = decoded_profile.sample_type.map { |it| string_table[it.type].to_sym }

    decoded_profile.sample.map do |sample|
      Sample.new(
        sample.location_id.map { |location_id| decode_frame_from_pprof(decoded_profile, location_id) },
        pretty_sample_types.zip(sample.value).to_h,
        sample.label.map do |it|
          key = string_table[it.key].to_sym
          [key, ((it.num == 0) ? string_table[it.str] : ProfileHelpers.maybe_fix_label_range(key, it.num))]
        end.sort.to_h,
      ).freeze
    end
  end

  def decode_frame_from_pprof(decoded_profile, location_id)
    strings = decoded_profile.string_table
    location = decoded_profile.location.find { |loc| loc.id == location_id }
    raise "Unexpected: Multiple lines for location" unless location.line.size == 1

    line_entry = location.line.first
    function = decoded_profile.function.find { |func| func.id == line_entry.function_id }

    Frame.new(strings[function.name], strings[function.filename], line_entry.line)
  end

  def object_id_from(thread_id)
    match = thread_id.match(/\d+ \((?<object_id>\d+)\)/)
    match ? Integer(match[:object_id]) : -1
  end

  def samples_for_thread(samples, thread, expected_size: nil)
    result = samples.select do |sample|
      thread_id = sample.labels[:"thread id"]
      thread_id && object_id_from(thread_id) == thread.object_id
    end

    if expected_size
      expect(result.size).to(be(expected_size), "Found unexpected sample count in result: #{result}")
    end

    result
  end

  def sample_for_thread(samples, thread)
    samples_for_thread(samples, thread, expected_size: 1).first
  end

  def self.maybe_fix_label_range(key, value)
    if [:"local root span id", :"span id"].include?(key) && value < 0
      # pprof labels are defined to be decoded as signed values BUT the backend explicitly interprets these as unsigned
      # 64-bit numbers so we can still use them for these ids without having to fall back to strings
      value + 2**64
    else
      value
    end
  end

  def skip_if_gvl_profiling_not_supported(testcase)
    if RubyVersion.is?("< 3.2")
      testcase.skip "GVL profiling is only supported on Ruby >= 3.2"
    end
  end

  def asan_build?
    %w[CFLAGS LDFLAGS configure_args].any? do |key|
      RbConfig::CONFIG[key].to_s.include?("sanitize=address")
    end
  end

  # Under ASAN-built Ruby, we've seen flakiness in some of our tests.
  # We suspect this may be the ASAN fake stack keeping things alive, although we're not entirely sure...
  # For now let's skip these tests when testing with ASAN to avoid impacting CI
  def skip_asan_flaky
    skip "Skipped test to avoid flakiness in ASAN builds" if asan_build?
  end

  # Ruby's GC scans the machine stacks of live threads conservatively, so a stale value there can keep an object alive
  # (https://bugs.ruby-lang.org/issues/19460). Running the block on a thread that we join keeps that thread's stack out
  # of the scan, but the stacks of the other threads are still scanned, so we retry with new objects when one survives.
  #
  # The block receives a proc to call with each object that it expects to be garbage. Its result must not reference
  # them.
  def retry_until_garbage_collected(&block)
    max_attempts = 10
    max_attempts.times do
      garbage = ObjectSpace::WeakMap.new
      # Each object gets its own key, which this array keeps alive: Ruby 2.6 keeps an object alive while it is both a key
      # and a value of a WeakMap
      garbage_keys = []
      register_garbage = proc do |object|
        key = Object.new
        garbage_keys << key
        garbage[key] = object
      end

      result = Thread.new { block.call(register_garbage) }.value
      GC.start
      return result if garbage.keys.empty?
    end

    raise "Ruby's conservative GC kept an object alive in all #{max_attempts} attempts"
  end

  def loop_until(timeout_seconds: 5, check_condition_every_seconds: 0)
    started_at = Datadog::Core::Utils::Time.get_time

    deadline = started_at + timeout_seconds
    condition_deadline = started_at + check_condition_every_seconds

    while (now = Datadog::Core::Utils::Time.get_time) < deadline
      if check_condition_every_seconds > 0
        if now >= condition_deadline
          condition_deadline = now + check_condition_every_seconds
        else
          next
        end
      end

      result = yield
      return result if result
    end

    raise("Wait time exhausted!")
  end
end

RSpec.configure do |config|
  config.include ProfileHelpers
end

require "datadog/profiling/spec_helper"
require "datadog/profiling/collectors/stack"
require "datadog/profiling/collectors/thread_context"

require "bigdecimal"

# This file has a few lines that cannot be broken because we want some things to have the same line number when looking
# at their stack traces. Hence, we disable Rubocop's complaints here.
#
# rubocop:disable Layout/LineLength
RSpec.describe Datadog::Profiling::Collectors::Stack do
  before { skip_if_profiling_not_supported }

  subject(:collectors_stack) { described_class.new }

  let(:metric_values) { {"cpu-time" => 123, "cpu-samples" => 456, "wall-time" => 789} }
  let(:labels) { {"label_a" => "value_a", "label_b" => "value_b", "state" => "unknown"}.to_a }

  let(:raw_reference_stack) { stacks.fetch(:reference).freeze }
  let(:reference_stack) { convert_reference_stack(raw_reference_stack, module_names: false).freeze }
  let(:reference_stack_with_module_names) { convert_reference_stack(raw_reference_stack, module_names: true).freeze }
  let(:gathered_stack) do
    # Ruby 4.1's backtrace API can allocate to recover a block's original scope after GC.
    # The profiler must avoid allocating, so it reports "<top (freed)>". To compare the stacks,
    # we restore "<top (required)>" here because the only scopes collected in these examples
    # are the top levels of required files. Class and module bodies can also be collected,
    # which is why the LabelScope spec checks the raw sample directly.
    stacks.fetch(:gathered).each do |frame|
      frame.label = frame.label.sub("<top (freed)>", "<top (required)>")
    end.freeze
  end
  let(:native_filenames_enabled) { false }
  let(:show_classes) { true }

  def sample(thread, recorder_instance, metric_values_hash, labels_array, **options)
    numeric_labels_array = []
    described_class::Testing._native_sample(
      thread,
      recorder_instance,
      metric_values_hash,
      labels_array,
      numeric_labels_array,
      native_filenames_enabled: native_filenames_enabled,
      show_classes: show_classes,
      **options,
    )
  end

  shared_examples_for "matches the Ruby backtrace API" do
    context "when show_classes is disabled" do
      let(:show_classes) { false }

      it "matches the Ruby backtrace API" do
        expect(gathered_stack).to eq reference_stack
      end
    end

    context "when show_classes is enabled", if: RubyVersion.is?(">= 3.4") do
      let(:show_classes) { true }

      it "matches the Ruby backtrace API" do
        expect(gathered_stack).to eq reference_stack_with_module_names
      end
    end
  end

  shared_examples_for "matches the Ruby backtrace API in range" do |range|
    context "when show_classes is disabled" do
      let(:show_classes) { false }

      it "matches the Ruby backtrace API in range #{range}" do
        expect(gathered_stack[range]).to eq reference_stack[range]
      end
    end

    context "when show_classes is enabled", if: RubyVersion.is?(">= 3.4") do
      let(:show_classes) { true }

      it "matches the Ruby backtrace API in range #{range}" do
        expect(gathered_stack[range]).to eq reference_stack_with_module_names[range]
      end
    end
  end

  # This spec explicitly tests the main thread because an unpatched rb_profile_frames returns one more frame in the
  # main thread than the reference Ruby API. This is almost-surely a bug in rb_profile_frames, since the same frame
  # gets excluded from the reference Ruby API.
  context "when sampling the main thread" do
    let(:in_gc) { false }
    let(:stacks) { {reference: Thread.current.backtrace_locations, gathered: sample_and_decode(Thread.current, in_gc: in_gc)} }

    let(:reference_stack) do
      # To make the stacks comparable we slice off the actual Ruby `Thread#backtrace_locations` frame since that part
      # will necessarily be different
      expect(super().first.label).to eq "backtrace_locations"
      super()[1..-1]
    end

    let(:reference_stack_with_module_names) do
      # Same as above
      expect(super().first.label).to eq "Thread#backtrace_locations"
      super()[1..-1]
    end

    let(:gathered_stack) do
      # To make the stacks comparable we slice off everything starting from `sample_and_decode` since that part will
      # also necessarily be different
      expect(super()[0..2]).to match(
        [
          have_attributes(label: end_with("_native_sample")),
          have_attributes(label: end_with("sample")),
          have_attributes(label: end_with("sample_and_decode")),
        ],
      )
      super()[3..-1]
    end

    before do
      expect(Thread.current).to be(Thread.main), "Unexpected: RSpec is not running on the main thread"
    end

    include_examples "matches the Ruby backtrace API"

    context "when marking sample as being in garbage collection" do
      let(:in_gc) { true }

      it 'gathers a one-element stack with a "Garbage Collection" placeholder' do
        expect(stacks.fetch(:gathered)).to contain_exactly(have_attributes(label: "", path: "Garbage Collection", lineno: 0))
      end
    end
  end

  context "in a background thread" do
    let(:ready_queue) { Queue.new }
    let(:stacks) { {reference: background_thread.backtrace_locations, gathered: sample_and_decode(background_thread)} }
    let(:background_thread) { Thread.new(ready_queue, &do_in_background_thread) }
    let(:expected_eval_path) do
      # Starting in Ruby 3.3, the path on evals went from being "(eval)" to being "(eval at some_file.rb:line)"
      RubyVersion.is?("< 3.3") ? "(eval)" : match(/\(eval at .+stack_spec.rb:\d+\)/)
    end

    before do
      background_thread
      ready_queue.pop
    end

    after do
      background_thread.kill
      background_thread.join
    end

    # Kernel#sleep is one of many Ruby standard library APIs that are implemented using native code. Older versions of
    # rb_profile_frames did not include these frames in their output, so this spec tests that our rb_profile_frames fixes
    # do correctly overcome this.
    context "when sampling a sleeping thread" do
      let(:do_in_background_thread) do
        proc do |ready_queue|
          ready_queue << true
          sleep
        end
      end

      include_examples "matches the Ruby backtrace API"

      it "has a sleeping frame at the top of the stack" do
        expect(reference_stack.first.label).to eq "sleep"
      end
    end

    # rubocop:disable Style/EvalWithLocation
    context "when sampling a top-level eval" do
      let(:do_in_background_thread) do
        proc do
          eval(
            %(
            ready_queue << true
            sleep
          ),
          )
        end
      end

      include_examples "matches the Ruby backtrace API"

      it "has eval frames on the stack" do
        expect(reference_stack[0..2]).to contain_exactly(
          have_attributes(label: "sleep", path: expected_eval_path),
          have_attributes(label: "<top (required)>", path: expected_eval_path),
          have_attributes(label: "eval", path: end_with("stack_spec.rb")),
        )
      end
    end

    # We needed to patch our custom rb_profile_frames to match the reference stack on this case
    context "when sampling an eval/instance eval inside an object" do
      let(:eval_test_class) do
        Class.new do
          def initialize(ready_queue)
            @ready_queue = ready_queue
          end

          def call_eval
            eval("call_instance_eval")
          end

          def call_instance_eval
            instance_eval("call_sleep")
          end

          def call_sleep
            @ready_queue << true
            sleep
          end
        end
      end
      let(:do_in_background_thread) do
        proc do |ready_queue|
          eval_test_class.new(ready_queue).call_eval
        end
      end

      include_examples "matches the Ruby backtrace API"

      it "has two eval frames on the stack" do
        expect(reference_stack).to include(
          # These two frames are the frames that get created with the evaluation of the string, e.g. if instead of
          # `eval("foo")` we did `eval { foo }` then it is the block containing foo; eval with a string works similarly,
          # although you don't see a block there.
          have_attributes(label: "call_eval", path: expected_eval_path, lineno: 1),
          have_attributes(label: "call_instance_eval", path: expected_eval_path, lineno: 1),
        )
      end
    end

    context "when sampling an eval with a custom file and line provided" do
      let(:eval_line) { 123456789 }
      let(:do_in_background_thread) do
        proc do |ready_queue|
          eval("ready_queue << true; sleep", binding, "/this/is/a/fake_file_.rb", eval_line)
        end
      end

      include_examples "matches the Ruby backtrace API"

      it "has a frame with the custom file and line provided on the stack" do
        expect(gathered_stack).to include(
          have_attributes(path: "/this/is/a/fake_file_.rb", lineno: eval_line),
        )
      end

      context "when the custom line is negative" do
        let(:eval_line) { -7 }

        it "keeps the filename and reports an unknown line" do
          expect(gathered_stack).to include(
            have_attributes(path: "/this/is/a/fake_file_.rb", lineno: 0),
          )
        end
      end
    end
    # rubocop:enable Style/EvalWithLocation

    context "when sampling the interesting backtrace helper" do
      # rubocop:disable Style/GlobalVars
      let(:do_in_background_thread) do
        proc do |ready_queue|
          $ibh_ready_queue = ready_queue
          load("#{__dir__}/interesting_backtrace_helper.rb")
        end
      end

      after do
        $ibh_ready_queue = nil
      end
      # rubocop:enable Style/GlobalVars

      # On Ruby < 3.4, Ruby doesn't have a native way to get module names, so our "reference_stack_with_module_names"
      # can't be used as a comparison. Yet, it's still useful to assert that we get something sane, so this
      # `golden_result` is the result of getting the stack on Ruby 3.4+, and we expect all supported Rubies to match it.
      let(:golden_result) {
        <<~BACKTRACE.lines.map(&:chomp)
          Kernel#sleep
          IbhClassA#hello
          IbhModuleB::IbhClassB#hello
          IbhModuleC.hello
          IbhClassWithStaticMethod.hello
          IbhModuleD#hello
          <module:IbhGlobals> (block)
          <module:IbhGlobals> (block)
          hello
          IbhClassE#hello
          Method#call
          hello
          IbhModuleE.hello
          IbhClassH#method_missing
          IbhClassF#hello (block)
          Integer#times
          IbhClassF#hello
          <top (required)> (block)
          hello
          hello
          hello
          Object#ibh_method_with_complex_parameters
          IbhClassJ#hello (block)
          IbhClassJ#hello_helper
          IbhClassJ#hello (block)
          IbhClassJ#hello_helper
          IbhClassJ#hello
          IbhClassK#hello
          Kernel#eval
          IbhClassK#hello
          IbhClassL#hello
          BasicObject#instance_eval
          IbhClassL#hello
          IbhClassM#hello
          Kernel#eval
          IbhClassM#hello
          <top (required)> (block)
          Integer#times
          <top (required)> (block)
          hello (block)
          Array#map
          hello
          Object#ibh_subclass_of_anonymous_class
          IbhModuleO.hello
          IbhOperator#<<
          Object#ibh_top_level_hello
        BACKTRACE
      }

      context "on a Ruby that can provide a reference including module names", if: RubyVersion.is?(">= 3.4") do
        it "matches the Ruby backtrace API AND matches a golden result" do
          reference_stack_without_unmatched = reference_stack_with_module_names.dup
          gathered_stack_without_unmatched = gathered_stack.dup

          if RubyVersion.is?(">= 4")
            # In Ruby 4, due to https://bugs.ruby-lang.org/issues/20968 while internally Integer#times has the path
            # `<internal:numeric>` (and this is what the profiler observes), Ruby actually hides this and "blames" it
            # on the last ruby file/line that was on the stack.
            # This is a mistake in CRuby: we must not pretend Integer#times is defined in user code when it is not.
            # It's also consistent with us showing the native library filename for C frames (instead of some Ruby caller).

            trim_mismatched_frames(
              reference: [reference_stack_without_unmatched, "Integer#times", "#{__dir__}/interesting_backtrace_helper.rb"],
              gathered: [gathered_stack_without_unmatched, "Integer#times", "<internal:numeric>"],
            )
          end

          expect(gathered_stack_without_unmatched).to eq reference_stack_without_unmatched

          # Validate that `golden_result` is still up-to-date
          # For some reason RSpec is terrible at showing differences with eq() and start_with(), so we do it ourselves
          gathered_stack_prefix = gathered_stack.map(&:label)[0, golden_result.size]
          # puts nil, gathered_stack_prefix, nil, golden_result, nil
          expect(gathered_stack_prefix).to include(*golden_result)
          gathered_stack_prefix.zip(golden_result) { |a, e|
            expect(a).to eq(e)
          }
          expect(gathered_stack_prefix).to eq(golden_result)
        end

        # This method trims some frames that aren't comparable between Ruby and the profiler if and only if both arrays
        # (gathered and reference) match at the same time. After we trim these frames, whatever remains can be compared
        # directly.
        def trim_mismatched_frames(reference:, gathered:)
          reference_stack, reference_name, reference_path = reference.to_a
          gathered_stack, gathered_name, gathered_path = gathered.to_a

          expect(reference_stack.length).to eq gathered_stack.length

          # We iterate backwards so we can mutate in place and don't need to worry about indexes changing
          reference_stack.each_index.reverse_each do |index|
            gathered_frame = gathered_stack[index]
            found_gathered = gathered_frame.label == gathered_name && gathered_frame.path == gathered_path

            next unless found_gathered

            reference_frame = reference_stack[index]
            found_reference = reference_frame.label == reference_name && reference_frame.path == reference_path

            expect(found_reference).to eq(found_gathered), "Unexpected at index #{index}, reference: #{reference_frame}, gathered: #{gathered_frame}"

            reference_stack.delete_at(index)
            gathered_stack.delete_at(index)
          end
        end
      end

      context "on a Ruby that can't provide a reference including module names", if: RubyVersion.is?("< 3.4") do
        let(:show_classes) { false }

        it "matches the Ruby backtrace API AND matches a golden result" do
          expect(gathered_stack).to eq reference_stack
          expect(sample_and_decode(background_thread, show_classes: true).map(&:label)).to start_with(golden_result)
        end
      end
    end

    context "when sampling a thread with native frames" do
      let(:do_in_background_thread) do
        proc do |ready_queue|
          catch do
            BigDecimal.save_rounding_mode do
              @expected_line = __LINE__ + 2 # Sleep
              ready_queue << true
              sleep
            end
          end
        end
      end

      include_examples "matches the Ruby backtrace API"

      context "when native filenames are enabled" do
        let(:native_filenames_enabled) { true }

        include_examples "matches the Ruby backtrace API in range", (5..-1)

        it "includes the real native filename for the top frames" do
          expect(gathered_stack[0..4]).to contain_exactly(
            # Sleep is expected to be native BUT since it's at the top of the stack we don't replace the path or lineno
            # (see comment on `set_file_info_for_cfunc` for why)
            have_attributes(label: "Kernel#sleep", path: __FILE__, lineno: @expected_line),
            have_attributes(label: "<top (required)> (block)", path: __FILE__, lineno: @expected_line),
            # Bigdecimal is a native extension shipped separately from Ruby
            have_attributes(label: "BigDecimal.save_rounding_mode", path: end_with("bigdecimal.so").or(end_with("bigdecimal.bundle")), lineno: 0),
            have_attributes(label: "<top (required)> (block)", path: __FILE__, lineno: be_positive),
            # We expect the native filename for catch to be inside the Ruby VM -- either in the ruby binary or the libruby library
            have_attributes(label: "Kernel#catch", path: described_class._native_ruby_native_filename, lineno: 0),
          )
        end
      end
    end

    context "when sampling a thread calling super into a native method" do
      let(:module_calling_super) do
        Module.new do
          def save_rounding_mode # rubocop:disable Lint/UselessMethodDefinition
            super
          end
        end
      end
      let(:patched_big_decimal) { BigDecimal.dup.tap { |it| it.singleton_class.prepend(module_calling_super) } }
      let(:do_in_background_thread) do
        proc do |ready_queue|
          patched_big_decimal.save_rounding_mode do
            ready_queue << true
            sleep
          end
        end
      end

      if RubyVersion.is?(">= 4.1")
        # Ruby 4.1 labels the copied native method by its original BigDecimal owner; we still use the anonymous copy.
        let(:reference_stack_with_module_names) do
          super().map do |frame|
            if frame.label == "BigDecimal.save_rounding_mode"
              frame.dup.tap { |it| it.label = "save_rounding_mode" }
            else
              frame
            end
          end
        end
      end

      include_examples "matches the Ruby backtrace API"

      context "when native filenames are enabled" do
        let(:native_filenames_enabled) { true }

        include_examples "matches the Ruby backtrace API in range", (4..-1)

        it "includes the real native filename for the top frames" do
          expect(gathered_stack[0..3]).to contain_exactly(
            have_attributes(label: "Kernel#sleep", path: __FILE__, lineno: be_positive),
            have_attributes(label: "<top (required)> (block)", path: __FILE__, lineno: be_positive),
            # Bigdecimal is a native extension shipped separately from Ruby
            have_attributes(label: "save_rounding_mode", path: end_with("bigdecimal.so").or(end_with("bigdecimal.bundle")), lineno: 0),
            # This is the frame in module_calling_super.save_rounding_mode (the one that calls super)
            have_attributes(label: "save_rounding_mode", path: __FILE__, lineno: be_positive),
          )
        end
      end
    end

    context "when sampling a thread in gvl waiting state" do
      let(:do_in_background_thread) do
        proc do |ready_queue|
          ready_queue << true
          sleep
        end
      end

      context "when the thread has cpu time" do
        let(:metric_values) { {"cpu-time" => 123, "cpu-samples" => 456, "wall-time" => 789} }

        it do
          expect {
            sample_and_decode(background_thread, :labels, is_gvl_waiting_state: true)
          }.to raise_error(::RuntimeError, /BUG: .* is_gvl_waiting/)
        end
      end

      context "when the thread has wall time but no cpu time" do
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 456, "wall-time" => 789} }

        it do
          expect(sample_and_decode(background_thread, :labels, is_gvl_waiting_state: true)).to include(state: "waiting for gvl")
        end

        it "takes precedence over approximate state categorization" do
          expect(sample_and_decode(background_thread, :labels, is_gvl_waiting_state: false)).to include(state: "sleeping")
        end
      end
    end

    describe "approximate thread state categorization based on current stack" do
      before do
        wait_for { background_thread.backtrace_locations.first.base_label }.to eq(expected_method_name)
      end

      describe "state label validation" do
        let(:expected_method_name) { "sleep" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            sleep
          end
        end
        let(:labels) { [] }

        context "when taking a cpu/wall-time sample and the state label is missing" do
          let(:metric_values) { {"cpu-samples" => 1} }

          it "raises an exception" do
            expect { gathered_stack }.to raise_error(::RuntimeError, /BUG: Unexpected missing state_label/)
          end
        end

        context "when taking a non-cpu/wall-time sample and the state label is missing" do
          let(:metric_values) { {"cpu-samples" => 0} }

          it "does not raise an exception" do
            expect(gathered_stack).to be_truthy
          end
        end
      end

      context "when sampling a thread with cpu-time" do
        let(:expected_method_name) { "sleep" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            sleep
          end
        end
        let(:metric_values) { {"cpu-time" => 123, "cpu-samples" => 456, "wall-time" => 789} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "had cpu")
        end
      end

      context "when sampling a sleeping thread with no cpu-time" do
        let(:expected_method_name) { "sleep" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            sleep
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "sleeping")
        end

        context "when calling the Kernel singleton method" do
          let(:do_in_background_thread) do
            proc do |ready_queue|
              ready_queue << true
              Kernel.sleep
            end
          end

          it do
            expect(sample_and_decode(background_thread, :labels)).to include(state: "sleeping")
          end
        end

        context "when calling a copied Method object" do
          let(:do_in_background_thread) do
            proc do |ready_queue|
              sleeper = Kernel.method(:sleep).unbind.bind(Kernel)
              ready_queue << true
              sleeper.call
            end
          end

          it do
            expect(sample_and_decode(background_thread, :labels)).to include(state: "sleeping")
          end
        end

        # See comment on sample_thread in collectors_stack.c for details of why we do this
        context "when wall_time is zero" do
          let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 0} }

          it do
            expect(sample_and_decode(background_thread, :labels)).to include(state: "sleeping")
          end
        end
      end

      context "when sampling a thread waiting on a select" do
        let(:expected_method_name) { "select" }
        let(:server_socket) { TCPServer.new(6006) }
        let(:background_thread) { Thread.new(ready_queue, server_socket, &do_in_background_thread) }
        let(:do_in_background_thread) do
          proc do |ready_queue, server_socket|
            ready_queue << true
            IO.select([server_socket])
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        after do
          background_thread.kill
          background_thread.join
          server_socket.close
        end

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "waiting")
        end
      end

      context "when sampling a thread blocked on Thread#join" do
        let(:expected_method_name) { "join" }
        let(:another_thread) { Thread.new { sleep } }
        let(:background_thread) { Thread.new(ready_queue, another_thread, &do_in_background_thread) }
        let(:do_in_background_thread) do
          proc do |ready_queue, another_thread|
            ready_queue << true
            another_thread.join
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        after do
          another_thread.kill
          another_thread.join
        end

        it do
          sample = sample_and_decode(background_thread, :itself)
          expect(sample.labels).to(
            include(state: "blocked"),
            "**If you see this test flaking, please report it to @ivoanjo!**\n\n" \
            "sample: #{sample}",
          )
        end
      end

      context "when sampling a thread blocked on Mutex#synchronize" do
        let(:expected_method_name) { "synchronize" }
        let(:locked_mutex) { Mutex.new.tap(&:lock) }
        let(:background_thread) { Thread.new(ready_queue, locked_mutex, &do_in_background_thread) }
        let(:do_in_background_thread) do
          proc do |ready_queue, locked_mutex|
            ready_queue << true
            locked_mutex.synchronize {}
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "blocked")
        end
      end

      context "when sampling a thread blocked on Mutex#lock" do
        let(:expected_method_name) { "lock" }
        let(:locked_mutex) { Mutex.new.tap(&:lock) }
        let(:background_thread) { Thread.new(ready_queue, locked_mutex, &do_in_background_thread) }
        let(:do_in_background_thread) do
          proc do |ready_queue, locked_mutex|
            ready_queue << true
            locked_mutex.lock
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "blocked")
        end
      end

      context "when sampling a thread blocked on Monitor#synchronize" do
        let(:expected_method_name) do
          # On older Rubies Monitor is implemented using Mutex instead of natively
          if RubyVersion.is?("< 2.7")
            "lock"
          else
            "synchronize"
          end
        end
        let(:locked_monitor) { Monitor.new.tap(&:enter) }
        let(:background_thread) { Thread.new(ready_queue, locked_monitor, &do_in_background_thread) }
        let(:do_in_background_thread) do
          proc do |ready_queue, locked_monitor|
            ready_queue << true
            locked_monitor.synchronize {}
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "blocked")
        end
      end

      context "when sampling a thread sleeping on Mutex#sleep" do
        let(:expected_method_name) { "sleep" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            mutex = Mutex.new
            mutex.lock
            ready_queue << true
            mutex.sleep
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "sleeping")
        end
      end

      context "when sampling a thread waiting on a IO object" do
        let(:expected_method_name) { "wait_readable" }
        let(:server_socket) { TCPServer.new(6006) }
        let(:background_thread) { Thread.new(ready_queue, server_socket, &do_in_background_thread) }
        let(:do_in_background_thread) do
          proc do |ready_queue, server_socket|
            ready_queue << true
            server_socket.wait_readable
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        after do
          background_thread.kill
          background_thread.join
          server_socket.close
        end

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "network")
        end
      end

      context "when sampling a thread waiting on a Queue object" do
        let(:expected_method_name) { "pop" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            Queue.new.pop
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "waiting")
        end

        [:deq, :shift].each do |queue_method|
          context "when calling the #{queue_method} alias" do
            let(:do_in_background_thread) do
              proc do |ready_queue|
                ready_queue << true
                Queue.new.public_send(queue_method)
              end
            end

            it do
              expect(sample_and_decode(background_thread, :labels)).to include(state: "waiting")
            end
          end
        end

        it "preserves implementation identities across GC compaction" do
          skip "GC compaction is not available" unless GC.respond_to?(:verify_compaction_references)

          GC.verify_compaction_references

          expect(sample_and_decode(background_thread, :labels)).to include(state: "waiting")
        end
      end

      context "when sampling a thread waiting on a SizedQueue object" do
        let(:expected_method_name) { "pop" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            SizedQueue.new(10).pop
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "waiting")
        end
      end

      context "when sampling a thread waiting on a ConditionVariable object" do
        # In Ruby 4, we can directly match on ConditionVariable; for Ruby 2 & 3, wait delegates to sleep so we can't match as directly
        let(:expected_method_name) { RubyVersion.is?(">= 4") ? "wait" : "sleep" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            ConditionVariable.new.wait(Mutex.new.tap(&:lock))
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "#{expected_method_name}ing")
        end
      end

      context "when sampling a thread in an unknown state" do
        let(:expected_method_name) { "stop" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            Thread.stop
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "unknown")
        end
      end

      context "when an unrelated native method has the same name" do
        let(:expected_method_name) { "join" }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            described_class::Testing.join
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it "does not classify it as Thread#join" do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "unknown")
        end
      end

      context "when an unrelated Ruby method has the same name and filename" do
        let(:expected_method_name) { "pop" }
        let(:filename) { "<internal:thread_sync>" }
        let(:do_in_background_thread) do
          queue_class = Class.new
          queue_class.class_eval("def pop(ready_queue); ready_queue << true; while true; end; end", filename, __LINE__) # rubocop:disable Style/EvalWithLocation

          proc { |ready_queue| queue_class.new.pop(ready_queue) }
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it "does not classify it as Queue#pop" do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "unknown")
        end
      end

      context "when sampling the idle sampling helper thread" do
        let(:expected_method_name) { "_native_idle_sampling_loop" }
        let(:cpu_and_wall_time_worker) {
          instance_double(
            Datadog::Profiling::Collectors::CpuAndWallTimeWorker,
            _native_profiler_internal_thread_started: nil,
            _native_profiler_internal_thread_done: nil,
          )
        }
        let(:idle_sampling_helper) { Datadog::Profiling::Collectors::IdleSamplingHelper.new }
        let(:do_in_background_thread) do
          proc do |ready_queue|
            ready_queue << true
            Datadog::Profiling::Collectors::IdleSamplingHelper._native_idle_sampling_loop(idle_sampling_helper, cpu_and_wall_time_worker)
          end
        end
        let(:metric_values) { {"cpu-time" => 0, "cpu-samples" => 1, "wall-time" => 1} }

        it do
          expect(sample_and_decode(background_thread, :labels)).to include(state: "waiting")
        end
      end
    end

    context "when sampling a stack with a dynamically-generated template method name" do
      let(:untrimmed_method_name) { "_app_views_layouts_explore_html_haml__2304485752546535910_211320" }
      let(:filename) { "/myapp/app/views/layouts/explore.html.haml" }
      let(:dummy_template) { double("Dummy template object") }

      let(:do_in_background_thread) do
        # rubocop:disable Security/Eval
        # rubocop:disable Style/EvalWithLocation
        # rubocop:disable Style/DocumentDynamicEvalDefinition
        eval(
          %(
            def dummy_template.#{untrimmed_method_name}(ready_queue)
              ready_queue << true
              sleep
            end

            proc { |ready_queue| dummy_template.#{untrimmed_method_name}(ready_queue) }
          ),
          binding,
          filename,
          123456,
        )
        # rubocop:enable Security/Eval
        # rubocop:enable Style/EvalWithLocation
        # rubocop:enable Style/DocumentDynamicEvalDefinition
      end

      it "samples the frame with a simplified method name" do
        expect(gathered_stack).to include(
          have_attributes(
            path: filename,
            label: end_with("_app_views_layouts_explore_html_haml"),
          ),
        )
      end

      context "when method name ends with three ___ instead of two" do
        let(:untrimmed_method_name) { super().gsub("__", "___") }

        it "samples the frame with a simplified method name" do
          expect(gathered_stack).to include(
            have_attributes(
              path: filename,
              label: end_with("_app_views_layouts_explore_html_haml"),
            ),
          )
        end
      end

      context "when filename ends with .rb" do
        let(:filename) { "example.rb" }

        it "does not trim the method name" do
          expect(gathered_stack).to include(have_attributes(path: filename, label: end_with(untrimmed_method_name)))
        end
      end

      context "when method does not end with __number_number" do
        let(:untrimmed_method_name) { super().gsub("__", "_") }

        it "does not trim the method name" do
          expect(gathered_stack).to include(have_attributes(path: filename, label: end_with(untrimmed_method_name)))
        end
      end

      context "when method only has __number_number" do
        let(:untrimmed_method_name) { "__2304485752546535910_211320" }

        it "does not trim the method name" do
          expect(gathered_stack).to include(have_attributes(path: filename, label: end_with(untrimmed_method_name)))
        end
      end

      context "when sampling a block inside the template method" do
        let(:do_in_background_thread) do
          # rubocop:disable Security/Eval
          # rubocop:disable Style/EvalWithLocation
          # rubocop:disable Style/DocumentDynamicEvalDefinition
          eval(
            %(
              def dummy_template.#{untrimmed_method_name}(ready_queue)
                [1].each do
                  ready_queue << true
                  sleep
                end
              end

              proc { |ready_queue| dummy_template.#{untrimmed_method_name}(ready_queue) }
            ),
            binding,
            filename,
            123456,
          )
          # rubocop:enable Security/Eval
          # rubocop:enable Style/EvalWithLocation
          # rubocop:enable Style/DocumentDynamicEvalDefinition
        end

        it "samples the block frame with a simplified method name" do
          expect(gathered_stack).to include(
            have_attributes(
              path: filename,
              label: end_with("_app_views_layouts_explore_html_haml (block)"),
            ),
          )
        end

        context "when show_classes is disabled" do
          let(:show_classes) { false }

          it "samples the block frame with a simplified method name" do
            expect(gathered_stack).to include(
              have_attributes(
                path: filename,
                label: end_with("_app_views_layouts_explore_html_haml"),
              ),
            )
          end
        end

        context "when the template method is on a named class" do
          let(:do_in_background_thread) do
            template_class = stub_const("DummyTemplateClass", Class.new)
            # rubocop:disable Style/EvalWithLocation
            # rubocop:disable Style/DocumentDynamicEvalDefinition
            template_class.class_eval(
              %(
                def #{untrimmed_method_name}(ready_queue)
                  [1].each do
                    ready_queue << true
                    sleep
                  end
                end
              ),
              filename,
              123456,
            )
            # rubocop:enable Style/DocumentDynamicEvalDefinition
            # rubocop:enable Style/EvalWithLocation
            template = template_class.new

            proc { |ready_queue| template.send(untrimmed_method_name, ready_queue) }
          end

          it "samples the block frame with a simplified qualified method name" do
            expect(gathered_stack).to include(
              have_attributes(
                path: filename,
                label: "DummyTemplateClass#_app_views_layouts_explore_html_haml (block)",
              ),
            )
          end
        end
      end
    end
  end

  context "when sampling a block that outlives its class body" do
    let(:can_collect_class_body) do
      # TODO: Once Ruby 4.1.0 stable is released, remove the RUBY_DESCRIPTION check for preview1 and preview2.
      RubyVersion.is?(">= 4.1") && !RUBY_DESCRIPTION.match?(/4\.1\.0preview[12]\b/) && !RubyVM.keep_script_lines
    end

    subject(:sampled_stack) do
      stub_const("LabelScope", Class.new)
      # A short-lived thread keeps stale references on the compiler's stack from pinning the class body.
      callback = Thread.new do
        eval(<<~RUBY, binding, "<compiled>") # rubocop:disable Style/EvalWithLocation
          class LabelScope
            proc { |&sample| sample.call }
          end
        RUBY
      end.value
      4.times { GC.start(full_mark: true, immediate_sweep: true) }

      callback.call { sample_and_decode(Thread.current) }
    end

    context "when Ruby can collect the class body ISeq" do
      before { skip "Ruby retains the class body ISeq" unless can_collect_class_body }

      it "uses the freed root label" do
        is_expected.to include(have_attributes(path: "<compiled>", label: "<top (freed)> (block)"))
      end
    end

    context "when Ruby retains the class body ISeq" do
      before { skip "Ruby can collect the class body ISeq" if can_collect_class_body }

      it "preserves the class body label" do
        is_expected.to include(have_attributes(path: "<compiled>", label: "<class:LabelScope> (block)"))
      end
    end
  end

  context "when sampling a thread calling a method on a class nested under an anonymous module" do
    let(:show_classes) { true }
    let(:named_under_anonymous) do
      klass = Class.new do
        def hello(&block)
          block.call
        end
      end
      Module.new.const_set(:Foo, klass)
      klass
    end

    it "omits the non-permanent module name to avoid breaking flamegraph aggregation" do
      stack = named_under_anonymous.new.hello { sample_and_decode(Thread.current) }

      hello_frame = stack.find { |frame| frame.label.end_with?("hello") }
      expect(hello_frame.label).to eq("hello"),
        "Expected just 'hello' without a class prefix, but got '#{hello_frame.label}'. " \
        "Non-permanent names like '#<Module:0x...>::Foo' should be excluded."
    end
  end

  # A subclass that reinstalls the parent's method via `define_method(name, parent.instance_method(name))` shares
  # its iseq with the parent, but has a different cme. Because the per-thread frame cache
  # keys on iseq + pc + cme, sampling both at the same stack position must still report each method's own class,
  # not reuse the first one.
  # Uses a thread_context_collector because it owns a persistent sampling buffer with frame caching across calls.
  context "when sampling a method iseq shared across classes" do
    let(:show_classes) { true }

    it "does not reuse a stale class name from the frame cache" do
      stub_const("ClassWithOriginalMethod", Class.new do
        def original
          yield
        end
      end)
      stub_const("SubclassSharingMethodIseq", Class.new(ClassWithOriginalMethod))
      SubclassSharingMethodIseq.define_method(:aliased, ClassWithOriginalMethod.instance_method(:original))

      recorder = Datadog::Profiling::StackRecorder.for_testing
      thread_context_collector = Datadog::Profiling::Collectors::ThreadContext.for_testing(recorder: recorder, show_classes: show_classes)

      ClassWithOriginalMethod.new.original do
        Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample(thread_context_collector, false)
      end
      SubclassSharingMethodIseq.new.aliased do
        Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample(thread_context_collector, false)
      end

      decoded_samples = samples_from_pprof(recorder.serialize!)
      labels = samples_for_thread(decoded_samples, Thread.current).map do |captured|
        captured.locations.find { |frame|
          frame.label.end_with?("#original", "#aliased")
        }&.label
      end.compact

      # This should probably be ClassWithOriginalMethod#original twice anyway,
      # because SubclassSharingMethodIseq#original does not exist,
      # see https://bugs.ruby-lang.org/issues/22197.
      expect(labels).to contain_exactly(
        "ClassWithOriginalMethod#original",
        "SubclassSharingMethodIseq#original",
      )
    end
  end

  # Qualified names get kept in the per-thread sampling buffer and reused while a frame stays in it, so sampling an
  # unchanged stack repeatedly must keep reporting the same name, including when it's too long to be kept around.
  context "when sampling an unchanged stack repeatedly" do
    let(:show_classes) { true }
    let(:class_name) { "ClassWithShortName" }

    def sample_class_three_times(klass)
      recorder = Datadog::Profiling::StackRecorder.for_testing
      thread_context_collector = Datadog::Profiling::Collectors::ThreadContext.for_testing(
        recorder: recorder, show_classes: show_classes,
      )

      3.times do
        klass.new.method_being_sampled do
          Datadog::Profiling::Collectors::ThreadContext::Testing._native_sample(thread_context_collector, false)
        end
      end

      samples_for_thread(samples_from_pprof(recorder.serialize!), Thread.current).map do |captured|
        captured.locations.find { |frame| frame.label.end_with?("#method_being_sampled") }&.label
      end
    end

    it "reports the same name for every sample" do
      klass = stub_const(class_name, Class.new do
        def method_being_sampled
          yield
        end
      end)

      expect(sample_class_three_times(klass)).to eq(["#{class_name}#method_being_sampled"] * 3)
    end

    context "when the name is longer than what the sampling buffer keeps" do
      let(:class_name) { "ClassWith#{"AVeryLongName" * 10}" }

      it "reports the same name for every sample" do
        klass = stub_const(class_name, Class.new do
          def method_being_sampled
            yield
          end
        end)

        expect(sample_class_three_times(klass)).to eq(["#{class_name}#method_being_sampled"] * 3)
      end
    end
  end

  context "when sampling inside a Ruby::Box", if: RubyVersion.is?(">= 4.0") do
    it "reports the class name of a core class the box monkey patched" do
      skip "https://bugs.ruby-lang.org/issues/22339" if asan_build?

      require "open3"

      spec_dir = File.expand_path("../../..", __dir__)
      script = <<~RUBY
        require "datadog"
        require "datadog/profiling/collectors/stack"
        require "datadog/profiling/pprof/pprof_pb"
        require "zstd-ruby"

        box = Ruby::Box.new
        box.require("#{__dir__}/helper/ruby_box_sampler.rb")

        recorder = Datadog::Profiling::StackRecorder.for_testing
        box::BoxedSampler.sample(
          Datadog::Profiling::Collectors::Stack::Testing,
          recorder,
          #{metric_values.inspect},
          #{labels.inspect},
        )

        profile = Perftools::Profiles::Profile.decode(Zstd.decompress(recorder.serialize!._native_bytes))
        profile.sample.first.location_id.each do |location_id|
          location = profile.location.find { |it| it.id == location_id }
          function = profile.function.find { |it| it.id == location.line.first.function_id }
          puts profile.string_table[function.name]
        end
      RUBY

      stdout, stderr, status = Open3.capture3(
        {"RUBY_BOX" => "1"},
        RbConfig.ruby,
        "-I",
        spec_dir,
        "-e",
        script,
      )

      expect(status.success?).to be(true), "Sampling inside a Ruby::Box failed. stderr: #{stderr}"
      expect(stdout.lines).to include("String#method_patched_in_box\n")
    end
  end

  context "when sampling a thread with a stack that is deeper than the configured max_frames" do
    let(:max_frames) { 400 }
    let(:target_stack_depth) { 500 }
    let(:thread_with_deep_stack) { DeepStackSimulator.thread_with_stack_depth(target_stack_depth) }

    let(:in_gc) { false }
    let(:stacks) { {reference: thread_with_deep_stack.backtrace_locations, gathered: sample_and_decode(thread_with_deep_stack, max_frames: max_frames, in_gc: in_gc)} }

    after do
      thread_with_deep_stack.kill
      thread_with_deep_stack.join
    end

    it "gathers exactly max_frames frames" do
      expect(gathered_stack.size).to be max_frames
    end

    context "when adjusted for missing frames" do
      let(:reference_stack) { super()[-(max_frames - 1)..-1] }
      include_examples "matches the Ruby backtrace API in range", (-399..-1)
    end

    it "gathers max_frames frames from the root of the thread and replaces the topmost frame with a placeholder" do
      expect(gathered_stack).to match(
        [
          have_attributes(label: "Truncated Frames", path: "", lineno: 0),
          *399.downto(2).map { |depth| have_attributes(label: "DeepStackSimulator#deep_stack_#{depth}") },
          have_attributes(label: "DeepStackSimulator.thread_with_stack_depth (block)"),
        ],
      )
    end

    context "when stack is the same depth as the configured max_frames" do
      let(:target_stack_depth) { max_frames }

      it "includes a placeholder frame as the topmost frame of the stack" do
        expect(gathered_stack.first).to have_attributes(label: "Truncated Frames", path: "", lineno: 0)
      end
    end

    context "when stack is exactly 1 item less deep than the configured max_frames" do
      let(:target_stack_depth) { max_frames - 1 }

      include_examples "matches the Ruby backtrace API"
    end
  end

  context "when sampling a dead thread" do
    let(:dead_thread) { Thread.new {}.tap(&:join) }

    let(:in_gc) { false }
    let(:stacks) { {reference: dead_thread.backtrace_locations, gathered: sample_and_decode(dead_thread, in_gc: in_gc)} }

    it "gathers an empty stack" do
      expect(gathered_stack).to be_empty
    end

    context "when marking sample as being in garbage collection" do
      let(:in_gc) { true }

      it "gathers a stack with a garbage collection placeholder" do
        # @ivoanjo: I... don't think this can happen in practice. It's debatable if we should still have the placeholder
        # frame or not, but for ease of implementation I chose this path, and I added this spec just to get coverage on
        # this corner case.
        expect(gathered_stack).to contain_exactly(have_attributes(label: "", path: "Garbage Collection", lineno: 0))
      end
    end
  end

  context "when sampling a thread with empty locations" do
    let(:ready_pipe) { IO.pipe }
    let(:in_gc) { false }
    let(:stacks) { {reference: thread_with_empty_locations.backtrace_locations, gathered: sample_and_decode(thread_with_empty_locations, in_gc: in_gc)} }
    let(:finish_pipe) { IO.pipe }

    let(:thread_with_empty_locations) do
      read_ready_pipe, write_ready_pipe = ready_pipe
      read_finish_pipe, write_finish_pipe = finish_pipe

      # Process.detach returns a `Process::Waiter` thread that always has an empty stack but that's actually running
      # native code
      Process.detach(
        fork do
          # Signal ready to parent
          read_ready_pipe.close
          write_ready_pipe.write("ready")
          write_ready_pipe.close

          # Wait for parent to signal we can exit
          write_finish_pipe.close
          read_finish_pipe.read
          read_finish_pipe.close
        end,
      )
    end

    before do
      thread_with_empty_locations

      # Wait for child to signal ready
      read_ready_pipe, write_ready_pipe = ready_pipe
      write_ready_pipe.close
      expect(read_ready_pipe.read).to eq "ready"
      read_ready_pipe.close

      expect(reference_stack).to be_empty
    end

    after do
      # Ensure we are not leaking file descriptors
      ready_pipe.map(&:close)

      # Signal child to exit
      finish_pipe.map(&:close)

      thread_with_empty_locations.join
    end

    it 'gathers a one-element stack with a "In native code" placeholder' do
      expect(gathered_stack).to contain_exactly(have_attributes(label: "", path: "In native code", lineno: 0))
    end

    context "when marking sample as being in garbage collection" do
      let(:in_gc) { true }

      it 'gathers a one-element stack with a "Garbage Collection" placeholder' do
        expect(stacks.fetch(:gathered)).to contain_exactly(have_attributes(label: "", path: "Garbage Collection", lineno: 0))
      end
    end
  end

  context "when trying to sample something which is not a thread" do
    it "raises a TypeError" do
      expect do
        sample(:not_a_thread, Datadog::Profiling::StackRecorder.for_testing, metric_values, labels)
      end.to raise_error(TypeError)
    end
  end

  context "when max_frames is too small" do
    it "raises an ArgumentError" do
      expect do
        sample(Thread.current, Datadog::Profiling::StackRecorder.for_testing, metric_values, labels, max_frames: 399)
      end.to raise_error(ArgumentError, "Invalid max_frames: value must be >= 400")
    end
  end

  context "when max_frames is too large" do
    it "raises an ArgumentError" do
      expect do
        sample(Thread.current, Datadog::Profiling::StackRecorder.for_testing, metric_values, labels, max_frames: 601)
      end.to raise_error(ArgumentError, "Invalid max_frames: value must be <= 600")
    end
  end

  describe "_native_ruby_native_filename" do
    it "returns the correct filename", if: PlatformHelpers.linux? do
      expect(described_class._native_ruby_native_filename).to end_with("/ruby").or(include("libruby").and(include(".so")))
    end

    it "returns the correct filename on Mac", if: PlatformHelpers.mac? do
      expect(described_class._native_ruby_native_filename).to end_with("/ruby").or(match(/libruby[^\/]+dylib$/))
    end
  end

  describe "Using static_ruby_actual_filename in static Rubies without libruby.so" do
    def resolve_native_filename(static_ruby_actual_filename)
      described_class::Testing._native_resolve_filename(static_ruby_actual_filename)
    end

    it "uses static_ruby_actual_filename when it is set" do
      expect(resolve_native_filename("/static/ruby/path")).to eq("/static/ruby/path")
    end

    context "when static_ruby_actual_filename is unset" do
      it "falls back to the raw dladdr-resolved filename for the Ruby VM" do
        expect(resolve_native_filename(nil))
          .to include("rspec").or(end_with("/ruby")).or(include("libruby"))
      end
    end

    context "on a static Ruby on Linux" do
      before do
        unless RbConfig::CONFIG["ENABLE_SHARED"] == "no" && PlatformHelpers.linux?
          skip("Test only runs on static Ruby builds on linux")
        end
      end

      it "matches the actual binary" do
        expect(described_class._native_ruby_native_filename).to eq File.readlink("/proc/self/exe")
      end
    end
  end

  describe "show_classes" do
    # Samples the current thread with module names enabled and returns the label of the frame whose
    # label ends with `suffix`. Must be called from within the method whose frame we want to inspect.
    def qualified_label_ending_with(suffix)
      sample_and_decode(Thread.current, :locations, show_classes: true).find { |frame|
        frame.label.end_with?(suffix)
      }&.label
    end

    it "qualifies a Ruby method defined in a nested module and class" do
      stub_const("OuterModule::InnerClass", Class.new do
        def nested_method
          yield
        end
      end)

      label = nil
      OuterModule::InnerClass.new.nested_method { label = qualified_label_ending_with("nested_method") }

      expect(label).to eq("OuterModule::InnerClass#nested_method")
    end

    it "qualifies a Ruby method against the module that defines it when included via a mixin" do
      stub_const("TracedMixin", Module.new do
        def mixin_method
          yield
        end
      end)
      stub_const("ClassIncludingMixin", Class.new { include TracedMixin })

      label = nil
      ClassIncludingMixin.new.mixin_method { label = qualified_label_ending_with("mixin_method") }

      # Reported against the defining module, not the including class, matching Ruby's own backtrace.
      expect(label).to eq("TracedMixin#mixin_method")
    end

    it "uses a dot separator for a class (singleton) method" do
      stub_const("ClassWithClassMethod", Class.new)
      def ClassWithClassMethod.a_class_method
        yield
      end

      label = nil
      ClassWithClassMethod.a_class_method { label = qualified_label_ending_with("a_class_method") }

      expect(label).to eq("ClassWithClassMethod.a_class_method")
    end

    it "uses a bare method name for a method on an anonymous class" do
      anonymous_class = Class.new do
        def anonymous_method
          yield
        end
      end

      label = nil
      anonymous_class.new.anonymous_method { label = qualified_label_ending_with("anonymous_method") }

      expect(label).to eq("anonymous_method")
    end

    it "uses a bare method name for a singleton method on a regular object" do
      object = Object.new
      def object.singleton_traced_method
        yield
      end

      label = nil
      object.singleton_traced_method { label = qualified_label_ending_with("singleton_traced_method") }

      expect(label).to eq("singleton_traced_method")
    end

    it "qualifies a method defined in C" do
      # #catch is used because it is reliably a C method across Ruby versions, ensure it still is:
      expect(Kernel.instance_method(:catch).source_location).to be_nil

      label = nil
      catch(:done) { label = qualified_label_ending_with("#catch") }

      expect(label).to eq("Kernel#catch")
    end
  end

  def convert_reference_stack(raw_reference_stack, module_names:)
    raw_reference_stack.map do |location|
      label =
        if module_names
          location.label.sub(/^(?:block in |block \(\d+ levels\) in )(.+)$/, '\1 (block)')
        else
          location.base_label
        end
      ProfileHelpers::Frame.new(label, location.path, location.lineno).freeze
    end
  end

  def sample_and_decode(thread, data = :locations, recorder: Datadog::Profiling::StackRecorder.for_testing, **options)
    sample(thread, recorder, metric_values, labels, **options)

    samples = samples_from_pprof(recorder.serialize!)

    expect(samples.size).to be 1
    samples.first.public_send(data)
  end
end

class DeepStackSimulator
  def self.thread_with_stack_depth(depth)
    ready_queue = Queue.new

    thread = Thread.new { DeepStackSimulator.new(target_depth: depth, ready_queue: ready_queue).deep_stack_2 }
    thread.name = "Deep stack #{depth}"
    ready_queue.pop

    thread
  end

  def initialize(target_depth:, ready_queue:)
    @target_depth = target_depth
    @ready_queue = ready_queue

    define_methods(target_depth)
  end

  # We use this weird approach to both get an exact depth, as well as have a method with a unique name for
  # each depth
  def define_methods(target_depth)
    (1..target_depth).each do |depth|
      next if respond_to?(:"deep_stack_#{depth}")

      # rubocop:disable Security/Eval
      eval(
        %(
        def deep_stack_#{depth}                               # def deep_stack_1
          if Thread.current.backtrace.size < @target_depth    #   if Thread.current.backtrace.size < @target_depth
            deep_stack_#{depth + 1}                           #     deep_stack_2
          else                                                #   else
            @ready_queue << :read_ready_pipe                  #     @ready_queue << :read_ready_pipe
            sleep                                             #     sleep
          end                                                 #   end
        end                                                   # end
      ),
        binding,
        __FILE__,
        __LINE__ - 12,
      )
      # rubocop:enable Security/Eval
    end
  end
end
# rubocop:enable Layout/LineLength

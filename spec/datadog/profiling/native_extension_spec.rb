require "datadog/profiling/spec_helper"
require "datadog/profiling/native_extension"

RSpec.describe Datadog::Profiling::NativeExtension do
  before { skip_if_profiling_not_supported }

  describe ".working?" do
    subject(:working?) { described_class.send(:working?) }

    it { is_expected.to be true }

    describe "self_test_thread_struct" do
      it "passes when Thread name method is overridden as in semantic_logger" do
        expect_in_fork do
          # Mirrors semantic_logger 5.1.0: https://github.com/DataDog/dd-trace-rb/issues/6582
          Thread.class_eval do
            undef :name if method_defined? :name
            undef :name= if method_defined? :name=

            def name
              @name ||= object_id.to_s
            end

            def name=(name)
              @name = name.to_s
            end
          end

          is_expected.to be true
        end
      end

      it "fails if the thread name we tried to set doesn't match thread_struct->name" do
        expect_in_fork do
          Thread.class_eval do
            def name=(_name)
            end
          end

          expect { working? }.to raise_error(RuntimeError, "rb_thread_t self-test failed: name does not match the assigned name")
        end
      end
    end
  end

  describe "grab_gvl_and_raise" do
    it "raises the requested exception with the passed in message" do
      expect { described_class::Testing._native_grab_gvl_and_raise_cstr_arg(::RuntimeError, "this is a test", nil, true) }
        .to raise_error(::RuntimeError) do |error|
          expect(error.message).to eq("this is a test")
          expect(error.instance_variable_get(:@telemetry_message)).to eq("this is a test")
        end
    end

    it "formats correctly with %PRIsVALUE" do
      expect {
        described_class::Testing._native_grab_gvl_and_raise_value_arg(::RuntimeError, String, true)
      }.to raise_error(::RuntimeError) do |error|
        expect(error.message).to eq(">String<")
      end
    end

    it "on printf-style, only report the fixed string for telemetry" do
      expect { described_class::Testing._native_grab_gvl_and_raise_cstr_arg(::RuntimeError, "message %s", "oops", true) }
        .to raise_error(::RuntimeError) do |error|
          expect(error.message).to eq("message oops")
          expect(error.instance_variable_get(:@telemetry_message)).to eq("message %s")
        end
    end

    context "when called without releasing the gvl" do
      it "raises a RuntimeError with appropriate error handling when called without GVL" do
        expect do
          described_class::Testing._native_grab_gvl_and_raise_cstr_arg(ZeroDivisionError, "message %s", "oops", false)
        end.to raise_error(::RuntimeError) do |error|
          expect(error.message).to include("grab_gvl_and_raise called by thread holding the global VM lock: message oops")
          expect(error.instance_variable_get(:@telemetry_message)).to include("grab_gvl_and_raise called by thread holding the global VM lock: message %s")
        end
      end
    end

    context "when raising RuntimeError" do
      subject(:raise_native_runtime_error) do
        described_class::Testing._native_grab_gvl_and_raise_cstr_arg(::RuntimeError, "runtime error test", nil, true)
      end

      it "raises a RuntimeError" do
        expect { raise_native_runtime_error }.to raise_error(::RuntimeError) do |error|
          expect(error.message).to eq("runtime error test")
          expect(error.instance_variable_get(:@telemetry_message)).to eq("runtime error test")
        end
      end
    end

    context "when raising ArgumentError" do
      subject(:raise_native_argument_error) do
        described_class::Testing._native_grab_gvl_and_raise_cstr_arg(::ArgumentError, "argument error test", nil, true)
      end

      it "raises an ArgumentError" do
        expect { raise_native_argument_error }.to raise_error(::ArgumentError) do |error|
          expect(error.message).to eq("argument error test")
          expect(error.instance_variable_get(:@telemetry_message)).to eq("argument error test")
        end
      end
    end

    context "when raising TypeError" do
      subject(:raise_native_type_error) do
        described_class::Testing._native_grab_gvl_and_raise_cstr_arg(::TypeError, "type error test", nil, true)
      end

      it "raises a TypeError" do
        expect { raise_native_type_error }.to raise_error(::TypeError) do |error|
          expect(error.message).to eq("type error test")
          expect(error.instance_variable_get(:@telemetry_message)).to eq("type error test")
        end
      end
    end
  end

  describe "raise_error" do
    it "formats correctly with %PRIsVALUE" do
      expect {
        described_class::Testing._native_raise_error_value_arg(::RuntimeError, String)
      }.to raise_error(::RuntimeError) do |error|
        expect(error.message).to eq(">String<")
      end
    end
  end

  describe "grab_gvl_and_raise_syserr" do
    it "raises an exception with the passed in message and errno" do
      expect do
        described_class::Testing._native_grab_gvl_and_raise_syserr(Errno::EINTR::Errno, "this is a test", nil, true)
      end.to raise_exception(Errno::EINTR, "#{Errno::EINTR.exception.message} - this is a test")
    end

    it "accepts printf-style string formatting" do
      expect do
        described_class::Testing._native_grab_gvl_and_raise_syserr(Errno::EINTR::Errno, "message %s", "oops", true)
      end.to raise_exception(Errno::EINTR, "#{Errno::EINTR.exception.message} - message oops")
    end

    it "keeps telemetry-safe message unformatted" do
      expect do
        described_class::Testing._native_grab_gvl_and_raise_syserr(Errno::EINTR::Errno, "message %s", "oops", true)
      end.to raise_error(Errno::EINTR) do |error|
        expect(error.message).to include("message oops")
        expect(error.instance_variable_get(:@telemetry_message)).to eq("message %s")
      end
    end

    context "when called without releasing the gvl" do
      it "raises a RuntimeError with appropriate error handling" do
        expect do
          described_class::Testing._native_grab_gvl_and_raise_syserr(Errno::EINTR::Errno, "message %s", "oops", false)
        end.to raise_error(::RuntimeError) do |error|
          expect(error.message).to include("grab_gvl_and_raise called by thread holding the global VM lock: message oops")
          expect(error.instance_variable_get(:@telemetry_message)).to include("grab_gvl_and_raise called by thread holding the global VM lock: message %s")
        end
      end
    end
  end

  describe "ddtrace_rb_ractor_main_p" do
    subject(:ddtrace_rb_ractor_main_p) { described_class::Testing._native_ddtrace_rb_ractor_main_p }

    context "when Ruby has no support for Ractors" do
      before { skip "Behavior does not apply to current Ruby version" if RubyVersion.is?(">= 3") }

      it { is_expected.to be true }
    end

    context "when Ruby has support for Ractors" do
      before { skip "Behavior does not apply to current Ruby version" if RubyVersion.is?("< 3") }

      context "on the main Ractor" do
        it { is_expected.to be true }
      end

      context "on a non-main Ractor", ractors: true do
        before do
          # @ivoanjo: When we initially added this test, our test suite kept deadlocking in CI in a later test (not on
          # this one).
          #
          # It turns out that Ruby 3.0 Ractors seem to have some bug that even running `Ractor.new { 'hello' }.take` will
          # cause a later spec to fail, usually with a (native C) stack with `gc_finalize_deferred`.
          #
          # I was able to see this even on both Linux with 3.0.3 and macOS with 3.0.4. Thus, I decided to skip this
          # spec on Ruby 3.0. We can always run it manually if we change something around this helper; and we have
          # coverage on 3.1+ anyway.
          skip "Ruby 3.0 Ractors are too buggy to run this spec" if RubyVersion.is?(">= 3", "< 3.1")
        end

        subject(:ddtrace_rb_ractor_main_p) do
          Ractor.new do
            Datadog::Profiling::NativeExtension::Testing._native_ddtrace_rb_ractor_main_p
          end.yield_self { |r| RubyVersion.is?("< 4") ? r.take : r.value }
        end

        it { is_expected.to be false }
      end
    end
  end

  describe "is_current_thread_in_main_ractor_and_holding_the_gvl" do
    subject(:is_current_thread_in_main_ractor_and_holding_the_gvl) do
      Datadog::Profiling::NativeExtension::Testing._native_is_current_thread_in_main_ractor_and_holding_the_gvl
    end

    context "when current thread is holding the global VM lock" do
      it { is_expected.to be true }
    end

    context "when current thread is not holding the global VM lock" do
      subject(:is_current_thread_in_main_ractor_and_holding_the_gvl) do
        Datadog::Profiling::NativeExtension::Testing._native_release_gvl_and_call_is_current_thread_in_main_ractor_and_holding_the_gvl
      end

      it { is_expected.to be false }
    end

    describe "correctness", :memcheck_valgrind_skip do
      let(:ready_queue) { Queue.new }
      let(:background_thread) do
        Thread.new do
          Datadog::Profiling::NativeExtension::Testing._native_install_holding_the_gvl_signal_handler
          ready_queue << true
          i = 0
          loop { (i = (i + 1) % 2) }
        end
      end

      after do
        background_thread.kill
        background_thread.join
      end

      # ruby_thread_has_gvl_p() can return true even when the thread is not holding the global VM lock. See the comments
      # on is_current_thread_in_main_ractor_and_holding_the_gvl() for more details. Here we test that our function is accurate in the same
      # situation.
      #
      # Here's how this works:
      # * background_thread installs a signal handler that will call both ruby_thread_has_gvl_p() and
      #   is_current_thread_in_main_ractor_and_holding_the_gvl() and return their results
      # * the main testing thread waits until the background thread is executing the dummy infinite loop and then
      #   triggers the signal. Because the main testing thread keeps holding the GVL while it sends the signal to
      #   the background thread, we are guaranteed that the background thread does not have the GVL.
      #
      # @ivoanjo: It's a bit weird but I wanted test coverage for this. Improvements welcome ;)
      it "returns accurate results when compared to ruby_thread_has_gvl_p" do
        background_thread
        ready_queue.pop

        result = Datadog::Profiling::NativeExtension::Testing
          ._native_trigger_holding_the_gvl_signal_handler_on(background_thread)
        expect(result).to eq(ruby_thread_has_gvl_p: true, is_current_thread_in_main_ractor_and_holding_the_gvl: false)
      end
    end
  end

  describe "main_ractor_gvl_owner" do
    before { skip "Behavior does not apply to current Ruby version" if RubyVersion.is?("< 3.2") }

    # The CpuAndWallTimeWorker calls `pthread_kill` on every valid owner, and doing that with an unset id crashes the VM
    it "does not report a valid owner when the native thread id is not set yet" do
      expect(described_class::Testing._native_main_ractor_gvl_owner_valid_when_thread_id_unset).to be false
    end
  end

  describe "enforce_success" do
    context "when there is no error" do
      it "does nothing" do
        expect { described_class::Testing._native_enforce_success(0, true) }.to_not raise_error
      end
    end

    context "when there is an error" do
      let(:have_gvl) { true }

      it "raises an exception with the passed in errno" do
        expect { described_class::Testing._native_enforce_success(Errno::EINTR::Errno, have_gvl) }
          .to raise_exception(Errno::EINTR, /#{Errno::EINTR.exception.message}.+profiling\.c/)
      end

      context "when called without the gvl" do
        let(:have_gvl) { false }
        it "raises an exception with the passed in errno" do
          expect { described_class::Testing._native_enforce_success(Errno::EINTR::Errno, have_gvl) }
            .to raise_exception(Errno::EINTR, /#{Errno::EINTR.exception.message}.+profiling\.c/)
        end
      end
    end
  end

  # `safe_object_info` is a helper used only for debugging, but we can't use it on every Ruby so we have a quick check
  # here that we don't "oops" this, even though it's only for testing
  describe "safe_object_info" do
    let(:object_to_inspect) { "Hey, I'm a string!" }

    subject(:safe_object_info) { described_class::Testing._native_safe_object_info(object_to_inspect) }

    # Yes, 3.4 dropped it and it came back in 4.0, you're reading right ;)
    let(:has_object_info) { RubyVersion.is?("< 2.6") || RubyVersion.is?(">= 3.3", "< 3.4") || RubyVersion.is?(">= 4") }

    context "on a Ruby with rb_obj_info" do
      before { skip "Behavior does not apply to current Ruby version" if has_object_info }

      it "returns a string with information about the object" do
        expect(safe_object_info).to include("T_STRING")
      end
    end

    context "on a Ruby without rb_obj_info" do
      before { skip "Behavior does not apply to current Ruby version" unless has_object_info }

      it "returns a placeholder string and does not otherwise fail" do
        expect(safe_object_info).to eq "(No rb_obj_info for current Ruby)"
      end
    end
  end
end

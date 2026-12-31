# frozen_string_literal: true

module Datadog
  module DI
    class MethodHook < Module
      # The monotonic start and end times of the original method in a call
      # of a method that has several method probes. Every probe of the call
      # reads its duration from the timing, so the durations exclude the
      # processing of the probes.
      #
      # @api private
      class Timing
        # The monotonic time before the original method ran, or nil before
        # it runs.
        # @return [Float, nil]
        attr_reader :start_time

        # The monotonic time after the original method returned or raised,
        # or nil before it finishes.
        # @return [Float, nil]
        attr_reader :end_time

        # Runs the original method and records the monotonic time before
        # and after it, also when the method raises.
        #
        # Runs with the re-entrancy guard released, so it calls no method
        # that a customer method probe can target.
        #
        # @yield invokes the original method
        # @return [Object] the value of the block
        def measure
          # Core::Utils::Time.get_time is not used because the customer can
          # override its time provider, and DI may not invoke customer code.
          @start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          yield
        ensure
          @end_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        # Returns the duration of the original method in seconds, or nil
        # when the original method did not finish.
        #
        # @return [Float, nil]
        def duration
          started_at = start_time
          finished_at = end_time
          finished_at - started_at if started_at && finished_at
        end
      end
    end
  end
end

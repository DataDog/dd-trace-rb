# frozen_string_literal: true

module Datadog
  module Profiling
    # Profiling entry point, which coordinates the worker and scheduler threads
    class Profiler
      include Datadog::Core::Utils::Forking

      private

      attr_reader :worker #: Datadog::Profiling::Collectors::CpuAndWallTimeWorker
      attr_reader :scheduler #: Datadog::Profiling::Scheduler

      public

      # @rbs worker: Datadog::Profiling::Collectors::CpuAndWallTimeWorker
      # @rbs scheduler: Datadog::Profiling::Scheduler
      # @rbs return: void
      def initialize(worker:, scheduler:)
        @worker = worker
        @scheduler = scheduler
      end

      #: () -> void
      def start
        after_fork! do
          worker.reset_after_fork
          scheduler.reset_after_fork
        end

        worker.start(
          on_failure_proc: ->(log_failure: true, failed_component: :worker) do
            # @type var log_failure: bool
            # @type var failed_component: Symbol
            component_failed(failed_component, log_failure: log_failure)
          end,
        )
        scheduler.start(on_failure_proc: proc { component_failed(:scheduler) })
      end

      # @rbs report_last_profile: bool
      # @rbs return: void
      def shutdown!(report_last_profile: true)
        Datadog.logger.debug("Shutting down profiler")

        stop_worker
        scheduler.disable_reporting unless report_last_profile
        stop_scheduler
      end

      # @rbs timeout_seconds: Integer
      # @rbs return: Exception?
      def wait_for_start_or_failure(timeout_seconds:)
        worker.wait_for_start_or_failure(timeout_seconds: timeout_seconds)
      end

      private

      #: () -> void
      def stop_worker
        worker.stop
      end

      #: () -> void
      def stop_scheduler
        scheduler.enabled = false
        scheduler.stop(true)
      end

      # @rbs failed_component: :worker | :miteruby_consumer | :scheduler | ::Symbol
      # @rbs log_failure: bool
      # @rbs return: void
      def component_failed(failed_component, log_failure: true)
        if log_failure
          Datadog.logger.warn(
            "Detected issue with profiler (#{failed_component} component), stopping profiling. " \
            "See previous log messages for details.",
          )
          Datadog::Core::Telemetry::Logger
            .error("Detected issue with profiler (#{failed_component} component), stopping profiling")
        end

        if failed_component == :worker
          scheduler.disable_reporting
          stop_scheduler
        elsif failed_component == :miteruby_consumer
          # The worker keeps sampling without its consumer, so it needs stopping too. Samples consumed before the
          # failure are still valid, so the scheduler reports them on its way out.
          stop_worker
          stop_scheduler
        elsif failed_component == :scheduler
          stop_worker
        else
          raise ArgumentError, "Unexpected failed_component: #{failed_component.inspect}"
        end
      end
    end
  end
end

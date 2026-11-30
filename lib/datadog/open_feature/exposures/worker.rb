# frozen_string_literal: true

require_relative "../../core/utils/time"
require_relative "../../core/workers/queue"
require_relative "../../core/workers/polling"

require_relative "buffer"
require_relative "batch_builder"

module Datadog
  module OpenFeature
    module Exposures
      # This class is responsible for sending exposures to the Agent
      class Worker
        include Core::Workers::Queue
        include Core::Workers::Polling

        # Let the five-second agentless request timeout close sockets before forced termination.
        GRACEFUL_SHUTDOWN_TIMEOUT_SECONDS = 6
        GRACEFUL_SHUTDOWN_EXTRA_SECONDS = 5

        DEFAULT_FLUSH_INTERVAL_SECONDS = 30
        DEFAULT_BUFFER_LIMIT = Buffer::DEFAULT_LIMIT

        def initialize(
          settings:,
          transport:,
          telemetry:,
          logger:,
          flush_interval_seconds: DEFAULT_FLUSH_INTERVAL_SECONDS,
          buffer_limit: DEFAULT_BUFFER_LIMIT
        )
          @logger = logger
          @transport = transport
          @telemetry = telemetry
          @batch_builder = BatchBuilder.new(settings)
          @buffer_limit = buffer_limit
          @lifecycle_mutex = Mutex.new
          @stop_requested = false
          @poller_wake_pending = false

          self.buffer = Buffer.new(buffer_limit)
          self.fork_policy = Core::Workers::Async::Thread::FORK_POLICY_RESTART
          self.loop_base_interval = flush_interval_seconds
          self.enabled = true
        end

        def start
          return if !enabled? || running?

          perform
        end

        def stop(force_stop = false, timeout = Core::Workers::Polling::DEFAULT_SHUTDOWN_TIMEOUT)
          buffer.close if running?

          super
        end

        def enqueue(event)
          return false unless enabled?
          return enqueue_and_start(event) if forked? || !running?

          push_event(event)
        end

        def dequeue
          [buffer.pop, buffer.dropped_count]
        end

        def perform(*args)
          events, dropped = args
          send_events(Array(events), dropped.to_i)
        end

        def graceful_shutdown
          @lifecycle_mutex.synchronize do
            @stop_requested = true
            buffer.close
          end
          wait_time = if @transport.is_a?(Transport::HTTP)
            loop_base_interval + GRACEFUL_SHUTDOWN_EXTRA_SECONDS
          else
            GRACEFUL_SHUTDOWN_TIMEOUT_SECONDS
          end
          @logger.debug do
            "Feature Flags: exposure worker stopping; queued=#{buffer.length}, " \
              "upload_in_progress=#{!!in_iteration?}, wait_budget=#{wait_time}s"
          end
          stopped = stop(true, wait_time)
          log_shutdown_outcome(wait_time)
          @logger.debug("Feature Flags: exposure worker stopped") unless running?
          stopped
        ensure
          self.enabled = false
        end

        def work_pending?
          !buffer.empty?
        end

        def loop_wait_time
          return super unless @poller_wake_pending

          @poller_wake_pending = false
          0
        end

        protected

        def after_fork
          self.buffer = Buffer.new(@buffer_limit)
        end

        private

        # Holds the lifecycle lock across the fork restart and push so a concurrent
        # shutdown either drains this event or rejects it before a worker starts.
        def enqueue_and_start(event)
          @lifecycle_mutex.synchronize do
            return false if @stop_requested

            restarting = forked?
            start if restarting
            return false unless push_event(event)

            restarting ? wake_poller : start
            true
          end
        end

        def push_event(event)
          return true if buffer.push(event)

          @logger.debug { "Feature Flags: exposure not queued: buffer closed" }
          false
        end

        # The restarted poller may already be waiting on an empty buffer. Setting the
        # flag under the loop mutex covers a poller that checked for work but has not
        # started waiting yet.
        def wake_poller
          mutex.synchronize do
            @poller_wake_pending = true
            shutdown.signal
          end
        end

        def send_events(events, dropped)
          return if events.empty?

          if dropped.positive?
            @logger.debug do
              "Feature Flags: dropped #{dropped} older queued exposure event(s) because the exposure buffer was full"
            end
          end

          payload = @batch_builder.payload_for(events)
          @logger.debug { "Feature Flags: flushing #{events.size} exposure event(s) to Datadog" }
          response = @transport.send_exposures(payload)

          if response&.ok?
            @logger.debug { "Feature Flags: sent #{events.size} exposure event(s) to Datadog" }
          else
            @logger.debug do
              "Feature Flags: exposure upload response was not OK; dropping #{events.size} exposure event(s) " \
                "without retry: #{response.inspect}"
            end
          end

          response
        rescue => e
          @logger.debug do
            "Feature Flags: failed to flush exposure events; dropping #{events.size} exposure event(s) " \
              "without retry: #{e.class}: #{e.message}"
          end
          @telemetry.report(e, description: "OpenFeature: Failed to flush resolution details events")

          nil
        end

        def log_shutdown_outcome(wait_time)
          @logger.debug do
            queued = buffer.length
            evicted = buffer.pending_dropped_count
            uploading = !!in_iteration?
            remaining = queued.positive? ? "; #{queued} queued exposure event(s) will not be sent" : "; no queued exposure events remain"
            remaining += "; #{evicted} exposure event(s) evicted from the full buffer were not sent" if evicted.positive?
            outcome = uploading ? "; the in-flight upload may still report sent or dropping during shutdown; if forcibly terminated, its outcome will not be reported" : ""
            "Feature Flags: exposure shutdown wait finished; queued=#{queued}, " \
              "upload_in_progress=#{uploading}, wait_budget=#{wait_time}s#{remaining}#{outcome}"
          end
        end
      end
    end
  end
end

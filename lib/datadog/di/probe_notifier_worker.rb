# frozen_string_literal: true

require_relative "../core/semaphore"
require_relative "fatal_exceptions"
require_relative "guardrails_telemetry"
require_relative "snapshot_event"

module Datadog
  module DI
    # Background worker thread for sending probe statuses and snapshots
    # to the backend (via the agent), and for submitting metric probe
    # points to DogStatsD.
    #
    # The loop inside the worker rescues all exceptions to prevent termination
    # due to unhandled exceptions raised by any downstream code.
    # This includes communication and protocol errors when sending the
    # events to the agent.
    #
    # The worker groups the data to send into batches. The goal is to perform
    # no more than one network operation per event type per second, except
    # on shutdown, when pending submissions are sent immediately.
    # There is also a limit on the length of the sending queue to prevent
    # it from growing without bounds if upstream code generates an enormous
    # number of events for some reason.
    #
    # Wake-up events are used (via ConditionVariable) to keep the thread
    # asleep if there is no work to be done.
    #
    # @api private
    class ProbeNotifierWorker
      # Initializes the background worker.
      #
      # @param settings [Datadog::Core::Configuration::Settings] tracer settings
      # @param logger [DI::Logger] logger for worker diagnostics
      # @param agent_settings [Datadog::Core::Configuration::AgentSettings] agent connection settings for the transports
      # @param probe_repository [ProbeRepository] Repository for looking up probes.
      #   Used for handling serialization errors (disabling affected probes).
      # @param probe_notification_builder [ProbeNotificationBuilder] Builder for
      #   creating status notifications. Used for reporting ERROR status.
      # @param telemetry [Datadog::Core::Telemetry::Component, nil] component worker errors are reported through
      # @param guardrails_telemetry [GuardrailsTelemetry] emitter for the canonical
      #   guardrails drop metric at the queue-full admission drop
      # @param metric_emitter [MetricEmitter, nil] emitter whose pending metric
      #   probe points the worker submits, or nil when unavailable
      def initialize(settings, logger, agent_settings:,
        probe_repository:, probe_notification_builder:, guardrails_telemetry:, metric_emitter: nil, telemetry: nil)
        @settings = settings
        @telemetry = telemetry
        @guardrails_telemetry = guardrails_telemetry
        @metric_emitter = metric_emitter
        @status_queue = []
        @snapshot_queue = []
        @agent_settings = agent_settings
        @logger = logger
        @lock = Mutex.new
        @wake = Core::Semaphore.new
        @io_in_progress = false
        @sleep_remaining = nil
        @wake_scheduled = false
        @thread = nil
        @status_transport = nil
        @snapshot_transport = nil
        @pid = nil
        @flush = 0
        @probe_repository = probe_repository
        @probe_notification_builder = probe_notification_builder
        # The worker thread reads these options on every send cycle. Option
        # reads resolve lazily by inserting into the settings' options hash,
        # and Ruby raises "can't add a new key into hash during iteration"
        # when that insert races a concurrent iteration of the same hash (for
        # example a Datadog configuration reset). Resolving here moves the
        # inserts onto the constructing thread; reads on the worker thread
        # stay pure hash lookups. Components are rebuilt on reconfiguration,
        # so the resolved options track configuration changes.
        settings.dynamic_instrumentation.internal.min_send_interval
        settings.dynamic_instrumentation.internal.propagate_all_exceptions
        settings.dynamic_instrumentation.internal.snapshot_queue_capacity
      end

      attr_reader :settings
      attr_reader :logger
      attr_reader :telemetry
      # The guardrails metric emitter.
      # @return [GuardrailsTelemetry]
      attr_reader :guardrails_telemetry
      attr_reader :probe_repository
      attr_reader :probe_notification_builder
      # The emitter whose pending metric probe points the worker submits.
      # @return [MetricEmitter, nil]
      attr_reader :metric_emitter

      # Starts the background worker thread.
      #
      # The thread batches and sends probe statuses and snapshots to the agent,
      # and submits the metric emitter's pending points.
      # If the process forks, the thread is automatically restarted in the child.
      #
      # @return [void]
      def start
        return if @thread && @pid == Process.pid
        @stop_requested = false
        logger.trace { "di: starting probe notifier: pid #{$$}" }
        @thread = Thread.new do
          # Every call on this thread is DI-internal, so the thread enters the
          # re-entrancy guard for its lifetime, and customer probes on methods
          # that the sends call (e.g. Hash#each in the metric submission)
          # reach the original method. A probe hit here would queue a point
          # or a snapshot whose send calls the method again.
          with_reentrancy_guard do
            loop do
              stopping = @stop_requested

              # Skip the cooldown wait when a flush was requested or the
              # worker is stopping, so queued events are sent immediately.
              # `stopping` is sampled at the top of the loop so a stop
              # requested mid-send still finishes the send and drains
              # below; `@stop_requested` is re-read right before the wait
              # so a stop requested while awake skips the sleep entirely.
              if !stopping && @lock.synchronize { @flush } == 0
                sleep_remaining = @lock.synchronize do
                  if @sleep_remaining&.positive?
                    # Recalculate how much sleep time is remaining, then sleep that long.
                    set_sleep_remaining
                  else
                    0
                  end
                end

                if sleep_remaining > 0
                  # Do not need to update @wake_scheduled here because
                  # wake-up is already scheduled for the earliest possible time.
                  wake.wait(sleep_remaining) unless @stop_requested
                  next
                end
              end

              begin
                more = maybe_send
              rescue Exception => exc # standard:disable Lint/RescueException
                Datadog::DI.reraise_if_fatal(exc)
                raise if settings.dynamic_instrumentation.internal.propagate_all_exceptions

                logger.debug { "di: error in probe notifier worker: #{exc.class}: #{exc.message} (at #{exc.backtrace&.first})" }
                telemetry&.report(exc, description: "Error in probe notifier worker")
              end
              # A nil `more` marks an internal failure (a lock error inside
              # maybe_send, or an exception in the loop-level rescue), not an
              # empty queue: treat it as work remaining so a stopping worker
              # keeps draining instead of breaking with queued events.
              more = true if more.nil?
              break if stopping && !more

              @lock.synchronize do
                @wake_scheduled = more
              end
              wake.wait(more ? min_send_interval : nil) unless @stop_requested
            end
          end
        end
        @pid = Process.pid
      end

      # Stops the background thread.
      #
      # Requests the worker to send pending submissions before the thread exits.
      # Attempts a graceful stop with the specified timeout, then falls back
      # to killing the thread using Thread#kill.
      def stop(timeout = 1)
        @stop_requested = true
        logger.trace { "di: stopping probe notifier: pid #{$$}" }
        wake.signal
        if thread
          unless thread.join(timeout)
            pending = @lock.synchronize { status_queue.length + snapshot_queue.length }
            logger.debug do
              "di: probe notifier worker did not stop within #{timeout}s; killing the thread " \
                "and dropping #{pending} queued event(s)"
            end
            thread.kill
          end
          @thread = nil
        end
      end

      # Waits for background thread to send pending notifications.
      #
      # This method waits for the notification queue to become empty
      # rather than for a particular set of notifications to be sent out,
      # therefore, it should only be called when there is no parallel
      # activity (in another thread) that causes more notifications
      # to be generated.
      #
      # This method is used by the test suite to wait until notifications have
      # been sent out, and could be used for graceful stopping of the
      # worker thread. It also waits until the worker has submitted the
      # metric emitter's pending points.
      def flush
        @lock.synchronize do
          @flush += 1
        end
        begin
          loop do
            unless @thread&.alive?
              return
            end

            io_in_progress, queues_empty = @lock.synchronize do
              [io_in_progress?, status_queue.empty? && snapshot_queue.empty? && !metric_emitter&.pending?]
            end

            if io_in_progress
              # If we just call Thread.pass we could be in a busy loop -
              # add a sleep.
              sleep 0.25
              next
            elsif queues_empty
              break
            else
              wake.signal
              sleep 0.25
              next
            end
          end
        ensure
          @lock.synchronize do
            @flush -= 1
          end
        end
      end

      # Schedules the submission of the metric emitter's pending points,
      # with the minimum send interval that {#add_status} and
      # {#add_snapshot} apply to their sends.
      #
      # @return [void]
      def schedule_metric_flush
        return unless metric_emitter

        with_reentrancy_guard { wake_for_send }
        nil
      end

      private

      attr_reader :wake
      attr_reader :thread
      attr_reader :agent_settings

      # Runs the block with the DI re-entrancy guard held.
      #
      # Scheduling a send reads DI configuration and writes debug and trace
      # logs, which can call stdlib methods (e.g. Set#include? via the
      # configuration layer's supported-configuration lookup). If a customer
      # has a method probe on such a method, firing it here would re-enter
      # the worker through a probe callback and deadlock on @lock (recursive
      # locking). Holding the guard lets those DI-internal calls reach the
      # original method without firing the probe. The prior state is
      # restored afterwards, so a caller that already holds the guard (e.g.
      # run_method_probe post-processing calling add_snapshot) is not
      # cleared early.
      #
      # @return [Object] the block's value
      def with_reentrancy_guard
        was_in_probe = Datadog::DI.in_probe?
        Datadog::DI.enter_probe unless was_in_probe
        begin
          yield
        ensure
          Datadog::DI.leave_probe unless was_in_probe
        end
      end

      # Wakes the worker thread at once when the minimum send interval has
      # elapsed since the last send, and starts the thread again when the
      # process forked since the thread started.
      #
      # @return [void]
      def wake_for_send
        @lock.synchronize do
          unless @wake_scheduled
            @wake_scheduled = true
            set_sleep_remaining
            wake.signal
          end
        end

        start
        nil
      end

      # Convenience method to keep line length reasonable in the rest of the file.
      def min_send_interval
        settings.dynamic_instrumentation.internal.min_send_interval
      end

      # This method should be called while @lock is held.
      def io_in_progress?
        @io_in_progress
      end

      attr_reader :last_sent

      # Builds and memoizes the diagnostics transport for status events.
      #
      # @return [DI::Transport::Diagnostics::Transport]
      def status_transport
        @status_transport ||= DI::Transport::HTTP.diagnostics(agent_settings: agent_settings, logger: logger)
      end

      def do_send_status(batch)
        status_transport.send_diagnostics(batch)
      end

      # Builds and memoizes the snapshot input transport.
      #
      # @return [DI::Transport::Input::Transport]
      def snapshot_transport
        @snapshot_transport ||= DI::Transport::HTTP.input(agent_settings: agent_settings, logger: logger,
          telemetry: telemetry, guardrails_telemetry: guardrails_telemetry)
      end

      # Sends a batch of snapshot payloads to the agent.
      #
      # The transport serializes each snapshot individually and reports
      # serialization failures via callback. This allows healthy probes
      # to continue working even when one probe produces un-serializable data.
      #
      # @param batch [Array<SnapshotEvent>] the snapshot events queued for sending
      def do_send_snapshot(batch)
        # Steep types method(:) as ::Method, which it cannot relate to the
        # proc type the parameter declares, though the call works.
        snapshot_transport.send_input(batch, tags,
          on_serialization_error: method(:handle_serialization_error)) # steep:ignore ArgumentTypeMismatch
      end

      # Handles serialization errors reported by the transport.
      #
      # Disables the affected probe and sends ERROR status to the backend.
      # Called by transport when a snapshot fails to serialize.
      #
      # @param probe_id [String] ID of the probe that produced bad data
      # @param exception [Exception] The serialization exception
      def handle_serialization_error(probe_id, exception)
        # Only installed probes produce snapshots, so a serialization
        # error can only come from an installed probe.
        probe = probe_repository.find_installed(probe_id)
        return unless probe

        logger.debug { "di: disabling probe #{probe_id} due to serialization error: #{exception.class}: #{exception}" }

        probe.disable!

        payload = probe_notification_builder.build_status(
          probe,
          message: "Probe #{probe.id} disabled: snapshot JSON encoding failed (#{exception.class}: #{exception})",
          status: "ERROR",
          exception: exception,
        )
        add_status(payload, probe: probe)
      end

      def tags
        # DEV: The tags could be cached but they need to be recreated
        # when process forks (since the child receives new runtime IDs).
        Core::TagBuilder.tags(settings).merge(
          "debugger_version" => Core::Environment::Identity.gem_datadog_version,
        )
      end

      [
        [:status, "probe status"],
        [:snapshot, "snapshot"],
      ].each do |(event_type, event_name)|
        attr_reader "#{event_type}_queue"

        # Adds a status or a snapshot to the queue to be sent to the agent
        # at the next opportunity.
        #
        # If the queue is too large, the event will not be added.
        #
        # Signals the background thread to wake up (and do the sending)
        # if it has been more than 1 second since the last send of the same
        # event type.
        #
        # @param event [Hash] the status or snapshot payload to enqueue
        # @param probe [Probe, nil] the probe the payload belongs to, for status log
        #   attribution, the queue-full drop event type, and the queued
        #   snapshot event's guardrails event type
        # @return [void]
        define_method("add_#{event_type}") do |event, probe: nil|
          # Steep cannot type the receiver inside this define_method block,
          # so the attr_reader, private method, and instance variable reads
          # below wrongly report NoMethod and FallbackAny diagnostics; each
          # occurrence is marked.
          with_reentrancy_guard do # steep:ignore NoMethod
            @lock.synchronize do # steep:ignore FallbackAny
              queue = send("#{event_type}_queue") # steep:ignore NoMethod
              guardrails_event_type = if event_type == :snapshot
                probe ? GuardrailsTelemetry.probe_event_type_tag(probe) : GuardrailsTelemetry::EVENT_TYPE_SNAPSHOT # steep:ignore FallbackAny
              end
              if queue.length > settings.dynamic_instrumentation.internal.snapshot_queue_capacity # steep:ignore NoMethod
                if event_type == :status && probe
                  status = event.dig(:debugger, :diagnostics, :status)
                  logger.debug do # steep:ignore NoMethod
                    "di: dropping status for #{probe.type} probe at #{probe.location}" \
                      " (#{probe.id}): #{status} because queue is full" \
                      " (#{GuardrailsTelemetry::Reason::QUEUE_FULL})"
                  end
                else
                  logger.debug do # steep:ignore NoMethod
                    # steep:ignore:start
                    "di: #{self.class.name}: dropping #{event_type} event because queue is full" \
                      " (#{GuardrailsTelemetry::Reason::QUEUE_FULL})"
                    # steep:ignore:end
                  end
                end
                if event_type == :snapshot
                  guardrails_telemetry.dropped( # steep:ignore NoMethod
                    reason: GuardrailsTelemetry::Reason::QUEUE_FULL,
                    event_type: guardrails_event_type,
                  )
                end
              else
                if event_type == :status && probe
                  status = event.dig(:debugger, :diagnostics, :status)
                  logger.trace { "di: queueing status for #{probe.type} probe at #{probe.location} (#{probe.id}): #{status}" } # steep:ignore NoMethod
                else
                  logger.trace { "di: #{self.class.name}: queueing #{event_type} event" } # steep:ignore NoMethod
                end
                queue << if event_type == :snapshot
                  SnapshotEvent.new(payload: event, event_type: guardrails_event_type) # steep:ignore ArgumentTypeMismatch
                else
                  event
                end
              end
            end

            wake_for_send # steep:ignore NoMethod
          end
        end

        public "add_#{event_type}"

        # Sends pending probe statuses or snapshots.
        #
        # This method should ideally only be called when there are actually
        # events to send, but it can be called when there is nothing to do.
        # Currently we only have one wake-up signaling object and two
        # types of events. Therefore on most wake-ups we expect to only
        # send one type of events.
        define_method("maybe_send_#{event_type}") do
          # Steep cannot type the receiver inside this define_method block,
          # so the logger, Kernel, local, and instance variable reads below
          # wrongly report NoMethod, UnknownInstanceVariable, and FallbackAny
          # diagnostics; each occurrence is marked.
          batch = nil
          @lock.synchronize do # steep:ignore FallbackAny
            batch = instance_variable_get("@#{event_type}_queue") # steep:ignore NoMethod
            instance_variable_set("@#{event_type}_queue", []) # steep:ignore NoMethod
            @io_in_progress = batch.any? # steep:ignore NoMethod, UnknownInstanceVariable
          end
          logger.trace { "di: #{self.class.name}: checking #{event_type} queue - #{batch.length} entries" } # steep:ignore NoMethod
          if batch.any? # steep:ignore NoMethod
            begin
              logger.trace { "di: sending #{batch.length} #{event_type} event(s) to agent" } # steep:ignore NoMethod
              send("do_send_#{event_type}", batch) # steep:ignore NoMethod
              time = Core::Utils::Time.get_time
              @lock.synchronize do # steep:ignore FallbackAny
                @last_sent = time # steep:ignore UnknownInstanceVariable
              end
            rescue Exception => exc # standard:disable Lint/RescueException
              Datadog::DI.reraise_if_fatal(exc)
              raise if settings.dynamic_instrumentation.internal.propagate_all_exceptions # steep:ignore NoMethod
              logger.debug { "di: failed to send #{event_name}: #{exc.class}: #{exc.message} (at #{exc.backtrace&.first})" } # steep:ignore NoMethod
              telemetry&.report(exc, description: "Error sending #{event_type}") # steep:ignore NoMethod
            end
          end
          batch.any? # steep:ignore NoMethod
        rescue ThreadError => exc
          # Normally the queue should only be consumed in this method,
          # however if anyone consumes it elsewhere we don't want to block
          # while consuming it here. Rescue ThreadError and return.
          logger.debug { "di: unexpected #{event_name} queue underflow - consumed elsewhere?" } # steep:ignore NoMethod
          telemetry&.report(exc, description: "Unexpected #{event_name} queue underflow") # steep:ignore NoMethod
        ensure
          @lock.synchronize do # steep:ignore FallbackAny
            @io_in_progress = false # steep:ignore UnknownInstanceVariable
          end
        end
      end

      # Determine how much longer the worker thread should sleep
      # so as not to send in less than min send interval since the last send.
      # Important: this method must be called when @lock is held.
      #
      # Returns the time remaining to sleep.
      def set_sleep_remaining
        now = Core::Utils::Time.get_time
        @sleep_remaining = if last_sent
          [last_sent + min_send_interval - now, 0].max
        else
          0
        end
      end

      def maybe_send
        rv = maybe_send_status
        rv = maybe_send_snapshot || rv
        maybe_send_metrics || rv
      end

      # Submits the metric emitter's pending points. A flush that submitted
      # points counts as a send for the minimum send interval.
      #
      # The I/O flag is set before the emitter takes its pending points.
      # #flush reads the flag and the emitter's pending state under @lock,
      # so it observes either the pending points or the submission in
      # progress.
      #
      # @return [Boolean] true when the flush submitted points
      def maybe_send_metrics
        emitter = metric_emitter
        return false unless emitter

        @lock.synchronize do
          @io_in_progress = true
        end
        begin
          submitted = emitter.flush
          if submitted
            time = Core::Utils::Time.get_time
            @lock.synchronize do
              @last_sent = time
            end
          end
          submitted
        ensure
          @lock.synchronize do
            @io_in_progress = false
          end
        end
      end
    end
  end
end

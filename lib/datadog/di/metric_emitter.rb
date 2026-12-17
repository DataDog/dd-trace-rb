# frozen_string_literal: true

require_relative "../core/metrics/dogstatsd"
require_relative "../core/utils/time"
require_relative "error"
require_relative "fatal_exceptions"

module Datadog
  module DI
    # In-memory store of metric probe points that submits the points to a
    # DogStatsD client.
    #
    # {#record} stores points in memory and {#flush} submits them, so that
    # the socket writes of metric probes take place on the thread that
    # calls {#flush}.
    #
    # @api private
    class MetricEmitter
      # Prefix of every metric name that the emitter submits. Live Debugger
      # queries metric probe values by the prefixed name.
      NAMESPACE = "dynamic.instrumentation.metric.probe"

      # Maximum number of HISTOGRAM and DISTRIBUTION samples that the
      # emitter keeps per probe between flushes. The emitter submits the
      # kept samples without a sample rate that accounts for the dropped
      # samples.
      MAX_PENDING_SAMPLES = 1024

      # Reason that {#unavailable_reason} returns, stating the dogstatsd-ruby
      # versions that {Core::Metrics::Dogstatsd.supported?} accepts.
      DEPENDENCY_REQUIRED_REASON = "dogstatsd-ruby >= 3.3.0 (excluding 5.0.x, 5.1.x, 5.2.x) is required; " \
        "install or upgrade the gem in the application"

      # Creates an emitter and logs whether metric probes are available.
      #
      # @param logger [DI::Logger] logger for emitter diagnostics
      # @param telemetry [Core::Telemetry::Component, nil] component that
      #   flush errors are reported through
      # @param statsd [Datadog::Statsd, nil] the DogStatsD client to submit
      #   through, or nil when dogstatsd-ruby is missing or incompatible
      # @return [MetricEmitter]
      def initialize(logger, telemetry:, statsd:)
        @logger = logger
        @statsd = statsd
        @telemetry = telemetry
        @closed = false
        @last_emitted_at = nil
        @lock = Mutex.new
        @pending_values = {}.compare_by_identity
        @pending_samples = {}.compare_by_identity
        @dropped_samples = {}.compare_by_identity
        @pending_pid = Process.pid

        if statsd
          logger.debug { "di: metric probe emitter using dogstatsd-ruby #{Core::Metrics::Dogstatsd.installed_version}" }
        else
          logger.debug { "di: metric probes are unavailable: #{unavailable_reason}" }
        end
      end

      # The logger for emitter diagnostics.
      #
      # @return [DI::Logger]
      attr_reader :logger

      # The telemetry component that flush errors are reported through.
      #
      # @return [Core::Telemetry::Component, nil]
      attr_reader :telemetry

      # The DogStatsD client that the emitter submits through, or nil when
      # dogstatsd-ruby is missing or incompatible.
      #
      # @return [Datadog::Statsd, nil]
      attr_reader :statsd

      # The wall-clock time of the last flush that submitted at least one
      # point, or nil before the first such flush.
      #
      # @return [Time, nil]
      attr_reader :last_emitted_at

      # Reports whether the emitter has a client to submit through.
      #
      # @return [Boolean]
      def available?
        !statsd.nil?
      end

      # Returns the reason that metric probes are unavailable, or nil when
      # the emitter is available.
      #
      # @return [String, nil]
      def unavailable_reason
        DEPENDENCY_REQUIRED_REASON unless available?
      end

      # Reports whether {#close} has run.
      #
      # @return [Boolean]
      def closed?
        @closed
      end

      # Reports whether the emitter has unflushed points that this process
      # recorded.
      #
      # @return [Boolean]
      def pending?
        lock.synchronize do
          discard_inherited_entries
          !pending_values.empty? || !pending_samples.empty?
        end
      end

      # Adds a value to the probe's pending point. The emitter sums COUNT
      # values, keeps the last GAUGE value, and keeps up to
      # {MAX_PENDING_SAMPLES} HISTOGRAM and DISTRIBUTION samples per probe.
      #
      # The agent aggregates COUNT points by summing them and GAUGE points
      # by keeping the last one, so the emitter applies the same
      # aggregation before submission.
      #
      # @param probe [Probe] the metric probe that executed
      # @param value [Integer, Float] the metric value
      # @return [Boolean] true when the emitter accepted the value; false
      #   when the emitter is closed or unavailable, or the sample cap
      #   dropped the value
      # @raise [Error::InternalError] when the probe has an unknown metric kind
      def record(probe, value)
        return false unless available?

        lock.synchronize do
          # #close sets the closed flag under this lock before its final
          # flush, so that flush submits every value accepted here.
          return false if closed?

          discard_inherited_entries
          case probe.metric_kind
          when :count
            sum = pending_values[probe]
            pending_values[probe] = sum ? sum + value : value
          when :gauge
            pending_values[probe] = value
          when :histogram, :distribution
            samples = (pending_samples[probe] ||= [])
            if samples.length >= MAX_PENDING_SAMPLES
              dropped_samples[probe] = dropped_samples.fetch(probe, 0) + 1
              return false
            end
            samples << value
          else
            raise Error::InternalError, "unknown metric kind #{probe.metric_kind.inspect} of probe #{probe.id}"
          end
        end

        logger.trace { "di: recorded #{probe.metric_kind.to_s.upcase} value for probe #{probe.id} (value=#{value})" }
        true
      end

      # Submits the pending points to the client and flushes the client.
      # When a submission raises, the flush reports the exception and
      # discards the points that it took.
      #
      # @return [Boolean] true when the flush submitted at least one point
      def flush
        client = statsd
        return false unless client

        values, samples, dropped = lock.synchronize do
          discard_inherited_entries
          taken = [pending_values, pending_samples, dropped_samples] #: [Hash[Probe, Numeric], Hash[Probe, Array[Integer | Float]], Hash[Probe, Integer]]
          @pending_values = {}.compare_by_identity
          @pending_samples = {}.compare_by_identity
          @dropped_samples = {}.compare_by_identity
          taken
        end

        dropped.each do |probe, count|
          logger.debug do
            "di: dropped #{count} #{probe.metric_kind.to_s.upcase} sample(s) for probe #{probe.id}: " \
              "#{MAX_PENDING_SAMPLES} samples were pending"
          end
        end
        return false if values.empty? && samples.empty?

        values.each { |probe, value| submit(client, probe, value) }
        samples.each do |probe, probe_samples|
          probe_samples.each { |sample| submit(client, probe, sample) }
        end
        # dogstatsd-ruby defines flush from 5.0.0 on; earlier versions write
        # each point during its submission.
        client.flush if client.respond_to?(:flush)

        @last_emitted_at = Core::Utils::Time.now
        logger.trace do
          "di: flushed #{values.size + samples.sum { |_, probe_samples| probe_samples.size }} metric point(s) " \
            "for #{values.size + samples.size} probe(s)"
        end
        true
      rescue Exception => exc # standard:disable Lint/RescueException
        Datadog::DI.reraise_if_fatal(exc)
        logger.debug { "di: metric flush failed: #{exc.class}: #{exc.message} (#{Array(exc.backtrace).first})" }
        telemetry&.report(exc, description: "Metric flush failed")
        false
      end

      # Marks the emitter closed, so that {#record} rejects later values, and
      # flushes the pending points on the calling thread. The client stays
      # open because {Core::Configuration::Components} owns and closes it.
      #
      # @return [void]
      def close
        lock.synchronize { @closed = true }
        flush
        logger.trace { "di: metric emitter closed" }
      end

      private

      # The mutex that guards the pending points.
      # @return [Thread::Mutex]
      attr_reader :lock

      # The pending sums of COUNT probes and last values of GAUGE probes.
      # @return [Hash{Probe => Numeric}]
      attr_reader :pending_values

      # The pending samples of HISTOGRAM and DISTRIBUTION probes.
      # @return [Hash{Probe => Array<Integer, Float>}]
      attr_reader :pending_samples

      # The number of samples that the sample cap dropped since the last
      # flush, per probe.
      # @return [Hash{Probe => Integer}]
      attr_reader :dropped_samples

      # The id of the process that recorded the pending points.
      # @return [Integer]
      attr_reader :pending_pid

      # Discards the pending points that a forked process inherited from
      # its parent, which the parent submits itself. Callers must
      # synchronize on +lock+.
      #
      # @return [void]
      def discard_inherited_entries
        return if pending_pid == Process.pid

        @pending_values = {}.compare_by_identity
        @pending_samples = {}.compare_by_identity
        @dropped_samples = {}.compare_by_identity
        @pending_pid = Process.pid
      end

      # Submits a point to the client with the metric type that matches the
      # probe's metric kind.
      #
      # @param client [Datadog::Statsd] the client to submit through
      # @param probe [Probe] the metric probe whose point is submitted
      # @param value [Numeric] the point's value
      # @return [void]
      # @raise [Error::InternalError] when the probe has an unknown metric kind
      def submit(client, probe, value)
        name = "#{NAMESPACE}.#{probe.metric_name}"
        # dogstatsd-ruby deletes | and , from each tag and writes line feeds
        # unchanged. From 4.8.0 on, it adds tags from DD_ENV, DD_SERVICE,
        # DD_VERSION and DD_TAGS.
        tags = probe.tags + ["debugger.probeid:#{probe.id}"]
        case probe.metric_kind
        when :count
          client.count(name, value, tags: tags)
        when :gauge
          client.gauge(name, value, tags: tags)
        when :histogram
          client.histogram(name, value, tags: tags)
        when :distribution
          client.distribution(name, value, tags: tags)
        else
          raise Error::InternalError, "unknown metric kind #{probe.metric_kind.inspect} of probe #{probe.id}"
        end
      end
    end
  end
end

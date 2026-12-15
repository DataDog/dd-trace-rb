# frozen_string_literal: true

require "uri"

require_relative "../utils/time"
require_relative "../utils/only_once"
require_relative "../telemetry/logger"
require_relative "../configuration/ext"

require_relative "ext"
require_relative "options"
require_relative "helpers"
require_relative "logging"
require_relative "metric"

module Datadog
  module Core
    module Metrics
      # Acts as client for sending metrics (via Statsd)
      # Wraps a Statsd client with default tags and additional configuration.
      class Client
        include Options
        extend Options
        extend Helpers

        attr_reader :statsd, :logger, :telemetry

        def initialize(telemetry:, logger: Datadog.logger, statsd: nil, enabled: true, **_)
          @telemetry = telemetry
          @logger = logger
          @statsd =
            if supported?
              statsd || default_statsd_client
            else
              ignored_statsd_warning if statsd
              nil
            end
          @enabled = enabled
        end

        def supported?
          version = dogstatsd_version

          !version.nil? && version >= Gem::Version.new("3.3.0") &&
            # dogstatsd-ruby >= 5.0 & < 5.2.0 broke process forks and
            # does not support the single thread mode we use to avoid this problem.
            !(version >= Gem::Version.new("5.0") && version < Gem::Version.new("5.3"))
        end

        def enabled?
          @enabled
        end

        def enabled=(enabled)
          @enabled = (enabled == true)
        end

        def default_hostname
          DATADOG_ENV.fetch(Configuration::Ext::Agent::ENV_DEFAULT_HOST, Ext::DEFAULT_HOST)
        end

        def default_port
          DATADOG_ENV.fetch(Configuration::Ext::Metrics::ENV_DEFAULT_PORT, Ext::DEFAULT_PORT).to_i
        end

        def default_statsd_client
          require "datadog/statsd"

          # Create a StatsD client that points to the agent.
          #
          # We use `single_thread: true`, as dogstatsd-ruby >= 5.0 creates a background thread
          # by default but does not handle forks correctly, so it leaks resources.
          #
          # Using dogstatsd-ruby >= 5.0 is still valuable, as it supports
          # transparent batch metric submission, which reduces submission
          # overhead.
          #
          # Versions < 5.0 are always single-threaded, but do not have the kwarg option.
          version = dogstatsd_version
          options = if version && version >= Gem::Version.new("5.2")
            {single_thread: true}
          else
            {}
          end

          dogstatsd_env_client(options) || Datadog::Statsd.new(default_hostname, default_port, **options)
        end

        def configure(options = {})
          @statsd = options[:statsd] if options.key?(:statsd)
          self.enabled = options[:enabled] if options.key?(:enabled)
        end

        def send_stats?
          enabled? && !statsd.nil?
        end

        def count(stat, value = nil, options = nil, &block)
          return unless send_stats? && statsd.respond_to?(:count)

          value, options = yield if block
          raise ArgumentError if value.nil?

          statsd.count(stat, value, metric_options(options))
        rescue => e
          logger.error(
            "Failed to send count stat. Cause: #{e.class}: #{e.message} Source: #{Array(e.backtrace).first}",
          )
          telemetry.report(e, description: "Failed to send count stat")
        end

        def distribution(stat, value = nil, options = nil, &block)
          return unless send_stats? && statsd.respond_to?(:distribution)

          value, options = yield if block
          raise ArgumentError if value.nil?

          statsd.distribution(stat, value, metric_options(options))
        rescue => e
          logger.error(
            "Failed to send distribution stat. Cause: #{e.class}: #{e.message} Source: #{Array(e.backtrace).first}",
          )
          telemetry.report(e, description: "Failed to send distribution stat")
        end

        def increment(stat, options = nil)
          return unless send_stats? && statsd.respond_to?(:increment)

          options = yield if block_given?

          statsd.increment(stat, metric_options(options))
        rescue => e
          logger.error(
            "Failed to send increment stat. Cause: #{e.class}: #{e.message} Source: #{Array(e.backtrace).first}",
          )
          telemetry.report(e, description: "Failed to send increment stat")
        end

        def gauge(stat, value = nil, options = nil, &block)
          return unless send_stats? && statsd.respond_to?(:gauge)

          value, options = yield if block
          raise ArgumentError if value.nil?

          statsd.gauge(stat, value, metric_options(options))
        rescue => e
          logger.error(
            "Failed to send gauge stat. Cause: #{e.class}: #{e.message} Source: #{Array(e.backtrace).first}",
          )
          telemetry.report(e, description: "Failed to send gauge stat")
        end

        def time(stat, options = nil)
          return yield unless send_stats?

          # Calculate time, send it as a distribution.
          start = Utils::Time.get_time
          begin
            yield
          ensure
            distribution(stat, (Utils::Time.get_time - start) * 1000, options) if send_stats?
          end
        end

        def send_metrics(metrics)
          metrics.each { |m| send(m.type, *[m.name, m.value, m.options].compact) }
        end

        def close
          @statsd.close if @statsd&.respond_to?(:close)
        end

        private

        DOGSTATSD_UDP_URL_PREFIX = "udp://"
        DOGSTATSD_UNIX_URL_PREFIX = "unix://"
        DOGSTATSD_UDP_PORTS = (1..65_535).freeze
        private_constant :DOGSTATSD_UDP_URL_PREFIX, :DOGSTATSD_UNIX_URL_PREFIX, :DOGSTATSD_UDP_PORTS

        # Builds a statsd client for the endpoint named by DD_DOGSTATSD_URL or
        # DD_DOGSTATSD_SOCKET, when neither DD_AGENT_HOST nor DD_METRIC_AGENT_PORT is set.
        #
        # The endpoint is passed to dogstatsd-ruby explicitly: its own environment
        # resolution depends on its version and raises for combinations such as
        # DD_DOGSTATSD_SOCKET with DD_DOGSTATSD_PORT, even when DD_DOGSTATSD_URL is set.
        #
        # @param options [Hash] keyword arguments for Datadog::Statsd.new
        # @return [Datadog::Statsd, nil] nil when these variables name no usable endpoint
        def dogstatsd_env_client(options)
          return if DATADOG_ENV.key?(Configuration::Ext::Agent::ENV_DEFAULT_HOST) ||
            DATADOG_ENV.key?(Configuration::Ext::Metrics::ENV_DEFAULT_PORT)

          dogstatsd_url = DATADOG_ENV[Configuration::Ext::Metrics::ENV_DOGSTATSD_URL].to_s
          unless dogstatsd_url.empty?
            url_statsd_client = dogstatsd_url_client(dogstatsd_url, options)
            return url_statsd_client if url_statsd_client
          end

          dogstatsd_socket_path = DATADOG_ENV[Configuration::Ext::Metrics::ENV_DOGSTATSD_SOCKET].to_s
          uds_statsd_client(dogstatsd_socket_path, options) unless dogstatsd_socket_path.empty?
        end

        # Builds a statsd client for a udp://HOST[:PORT] or unix://PATH DD_DOGSTATSD_URL.
        #
        # @param dogstatsd_url [String] the DD_DOGSTATSD_URL value
        # @param options [Hash] keyword arguments for Datadog::Statsd.new
        # @return [Datadog::Statsd, nil] nil, after logging a warning, for any other value
        def dogstatsd_url_client(dogstatsd_url, options)
          if dogstatsd_url.start_with?(DOGSTATSD_UNIX_URL_PREFIX)
            socket_path = dogstatsd_url.delete_prefix(DOGSTATSD_UNIX_URL_PREFIX)
            return uds_statsd_client(socket_path, options) unless socket_path.empty?
          elsif dogstatsd_url.start_with?(DOGSTATSD_UDP_URL_PREFIX)
            udp_uri = parse_udp_uri(dogstatsd_url)
            return Datadog::Statsd.new(udp_uri.hostname, udp_uri.port || Ext::DEFAULT_PORT, **options) if udp_uri
          end

          # Omits the value, which can carry credentials.
          logger.warn(
            "Ignoring invalid #{Configuration::Ext::Metrics::ENV_DOGSTATSD_URL}: " \
            "expected udp://HOST[:PORT] or unix://PATH.",
          )
          nil
        end

        # Parses a udp://HOST[:PORT] URL.
        #
        # @param udp_url [String] a URL that starts with udp://
        # @return [URI::Generic, nil] nil when udp_url is malformed, has no host, has an empty
        #   port or a port outside 1-65535, or has user information, a path, a query or a fragment
        def parse_udp_uri(udp_url)
          # URI.parse discards an empty user information or port field, so the raw URL is checked.
          return if udp_url.include?("@") || udp_url.end_with?(":")

          udp_uri = URI.parse(udp_url)
          return if udp_uri.hostname.to_s.empty?
          return if !udp_uri.path.to_s.empty? || udp_uri.query || udp_uri.fragment

          udp_port = udp_uri.port
          return if udp_port && !DOGSTATSD_UDP_PORTS.cover?(udp_port)

          udp_uri
        rescue URI::InvalidURIError
          nil
        end

        # Builds a statsd client that sends to a Unix domain socket.
        #
        # @param socket_path [String] the Unix domain socket path
        # @param options [Hash] keyword arguments for Datadog::Statsd.new
        # @return [Datadog::Statsd]
        def uds_statsd_client(socket_path, options)
          # dogstatsd-ruby 3.x reads socket_path from a positional options hash that
          # follows host and port.
          Datadog::Statsd.new(nil, nil, socket_path: socket_path, **options)
        end

        def dogstatsd_version
          return @dogstatsd_version if instance_variable_defined?(:@dogstatsd_version)

          @dogstatsd_version = (
            defined?(Datadog::Statsd::VERSION) &&
              Datadog::Statsd::VERSION &&
              Gem::Version.new(Datadog::Statsd::VERSION)
          ) ||
            Gem.loaded_specs["dogstatsd-ruby"]&.version
        end

        IGNORED_STATSD_ONLY_ONCE = Utils::OnlyOnce.new
        private_constant :IGNORED_STATSD_ONLY_ONCE

        def ignored_statsd_warning
          IGNORED_STATSD_ONLY_ONCE.run do
            logger.warn(
              "Ignoring user-supplied statsd instance as currently-installed version of dogstastd-ruby is incompatible. " \
              "To fix this, ensure that you have `gem 'dogstatsd-ruby', '~> 5.3'` on your Gemfile or gems.rb file.",
            )
          end
        end
      end
    end
  end
end

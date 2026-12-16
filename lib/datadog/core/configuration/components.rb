# frozen_string_literal: true

require "uri"

require_relative "agent_settings_resolver"
require_relative "components_state"
require_relative "ext"
require_relative "deprecations"
require_relative "../diagnostics/environment_logger"
require_relative "../diagnostics/health"
require_relative "../logger"
require_relative "../metrics/dogstatsd"
require_relative "../runtime/metrics"
require_relative "../telemetry/component"
require_relative "../workers/runtime_metrics"
require_relative "../remote/component"
require_relative "../utils/at_fork_monkey_patch"
require_relative "../utils/spawn_monkey_patch"
require_relative "../utils/only_once"
require_relative "../../tracing/component"
require_relative "../../profiling/component"
require_relative "../../appsec/component"
require_relative "../../ai_guard/component"
require_relative "../../di/component"
require_relative "../../symbol_database"
require_relative "../../symbol_database/component"
require_relative "../../open_feature/activation"
require_relative "../../error_tracking/component"
require_relative "../crashtracking/component"
require_relative "../environment/agent_info"
require_relative "../environment/identity"
require_relative "../process_discovery"
require_relative "../../data_streams/processor"

module Datadog
  module Core
    module Configuration
      # Global components for the trace library.
      class Components
        # Class-level constant to ensure fork patch is applied only once
        PATCH_ONLY_ONCE = Utils::OnlyOnce.new

        DOGSTATSD_UDP_URL_PREFIX = "udp://"
        DOGSTATSD_UNIX_URL_PREFIX = "unix://"
        DOGSTATSD_UDP_PORTS = (1..65_535).freeze
        private_constant :DOGSTATSD_UDP_URL_PREFIX, :DOGSTATSD_UNIX_URL_PREFIX, :DOGSTATSD_UDP_PORTS

        class << self
          # Builds the health metrics client, which submits through the
          # +health_metrics.statsd+ setting when it is set and through
          # +statsd+ otherwise.
          #
          # @param settings [Configuration::Settings]
          # @param logger [Core::Logger]
          # @param telemetry [Core::Telemetry::Component]
          # @param statsd [Datadog::Statsd, nil] the client that {.build_statsd} built
          # @return [Core::Diagnostics::Health::Metrics]
          def build_health_metrics(settings, logger, telemetry, statsd:)
            settings = settings.health_metrics
            options = {enabled: settings.enabled, statsd: settings.statsd || statsd}

            Core::Diagnostics::Health::Metrics.new(telemetry: telemetry, logger: logger, **options)
          end

          # Builds the DogStatsD client that the components share, or
          # returns nil when the installed dogstatsd-ruby is missing or
          # fails the {Core::Metrics::Dogstatsd.supported?} gate.
          #
          # The client sends to the endpoint that DD_DOGSTATSD_URL or
          # DD_DOGSTATSD_SOCKET names when neither DD_AGENT_HOST nor
          # DD_METRIC_AGENT_PORT is set, and to the agent host and port
          # otherwise.
          #
          # An exception that the Datadog::Statsd constructor raises, such
          # as the ArgumentError of dogstatsd-ruby 5.7.0 and later for an
          # invalid DD_CARDINALITY, propagates to the caller. Java, .NET and
          # PHP log the failure and continue without a client; propagating
          # matches Python, whose tracer fails to load on an invalid
          # DD_DOGSTATSD_URL scheme.
          #
          # @param logger [Core::Logger] receives the warning for an invalid DD_DOGSTATSD_URL
          # @return [Datadog::Statsd, nil]
          def build_statsd(logger)
            version = Core::Metrics::Dogstatsd.installed_version
            return unless Core::Metrics::Dogstatsd.supported?(version)

            # dogstatsd-ruby is an optional dependency, loaded only when it
            # is installed.
            require "datadog/statsd"

            options = Core::Metrics::Dogstatsd.single_thread_supported?(version) ? {single_thread: true} : {}
            # No tags:, origin_detection:, container_id: or cardinality:
            # option: the points carry the environment tags and the origin
            # detection fields that the installed dogstatsd-ruby writes by
            # default (c:, e: and card: from 5.7.0, none before), where Java
            # writes all three fields, Python c:, and .NET and PHP none.
            dogstatsd_env_client(options, logger) || Datadog::Statsd.new(
              Core::Metrics::Dogstatsd.default_hostname,
              Core::Metrics::Dogstatsd.default_port,
              **options,
            )
          end

          # Decides whether to build the SymbolDatabase component, for the
          # tri-state symbol_database.enabled setting: true/false are explicit
          # overrides; nil (the default) mirrors Dynamic Instrumentation by
          # building whenever DI's component was built. dynamic_instrumentation
          # is DI's build result — nil only when DI is explicitly disabled or the
          # runtime can't support it (Rails development mode, missing C
          # extension, remote config off, non-MRI). Under the always-build model
          # it is non-nil even when the DI setting defaults to off, so a built
          # SymbolDatabase component is inert until an upload is actually
          # permitted: the component's own gate, SymbolDatabase::Component#upload_allowed?,
          # only extracts and uploads when DI is truly active or the customer
          # opted in explicitly. This mirrors DI advertising/building a component
          # by default while installing no probes until it is enabled.
          # force_upload (internal/testing) always builds, since it uploads
          # regardless of DI or the enabled setting.
          # @param settings [Configuration::Settings]
          # @param dynamic_instrumentation [DI::Component, nil]
          # @return [Boolean]
          def enable_symbol_database?(settings, dynamic_instrumentation)
            # The symbol_database settings group is only registered on the full
            # library load path; a partial load (e.g. require 'datadog/di') leaves
            # it absent, in which case the feature cannot be enabled.
            return false unless settings.respond_to?(:symbol_database)

            # force_upload uploads unconditionally, so the component must be built
            # even when the setting is nil and DI's component was not built.
            return true if settings.symbol_database.internal.force_upload

            # nil (the default) follows whether DI's component was built.
            Datadog::SymbolDatabase.resolve_enabled(settings.symbol_database.enabled, !dynamic_instrumentation.nil?)
          end

          def build_logger(settings)
            logger = settings.logger.instance || Core::Logger.new($stderr)
            logger.level = settings.diagnostics.debug ? ::Logger::DEBUG : settings.logger.level

            logger
          end

          # Builds the runtime metrics client, which submits through the
          # +runtime_metrics.statsd+ setting when it is set and through
          # +statsd+ otherwise.
          #
          # @param settings [Configuration::Settings]
          # @param logger [Core::Logger]
          # @param telemetry [Core::Telemetry::Component]
          # @param statsd [Datadog::Statsd, nil] the client that {.build_statsd} built
          # @return [Core::Runtime::Metrics]
          def build_runtime_metrics(settings, logger, telemetry, statsd:)
            options = {enabled: settings.runtime_metrics.enabled, statsd: settings.runtime_metrics.statsd || statsd}
            options[:services] = [settings.service] unless settings.service.nil?
            options[:experimental_runtime_id_enabled] = settings.runtime_metrics.experimental_runtime_id_enabled
            options[:class_count_enabled] = settings.runtime_metrics.class_count_enabled
            options[:experimental_propagate_process_tags_enabled] = settings.experimental_propagate_process_tags_enabled

            Core::Runtime::Metrics.new(logger: logger, telemetry: telemetry, **options)
          end

          # Builds the runtime metrics worker around the client of
          # {.build_runtime_metrics}.
          #
          # @param settings [Configuration::Settings]
          # @param logger [Core::Logger]
          # @param telemetry [Core::Telemetry::Component]
          # @param statsd [Datadog::Statsd, nil] the client that {.build_statsd} built
          # @return [Core::Workers::RuntimeMetrics]
          def build_runtime_metrics_worker(settings, logger, telemetry, statsd:)
            # NOTE: Should we just ignore building the worker if its not enabled?
            options = settings.runtime_metrics.opts.merge(
              enabled: settings.runtime_metrics.enabled,
              metrics: build_runtime_metrics(settings, logger, telemetry, statsd: statsd),
              logger: logger,
            )

            Core::Workers::RuntimeMetrics.new(telemetry: telemetry, **options)
          end

          def build_telemetry(settings, agent_settings, logger)
            Telemetry::Component.build(settings, agent_settings, logger)
          end

          def build_crashtracker(settings, agent_settings, logger:)
            return unless settings.crashtracking.enabled

            if (libdatadog_api_failure = Datadog::Core::LIBDATADOG_API_FAILURE)
              logger.debug("Cannot enable crashtracking: #{libdatadog_api_failure}")
              return
            end

            Datadog::Core::Crashtracking::Component.build(settings, agent_settings, logger: logger)
          end

          def build_data_streams(settings, agent_settings, logger, agent_info)
            return unless settings.data_streams.enabled

            Datadog::DataStreams::Processor.new(
              interval: settings.data_streams.interval,
              logger: logger,
              settings: settings,
              agent_settings: agent_settings,
              agent_info: agent_info,
            )
          rescue => e
            logger.warn("Failed to initialize Data Streams Monitoring: #{e.class}: #{e.message}")
            nil
          end

          # Starts or stops Data Streams Monitoring on the current Components instance to match the
          # `data_streams.enabled` setting. Used by remote configuration; never raises.
          def reconfigure_data_streams
            current = nil
            retired = nil
            Datadog.send(:safely_synchronize) do
              # allow_initialization: false to avoid building the component tree from the remote-config worker thread.
              current = Datadog.send(:components, allow_initialization: false)
              retired = current&.swap_data_streams
            end
            current&.stop_retired_data_streams(retired) if retired
            nil
          rescue => e
            Datadog.logger.debug { "Failed to reconfigure Data Streams Monitoring: #{e.class}: #{e.message}" }
            nil
          end

          # Rebuilds the profiler of the current Components instance if it is outdated, under the Components lock.
          # We added this for profiling remote configuration: We don't want to use
          # `Datadog.configure` directly as that rebuilds every component, including
          # the remote config itself.
          def reconfigure_profiler
            Datadog.send(:safely_synchronize) do
              # allow_initialization: false to avoid building the component tree from the remote-config worker thread.
              current = Datadog.send(:components, allow_initialization: false)
              current.rebuild_profiler if current&.profiler_outdated?
            end
          end

          def after_fork_in_child
            # Reconfiguration can replace components after registration, so dispatch to the latest instance in the child.
            Datadog.send(:components, allow_initialization: false)&.after_fork
          end

          # Runs {#before_fork} of the current components in the parent
          # process just before a fork.
          def before_fork_in_parent
            Datadog.send(:components, allow_initialization: false)&.before_fork
          end

          private

          # Builds a statsd client for the endpoint named by DD_DOGSTATSD_URL or
          # DD_DOGSTATSD_SOCKET, when neither DD_AGENT_HOST nor DD_METRIC_AGENT_PORT is set.
          #
          # The endpoint is passed to dogstatsd-ruby explicitly: its own environment
          # resolution depends on its version and raises for combinations such as
          # DD_DOGSTATSD_SOCKET with DD_DOGSTATSD_PORT, even when DD_DOGSTATSD_URL is set.
          #
          # @param options [Hash] keyword arguments for Datadog::Statsd.new
          # @param logger [Core::Logger] receives the warning for an invalid DD_DOGSTATSD_URL
          # @return [Datadog::Statsd, nil] nil when these variables name no usable endpoint
          def dogstatsd_env_client(options, logger)
            return if DATADOG_ENV.key?(Ext::Agent::ENV_DEFAULT_HOST) ||
              DATADOG_ENV.key?(Ext::Metrics::ENV_DEFAULT_PORT)

            dogstatsd_url = DATADOG_ENV[Ext::Metrics::ENV_DOGSTATSD_URL].to_s
            unless dogstatsd_url.empty?
              url_statsd_client = dogstatsd_url_client(dogstatsd_url, options, logger)
              return url_statsd_client if url_statsd_client
            end

            dogstatsd_socket_path = DATADOG_ENV[Ext::Metrics::ENV_DOGSTATSD_SOCKET].to_s
            uds_statsd_client(dogstatsd_socket_path, options) unless dogstatsd_socket_path.empty?
          end

          # Builds a statsd client for a udp://HOST[:PORT] or unix://PATH DD_DOGSTATSD_URL.
          #
          # @param dogstatsd_url [String] the DD_DOGSTATSD_URL value
          # @param options [Hash] keyword arguments for Datadog::Statsd.new
          # @param logger [Core::Logger] receives the warning for an invalid DD_DOGSTATSD_URL
          # @return [Datadog::Statsd, nil] nil, after logging a warning, for any other value
          def dogstatsd_url_client(dogstatsd_url, options, logger)
            if dogstatsd_url.start_with?(DOGSTATSD_UNIX_URL_PREFIX)
              socket_path = dogstatsd_url.delete_prefix(DOGSTATSD_UNIX_URL_PREFIX)
              return uds_statsd_client(socket_path, options) unless socket_path.empty?
            elsif dogstatsd_url.start_with?(DOGSTATSD_UDP_URL_PREFIX)
              udp_uri = parse_udp_uri(dogstatsd_url)
              return Datadog::Statsd.new(udp_uri.hostname, udp_uri.port || Core::Metrics::Ext::DEFAULT_PORT, **options) if udp_uri
            end

            # Omits the value, which can carry credentials.
            logger.warn(
              "Ignoring invalid #{Ext::Metrics::ENV_DOGSTATSD_URL}: " \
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
        end

        attr_reader \
          :health_metrics,
          :settings,
          :agent_settings,
          :logger,
          :remote,
          :profiler,
          :runtime_metrics,
          :telemetry,
          :tracer,
          :crashtracker,
          :error_tracking,
          :dynamic_instrumentation,
          :appsec,
          :ai_guard,
          :agent_info,
          :data_streams,
          :symbol_database,
          :profiler_unavailable_reason

        # The DogStatsD client that {.build_statsd} built for these
        # components, or nil when dogstatsd-ruby is missing or incompatible.
        # The components close it in {#shutdown!}.
        #
        # @return [Datadog::Statsd, nil]
        attr_reader :statsd

        def initialize(settings)
          @settings = settings
          @logger = self.class.build_logger(settings)
          @environment_logger_extra = {}
          StableConfig.log_result(@logger)
          Deprecations.log_deprecations_from_all_sources(@logger)

          # Register fork handling once globally
          self.class::PATCH_ONLY_ONCE.run do
            Utils::AtForkMonkeyPatch.apply!
            Utils::SpawnMonkeyPatch.apply!(
              env_provider: Core::Environment::Identity.method(:runtime_propagation_envs),
            )

            Utils::AtForkMonkeyPatch.at_fork_in_child(Components, :after_fork_in_child)
            Utils::AtForkMonkeyPatch.at_fork_before_in_parent(Components, :before_fork_in_parent)
          end

          # This agent_settings is intended for use within Core. If you require
          # agent_settings within a product outside of core you should extend
          # the Core resolver from within your product/component's namespace.
          @agent_settings = AgentSettingsResolver.call(settings, logger: @logger)

          # Exposes agent capability information for detection by any components
          @agent_info = Core::Environment::AgentInfo.new(agent_settings, logger: @logger)

          @telemetry = self.class.build_telemetry(settings, agent_settings, @logger)

          @remote = Remote::Component.build(
            settings,
            agent_settings,
            logger: @logger,
            telemetry: telemetry,
          )
          @tracer = Datadog::Tracing::Component.build_tracer(settings, agent_settings, logger: @logger)
          Datadog::Tracing::Component.bind_transport_telemetry(@tracer, telemetry)
          @crashtracker = self.class.build_crashtracker(settings, agent_settings, logger: @logger)

          build_profiler

          @statsd = self.class.build_statsd(@logger)
          @runtime_metrics = self.class.build_runtime_metrics_worker(settings, @logger, telemetry, statsd: @statsd)
          @health_metrics = self.class.build_health_metrics(settings, @logger, telemetry, statsd: @statsd)
          @appsec = Datadog::AppSec::Component.build_appsec_component(settings, telemetry: telemetry)
          @ai_guard = Datadog::AIGuard::Component.build(settings, logger: @logger, telemetry: telemetry)
          @open_feature_activation = OpenFeature::Activation.new(
            settings,
            agent_settings,
            remote,
            logger: @logger,
            telemetry: telemetry,
          )
          @dynamic_instrumentation = Datadog::DI::Component.build(settings, agent_settings, @logger, telemetry: telemetry)
          # Only build symbol database when enabled, so a disabled component is
          # never constructed.
          @symbol_database =
            if self.class.enable_symbol_database?(settings, @dynamic_instrumentation)
              # di_active is a live predicate, not a snapshot: DI may start after
              # this component is built (implicit enablement via remote config).
              # Symbol Database holds only this opaque proc, never a DI reference,
              # so the two modules stay independent — the orchestration layer
              # owns the cross-feature knowledge.
              Datadog::SymbolDatabase::Component.build(
                settings, agent_settings, @logger,
                telemetry: telemetry,
                di_active: -> { dynamic_instrumentation&.started? || false },
              )
            end
          @error_tracking = Datadog::ErrorTracking::Component.build(settings, @tracer, @logger)
          @data_streams = self.class.build_data_streams(settings, agent_settings, @logger, @agent_info)
          @retiring_data_streams = []
          @retiring_data_streams_lock = Mutex.new
          # Reflects "the customer configured DI to be on" — true iff the
          # component was built AND the env-var-driven enabled flag is set.
          # This is the post-initialize / pre-startup value visible to tests
          # that don't call startup!. Production overwrites this in startup!
          # below with `dynamic_instrumentation&.started?`, which also accounts
          # for RC-driven enablement carried over via ComponentsState.
          @environment_logger_extra[:dynamic_instrumentation_enabled] =
            !!(@dynamic_instrumentation && settings.dynamic_instrumentation.enabled)

          # Configure non-privileged components.
          Datadog::Tracing::Contrib::Component.configure(settings)

          # Load the core Rails Railtie when Rails is present so all products benefit from Rails-specific setup.
          if defined?(::Rails::Railtie)
            require_relative "../contrib/rails/railtie"
          end
        end

        # Flushes the DogStatsD clients on the thread that forks, so that a
        # forked child inherits client buffers without the messages that
        # the parent submitted. dogstatsd-ruby clears a buffer inherited
        # across a fork only at the child's first submission, so a child
        # that exits before submitting would otherwise write the parent's
        # buffered messages a second time when it closes the client.
        #
        # A flush that raises is logged and reported to telemetry, and the
        # fork proceeds, because an exception of a +:before+ fork callback
        # makes the fork raise.
        #
        # @return [void]
        def before_fork
          statsd_clients.each do |client|
            next unless client.respond_to?(:flush)

            begin
              client.flush
            rescue => e
              logger.debug do
                "Failed to flush the dogstatsd client before fork: #{e.class}: #{e.message} (#{Array(e.backtrace).first})"
              end
              telemetry.report(e, description: "Failed to flush the dogstatsd client before fork")
            end
          end
        end

        # The DogStatsD clients that the components submit through: the
        # client that {.build_statsd} built and the customer-supplied
        # clients of runtime metrics and health metrics.
        #
        # @return [Array<Datadog::Statsd>]
        def statsd_clients
          [statsd, runtime_metrics.metrics.statsd, health_metrics.statsd].compact.uniq
        end

        # Called when a fork is detected
        def after_fork
          tracer.after_fork
          telemetry.after_fork
          remote&.after_fork
          crashtracker&.update_on_fork
          ProcessDiscovery.after_fork
          symbol_database&.after_fork!
          data_streams&.restart_flush_thread
          @open_feature_activation.after_fork
          dynamic_instrumentation&.after_fork
        end

        # Hot-swaps with a new sampler.
        # This operation acquires the Components lock to ensure
        # there is no concurrent modification of the sampler.
        def reconfigure_sampler(settings = Datadog.configuration)
          sampler = Datadog::Tracing::Component.build_sampler(settings)
          Datadog.send(:safely_synchronize) { tracer.sampler.sampler = sampler }
        end

        # Starts up components
        def startup!(settings, old_state: nil)
          telemetry.start(old_state&.telemetry_enabled?, components: self)

          @open_feature_activation.startup!

          profiler&.start

          if dynamic_instrumentation && old_state
            dynamic_instrumentation.record_rc_enablement_signal_paths(old_state.rc_enablement_signal_paths)
          end

          if remote && old_state&.remote_started?
            # The library was reconfigured and previously it already started
            # the remote component (i.e., it received at least one request
            # through the installed Rack middleware which started the remote).
            # If the new configuration also has remote enabled, start the
            # new remote right away.
            #
            # The DI signal-path restore above must precede this: the
            # replacement client's first sync can dispatch the APM_TRACING
            # merge, whose withdrawal branch reads the recorded paths.
            remote.start
          end

          # Start DI component if enabled by env var or if it was implicitly enabled
          # (via RC) in the previous Components instance. dynamic_instrumentation is
          # non-nil only when Component.build's preconditions passed (Ruby 2.6+ MRI,
          # etc.), which is exactly the condition under which di/base.rb is loaded
          # and DI.activate_tracking is defined.
          if dynamic_instrumentation
            if settings.dynamic_instrumentation.enabled || old_state&.di_implicitly_enabled?
              DI.activate_tracking
              dynamic_instrumentation.start!
              remote&.add_products(
                *Datadog::DI::Remote.products,
                *Datadog::SymbolDatabase::Remote.deferred_products(settings),
              )
            end
          end

          # This should stay here, not in initialize. During reconfiguration, the order of the calls is:
          # initialize new components, shutdown old components, startup new components.
          # Because this is a singleton, if we call it in initialize, it will be shutdown right away.
          Core::ProcessDiscovery.publish(settings)

          @environment_logger_extra[:dynamic_instrumentation_enabled] = dynamic_instrumentation&.started? || false

          Core::Diagnostics::EnvironmentLogger.collect_and_log!(@environment_logger_extra)
        end

        # Shuts down all the components in use.
        # If it has another instance to compare to, it will compare
        # and avoid tearing down parts still in use.
        def shutdown!(replacement = nil)
          # Shutdown remote configuration
          remote&.shutdown!

          # Shutdown DI after remote, since remote config triggers DI operations.
          dynamic_instrumentation&.shutdown!

          # Shutdown Symbol Database
          symbol_database&.shutdown!

          begin
            @open_feature_activation.shutdown!(replacement&.open_feature_activation)
          rescue => e
            # Feature Flags is optional and must never interrupt library shutdown.
            description = "Feature Flags delivery failed to shut down"
            logger.error("#{description}: #{e.class}: #{e.message}")
            telemetry.report(e, description: description)
          end

          # Decommission AppSec
          appsec&.shutdown!

          # Shutdown AIGuard component
          ai_guard&.shutdown!

          # Shutdown the old tracer, unless it's still being used.
          # (e.g. a custom tracer instance passed in.)
          tracer.shutdown! unless replacement && tracer.equal?(replacement.tracer)

          # Shutdown old profiler
          profiler&.shutdown!

          # Shutdown workers
          runtime_metrics.stop(true)

          # Shutdown Data Streams Monitoring processor
          data_streams&.stop(true)
          @retiring_data_streams_lock.synchronize { @retiring_data_streams.dup }.each { |processor| processor.stop(true) }

          # Close the DogStatsD clients, except the customer-supplied ones
          # that the replacement components keep using.
          kept_statsd = replacement ? replacement.statsd_clients : []
          (statsd_clients - kept_statsd).each(&:close)

          Core::ProcessDiscovery.shutdown!

          # Shut down telemetry last so that all other components may
          # report shutdown errors.
          #
          # Enqueue closing event before stopping telemetry so it will be
          # sent out on shutdown.
          telemetry.emit_closing! unless replacement&.telemetry&.enabled
          telemetry.shutdown!
        end

        # Returns the current state of various components.
        def state
          # di_implicitly_enabled distinguishes RC-driven start from explicit
          # start (env var or programmatic) so that an explicit
          # `enabled = false` on reconfiguration can take effect.
          di_implicit = dynamic_instrumentation&.implicitly_enabled?
          ComponentsState.new(
            telemetry_enabled: telemetry.enabled,
            remote_started: remote&.started?,
            di_implicitly_enabled: di_implicit || false,
            rc_enablement_signal_paths: dynamic_instrumentation&.rc_enablement_signal_paths || [],
          )
        end

        def open_feature
          @open_feature_activation.component
        end

        # Builds or detaches the Data Streams processor to match `settings.data_streams.enabled`.
        # Caller must hold the Components lock. Returns the detached processor for stop_retired_data_streams; never raises.
        def swap_data_streams
          # Settings lack data_streams when only datadog/core is loaded.
          return unless settings.respond_to?(:data_streams)

          if settings.data_streams.enabled
            # Skipped when unsupported so each configure/RC dispatch doesn't repeat the build failure warning.
            if Core::DDSketch.supported?
              @data_streams ||= self.class.build_data_streams(settings, agent_settings, logger, agent_info)
            end
            return
          end

          retired = @data_streams
          return unless retired

          @data_streams = nil
          @retiring_data_streams_lock.synchronize { @retiring_data_streams << retired }
          retired
        rescue => e
          logger.debug { "Failed to reconcile Data Streams Monitoring: #{e.class}: #{e.message}" }
          nil
        end

        # Stops a processor detached by swap_data_streams, outside the Components lock.
        # It stays listed until stopped, so shutdown! stops it if this thread is killed first.
        def stop_retired_data_streams(processor)
          processor.stop(true)
          @retiring_data_streams_lock.synchronize { @retiring_data_streams.delete(processor) }
          processor.flush
        rescue => e
          logger.debug { "Failed to stop Data Streams Monitoring: #{e.class}: #{e.message}" }
        end

        def rebuild_profiler
          @profiler&.shutdown!
          build_profiler
          profiler&.start
        end

        # Whether the profiling settings changed since the profiler, which copies them, was built.
        def profiler_outdated?
          profiling_settings_values != @profiler_settings_values
        end

        protected

        attr_reader :open_feature_activation

        private

        # Values of every profiling setting, including nested groups.
        def profiling_settings_values(settings_object = settings.profiling)
          settings_object.options_hash.transform_values do |value|
            value.is_a?(Base) ? profiling_settings_values(value) : value
          end
        end

        def build_profiler
          @profiler_settings_values = profiling_settings_values
          @profiler, profiler_logger_extra, @profiler_unavailable_reason = Datadog::Profiling::Component.build_profiler_component(
            settings: settings,
            agent_settings: agent_settings,
            optional_tracer: tracer,
            logger: logger,
          )
          @environment_logger_extra.merge!(profiler_logger_extra) if profiler_logger_extra
          # The tracer can outlive the profiler, e.g. a c.tracing.instance kept across Datadog.configure.
          tracer.reset_profiling_enabled
        end
      end
    end
  end
end

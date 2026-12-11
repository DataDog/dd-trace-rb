# frozen_string_literal: true

require "logger"

require_relative "base"
require_relative "ext"
require_relative "../environment/execution"
require_relative "../environment/ext"
require_relative "../environment/process"
require_relative "../runtime/ext"
require_relative "../telemetry/ext"
require_relative "../remote/ext"
require_relative "../../profiling/ext"

require_relative "../../tracing/configuration/settings"
require_relative "../../opentelemetry/configuration/settings"

module Datadog
  module Core
    module Configuration
      # Global configuration settings for the Datadog library.
      # @public_api
      # standard:disable Metrics/BlockLength
      class Settings
        include Base

        # @!visibility private
        def initialize(*_)
          super

          # WORKAROUND: The values for services, version, and env can get set either directly OR as a side effect of
          # accessing tags (reading or writing). This is of course really confusing and error-prone, e.g. in an app
          # WITHOUT this workaround where you define `DD_TAGS=env:envenvtag,service:envservicetag,version:envversiontag`
          # and do:
          #
          # puts Datadog.configuration.instance_exec { "#{service} #{env} #{version}" }
          # Datadog.configuration.tags
          # puts Datadog.configuration.instance_exec { "#{service} #{env} #{version}" }
          #
          # the output will be:
          #
          # [empty]
          # envservicetag envenvtag envversiontag
          #
          # That is -- the proper values for service/env/version are only set AFTER something accidentally or not triggers
          # the resolution of the tags.
          # This is really confusing, error prone, etc, so calling tags here is a really hacky but effective way to
          # avoid this. I could not think of a better way of fixing this issue without massive refactoring of tags parsing
          # (so that the individual service/env/version get correctly set even from their tags values, not as a side
          # effect). Sorry :(
          tags
        end

        # {https://docs.datadoghq.com/agent/ Datadog Agent} configuration.
        # @public_api
        settings :agent do
          # Agent hostname or IP.
          # @default `DD_AGENT_HOST` environment variable, otherwise `127.0.0.1`
          # @return [String,nil]
          option :host

          # Agent APM TCP port.
          # @see https://docs.datadoghq.com/getting_started/tracing/#datadog-apm
          # @default `DD_TRACE_AGENT_PORT` environment variable, otherwise `8126`
          # @return [String,nil]
          option :port

          # Agent APM SSL.
          # @see https://docs.datadoghq.com/getting_started/tracing/#datadog-apm
          # @default defined as part of `DD_TRACE_AGENT_URL` environment variable, otherwise `false`
          # Only applies to http connections.
          # @return [Boolean,nil]
          option :use_ssl

          # Agent APM Timeout.
          # @see https://docs.datadoghq.com/getting_started/tracing/#datadog-apm
          # @default `DD_TRACE_AGENT_TIMEOUT_SECONDS` environment variable, otherwise `30` for http, '1' for UDS
          # @return [Integer,nil]
          option :timeout_seconds

          # Agent unix domain socket path.
          # @default defined in `DD_TRACE_AGENT_URL` environment variable, otherwise '/var/run/datadog/apm.socket'
          # Agent connects via HTTP by default, but will use UDS if this is set or if unix scheme defined in
          # DD_TRACE_AGENT_URL.
          # @return [String,nil]
          option :uds_path

          # Sends the requests to the agent that do not carry traces (remote configuration, telemetry, dynamic
          # instrumentation, symbol database, feature flags, data streams, agent information) with the native HTTP
          # client of libdatadog, instead of the pure-Ruby `Net::HTTP` one.
          #
          # If the native client is not available, a warning is logged and `Net::HTTP` is used.
          # Traces have their own setting, `tracing.native_transport`.
          #
          # This option is recommended for internal use only.
          #
          # @default `DD_EXPERIMENTAL_NATIVE_HTTP_ENABLED` environment variable as a boolean, otherwise `false`
          # @return [Boolean]
          option :native_http do |o|
            o.env Core::Configuration::Ext::Agent::ENV_EXPERIMENTAL_NATIVE_HTTP_ENABLED
            o.default false
            o.type :bool
          end

          # TODO: add declarative statsd configuration. Currently only usable via an environment variable.
          # Statsd configuration for agent access.
          # @public_api
          # settings :statsd do
          #   # Agent Statsd UDP port.
          #   # @configure_with {Datadog::Statsd}
          #   # @default `DD_AGENT_HOST` environment variable, otherwise `8125`
          #   # @return [String,nil]
          #   option :port
          # end
        end

        # Datadog API key.
        #
        # For internal use only.
        #
        # @default `DD_API_KEY` environment variable, otherwise `nil`
        # @return [String,nil]
        option :api_key do |o|
          o.type :string, nilable: true
          o.env Core::Environment::Ext::ENV_API_KEY
          o.skip_telemetry true
        end

        # Datadog diagnostic settings.
        #
        # Enabling these surfaces debug information that can be helpful to
        # diagnose issues related to Datadog internals.
        # @public_api
        settings :diagnostics do
          # Outputs all spans created by the host application to `Datadog.logger`.
          #
          # **This option is very verbose!** It's only recommended for non-production
          # environments.
          #
          # This option is helpful when trying to understand what information the
          # Datadog features are sending to the Agent or backend.
          # @default `DD_TRACE_DEBUG` environment variable, otherwise `false`
          # @return [Boolean]
          option :debug do |o|
            # Note: Alias (OTEL_LOG_LEVEL) defined in supported-configurations.json
            o.env Datadog::Core::Configuration::Ext::Diagnostics::ENV_DEBUG_ENABLED
            o.default false
            o.type :bool
            o.env_parser do |value|
              if value
                value = value.strip.downcase
                # Debug is enabled when DD_TRACE_DEBUG is true or 1 OR
                # when OTEL_LOG_LEVEL is set to debug
                ["true", "1", "debug"].include?(value)
              end
            end
            o.after_set do |enabled|
              # Enable rich debug print statements.
              # We do not need to unnecessarily load 'pp' unless in debugging mode.
              require "pp" if enabled # standard:disable Lint/RedundantRequireStatement
            end
          end

          # Tracer startup debug log statement configuration.
          # @public_api
          settings :startup_logs do
            # Enable startup logs collection.
            #
            # If `nil`, defaults to logging startup logs when `datadog` detects that the application
            # is *not* running in a development environment.
            #
            # @default `DD_TRACE_STARTUP_LOGS` environment variable, otherwise `nil`
            # @return [Boolean, nil]
            option :enabled do |o|
              o.env Datadog::Core::Configuration::Ext::Diagnostics::ENV_STARTUP_LOGS_ENABLED
              # Defaults to nil as we want to know when the default value is being used
              o.type :bool, nilable: true
            end
          end
        end

        # The `env` tag in Datadog. Use it to separate out your staging, development, and production environments.
        # @see https://docs.datadoghq.com/getting_started/tagging/unified_service_tagging
        # @default `DD_ENV` environment variable, otherwise `nil`
        # @return [String,nil]
        option :env do |o|
          o.type :string, nilable: true
          # NOTE: env also gets set as a side effect of tags. See the WORKAROUND note in #initialize for details.
          o.env Core::Environment::Ext::ENV_ENVIRONMENT
        end

        # Override the hostname reported by this process.
        # When `report_hostname` is enabled, sets the hostname on traces and
        # the `host.name` resource attribute in OpenTelemetry.
        # @default `DD_HOSTNAME` environment variable, otherwise `nil`
        # @return [String,nil]
        option :hostname do |o|
          o.type :string, nilable: true
          o.env Core::Environment::Ext::ENV_HOSTNAME
        end

        # Configuration for container environments. For internal use only.
        # @!visibility private
        settings :container do
          # Data supplied by the container runner to assist in uniquely identifying this process.
          # Used in [Origin Detection](https://docs.datadoghq.com/developers/dogstatsd/unix_socket/?tab=host#origin-detection)
          #
          # @default `DD_EXTERNAL_ENV` environment variable, otherwise `nil`
          # @return [String,nil]
          option :external_env do |o|
            o.type :string, nilable: true
            o.env Core::Environment::Ext::ENV_EXTERNAL_ENV
          end
        end

        # Internal {Datadog::Statsd} metrics collection.
        #
        # @public_api
        settings :health_metrics do
          # Enable health metrics collection.
          #
          # @default `DD_HEALTH_METRICS_ENABLED` environment variable, otherwise `false`
          # @return [Boolean]
          option :enabled do |o|
            o.env Datadog::Core::Configuration::Ext::Diagnostics::ENV_HEALTH_METRICS_ENABLED
            o.default false
            o.type :bool
          end

          # {Datadog::Statsd} instance to collect health metrics.
          #
          # If `nil`, health metrics creates a new {Datadog::Statsd} client with default agent configuration.
          #
          # @default `nil`
          # @return [Datadog::Statsd,nil] a custom {Datadog::Statsd} instance
          # @return [nil] an instance with default agent configuration will be lazily created
          option :statsd
        end

        # Internal `Datadog.logger` configuration.
        #
        # This logger instance is only used internally by the gem.
        # @public_api
        settings :logger do
          # The `Datadog.logger` object.
          #
          # Can be overwritten with a custom logger object that respects the
          # [built-in Ruby Logger](https://ruby-doc.org/stdlib-3.0.1/libdoc/logger/rdoc/Logger.html)
          # interface.
          #
          # @return Logger::Severity
          option :instance do |o|
            # Telemetry for this option is manually modified and added in the AppStarted event.
            o.skip_telemetry true
            o.after_set { |value| set_option(:level, value.level) unless value.nil? }
          end

          # Log level for `Datadog.logger`.
          # @see Logger::Severity
          # @return Logger::Severity
          # TODO: Add environment variable for this `DD_TRACE_LOG_LEVEL`
          option :level, default: ::Logger::INFO
        end

        # Datadog Profiler-specific configurations.
        #
        # @see https://docs.datadoghq.com/tracing/profiler/
        # @public_api
        settings :profiling do
          # Enable profiling.
          #
          # @default `DD_PROFILING_ENABLED` environment variable, otherwise `false`
          # @return [Boolean]
          option :enabled do |o|
            o.env Profiling::Ext::ENV_ENABLED
            o.default false
            o.type :bool
          end

          # @public_api
          settings :exporter do
            option :transport
          end

          # Can be used to enable/disable collection of allocation profiles.
          #
          # This feature is disabled by default
          #
          # @warn Due to bugs in Ruby we only recommend enabling this feature in
          #       Ruby versions 2.x, 3.1.4+, 3.2.3+ and 3.3.0+
          #       (more details in {Datadog::Profiling::Component.enable_allocation_profiling?})
          #
          # @default `DD_PROFILING_ALLOCATION_ENABLED` environment variable as a boolean, otherwise `false`
          option :allocation_enabled do |o|
            o.type :bool
            o.env "DD_PROFILING_ALLOCATION_ENABLED"
            o.default false
          end

          # @public_api
          settings :advanced do
            # Controls the maximum number of frames for each thread sampled. Can be tuned to avoid omitted frames in the
            # produced profiles. Increasing this may increase the overhead of profiling. Values outside of 400 to 600 are
            # clamped to that range.
            #
            # @default `DD_PROFILING_MAX_FRAMES` environment variable, otherwise 400
            option :max_frames do |o|
              o.type :int
              o.env Profiling::Ext::ENV_MAX_FRAMES
              o.default 400
            end

            # @public_api
            settings :endpoint do
              settings :collection do
                # When using profiling together with tracing, this controls if endpoint names
                # are gathered and reported together with profiles.
                #
                # @default `DD_PROFILING_ENDPOINT_COLLECTION_ENABLED` environment variable, otherwise `true`
                # @return [Boolean]
                option :enabled do |o|
                  o.env Profiling::Ext::ENV_ENDPOINT_COLLECTION_ENABLED
                  o.default true
                  o.type :bool
                end
              end
            end

            # Can be used to disable the gathering of names and versions of gems in use by the service, used to power
            # grouping and categorization of stack traces.
            option :code_provenance_enabled do |o|
              o.type :bool
              o.default true
            end

            # Can be used to enable/disable garbage collection profiling.
            #
            # @warn To avoid https://bugs.ruby-lang.org/issues/18464 even when enabled, GC profiling is only started
            #       for Ruby versions 2.x, 3.1.4+, 3.2.3+ and 3.3.0+
            #       (more details in {Datadog::Profiling::Component.enable_gc_profiling?})
            #
            # @default `DD_PROFILING_GC_ENABLED` environment variable, otherwise `true`
            option :gc_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_GC_ENABLED"
              o.default true
            end

            # Can be used to enable/disable the Datadog::Profiling.allocation_count feature.
            #
            # Requires allocation profiling to be enabled.
            #
            # @default false
            option :allocation_counting_enabled do |o|
              o.type :bool
              o.default false
            end

            # Can be used to enable/disable the collection of heap profiles.
            #
            # This feature is in preview and disabled by default. Requires Ruby 3.1+.
            #
            # @warn To enable heap profiling you are required to also enable allocation profiling.
            #
            # @default `DD_PROFILING_EXPERIMENTAL_HEAP_ENABLED` environment variable as a boolean, otherwise `false`
            option :experimental_heap_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_EXPERIMENTAL_HEAP_ENABLED"
              o.default false
            end

            # Can be used to enable/disable the collection of heap size profiles.
            #
            # This feature is in preview and by default is enabled whenever heap profiling is enabled.
            #
            # @warn Heap size profiling depends on allocation and heap profiling, so they must be enabled as well.
            #
            # @default `DD_PROFILING_EXPERIMENTAL_HEAP_SIZE_ENABLED` environment variable as a boolean, otherwise it
            # follows the value of `experimental_heap_enabled`.
            option :experimental_heap_size_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_EXPERIMENTAL_HEAP_SIZE_ENABLED"
              o.default true # This gets ANDed with experimental_heap_enabled in the profiler component.
            end

            # Can be used to configure the heap sampling rate: a heap sample will be collected for every x allocation
            # samples.
            #
            # The higher the value, the less accuracy in heap tracking but the smaller the overhead.
            #
            # If you needed to tweak this, please tell us why on <https://github.com/DataDog/dd-trace-rb/issues/new>,
            # so we can fix it!
            #
            # The effective heap sampling rate in terms of allocations (not allocation samples) can be calculated via
            # effective_heap_sample_rate = allocation_sample_rate * heap_sample_rate.
            #
            # @default `DD_PROFILING_EXPERIMENTAL_HEAP_SAMPLE_RATE` environment variable, otherwise `1`.
            option :experimental_heap_sample_rate do |o|
              o.type :int
              o.env "DD_PROFILING_EXPERIMENTAL_HEAP_SAMPLE_RATE"
              o.default 1
            end

            # Can be used to disable checking which version of `libmysqlclient` is being used by the `mysql2` gem.
            #
            # This setting is only used when the `mysql2` gem is installed.
            #
            # @default `DD_PROFILING_SKIP_MYSQL2_CHECK` environment variable, otherwise `false`
            option :skip_mysql2_check do |o|
              o.type :bool
              o.env "DD_PROFILING_SKIP_MYSQL2_CHECK"
              o.default false
            end

            # DEV-3.0: Remove `timeline_enabled` option
            option :timeline_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_TIMELINE_ENABLED"
              o.default true
              o.after_set do |_, _, precedence|
                unless precedence == Datadog::Core::Configuration::Option::Precedence::DEFAULT
                  Core.log_deprecation(key: :timeline_enabled) do
                    "The profiling.advanced.timeline_enabled setting has been deprecated for removal and no longer does anything. " \
                      "Please remove it from your Datadog.configure block and do not set DD_PROFILING_TIMELINE_ENABLED."
                  end
                end
              end
            end

            # The profiler gathers data by sending `SIGPROF` unix signals to Ruby application threads.
            #
            # Sending `SIGPROF` is a common profiling approach, and may cause system calls from native
            # extensions/libraries to be interrupted with a system
            # [EINTR error code.](https://man7.org/linux/man-pages/man7/signal.7.html#:~:text=Interruption%20of%20system%20calls%20and%20library%20functions%20by%20signal%20handlers)
            # Rarely, native extensions or libraries called by them may have missing or incorrect error handling for the
            # `EINTR` error code.
            #
            # The "no signals" workaround, when enabled, enables an alternative mode for the profiler where it does not
            # send `SIGPROF` unix signals. The downside of this approach is that the profiler data will have lower
            # quality.
            #
            # This workaround is automatically enabled when gems that are known to have issues handling
            # `EINTR` error codes are detected. If you suspect you may be seeing an issue due to the profiler's use of
            # signals, you can try manually enabling this mode as a fallback.
            # Please also report these issues to us on <https://github.com/DataDog/dd-trace-rb/issues/new>, so we can
            # work with the gem authors to fix them!
            #
            # @default `DD_PROFILING_NO_SIGNALS_WORKAROUND_ENABLED` environment variable as a boolean, otherwise `:auto`
            option :no_signals_workaround_enabled do |o|
              o.env "DD_PROFILING_NO_SIGNALS_WORKAROUND_ENABLED"
              o.default :auto
              o.env_parser do |value|
                if value
                  value = value.strip.downcase
                  ["true", "1"].include?(value)
                end
              end
            end

            # The profiler gathers data by sending `SIGPROF` unix signals to Ruby application threads.
            #
            # We've discovered that this can trigger a bug in a number of Ruby APIs in the `Dir` class, as
            # described in https://bugs.ruby-lang.org/issues/20586 .
            # This was fixed for Ruby 3.4+, and this setting is a no-op for those versions.
            #
            # @default `DD_PROFILING_DIR_INTERRUPTION_WORKAROUND_ENABLED` environment variable as a boolean,
            # otherwise `true`
            option :dir_interruption_workaround_enabled do |o|
              o.env "DD_PROFILING_DIR_INTERRUPTION_WORKAROUND_ENABLED"
              o.type :bool
              o.default true
            end

            # The profiler gathers data by sending `SIGPROF` unix signals to Ruby application threads.
            #
            # When using `Kernel#exec` on Linux, it can happen that a signal sent before calling `exec` arrives after
            # the new process is running, causing it to fail with the `Profiling timer expired` error message.
            # To avoid this, the profiler installs a monkey patch on `Kernel#exec` to stop profiling before actually
            # calling `exec`.
            # This monkey patch is available for Ruby 2.7+; let us know if you need it on earlier Rubies.
            # For more details see https://github.com/DataDog/dd-trace-rb/issues/5101 .
            #
            # @default `DD_PROFILING_SHUTDOWN_ON_EXEC_ENABLED` environment variable as a boolean,
            # otherwise `true`
            option :shutdown_on_exec_enabled do |o|
              o.env "DD_PROFILING_SHUTDOWN_ON_EXEC_ENABLED"
              o.type :bool
              o.default true
            end

            # Configures how much wall-time overhead the profiler targets. The profiler will dynamically adjust the
            # interval between samples it takes so as to try and maintain the property that it spends no longer than
            # this amount of wall-clock time profiling. For example, with the default value of 2%, the profiler will
            # try and cause no more than 1.2 seconds per minute of overhead. Decreasing this value will reduce the
            # accuracy of the data collected. Increasing will impact the application.
            #
            # We do not recommend tweaking this value.
            #
            # This value should be a percentage i.e. a number between 0 and 100, not 0 and 1.
            #
            # @default `DD_PROFILING_OVERHEAD_TARGET_PERCENTAGE` as a float, otherwise 2.0
            option :overhead_target_percentage do |o|
              o.type :float
              o.env "DD_PROFILING_OVERHEAD_TARGET_PERCENTAGE"
              o.default 2.0
            end

            # Controls how often the profiler reports data, in seconds. Cannot be lower than 60 seconds.
            #
            # We do not recommend tweaking this value.
            #
            # @default `DD_PROFILING_UPLOAD_PERIOD` environment variable, otherwise 60
            option :upload_period_seconds do |o|
              o.type :int
              o.env "DD_PROFILING_UPLOAD_PERIOD"
              o.default 60
            end

            # DEV-3.0: Remove `experimental_crash_tracking_enabled` option
            option :experimental_crash_tracking_enabled do |o|
              o.after_set do |_, _, precedence|
                unless precedence == Datadog::Core::Configuration::Option::Precedence::DEFAULT
                  Core.log_deprecation(key: :experimental_crash_tracking_enabled) do
                    "The profiling.advanced.experimental_crash_tracking_enabled setting has been deprecated for removal " \
                    "and no longer does anything. Please remove it from your Datadog.configure block."
                  end
                end
              end
            end

            # @deprecated Use {:gvl_enabled} instead.
            option :preview_gvl_enabled do |o|
              o.type :bool
              o.default false
              o.after_set do |_, _, precedence|
                unless precedence == Datadog::Core::Configuration::Option::Precedence::DEFAULT
                  Datadog.logger.warn(
                    "The profiling.advanced.preview_gvl_enabled setting has been deprecated for removal and " \
                    "no longer does anything. Please remove it from your Datadog.configure block. " \
                    "GVL profiling is now controlled by the profiling.advanced.gvl_enabled setting instead.",
                  )
                end
              end
            end

            # Controls GVL profiling. This will show when threads are waiting for GVL in the timeline view.
            #
            # This feature requires Ruby 3.2+.
            #
            # @default `DD_PROFILING_GVL_ENABLED` environment variable as a boolean, otherwise `true`
            option :gvl_enabled do |o|
              o.type :bool
              # Note: Deprecated alias (DD_PROFILING_PREVIEW_GVL_ENABLED) defined in supported-configurations.json
              o.env "DD_PROFILING_GVL_ENABLED"
              o.default true
            end

            # Controls the smallest time period the profiler will report a thread waiting for the GVL.
            #
            # The default value was set to minimize overhead. Periods smaller than the set value will not be reported (e.g.
            # the thread will be reported as whatever it was doing before it waited for the GVL).
            #
            # We do not recommend setting this to less than 1ms. Tweaking this value can increase application latency and
            # memory use.
            #
            # @default 10_000_000 (10ms)
            option :waiting_for_gvl_threshold_ns do |o|
              o.type :int
              o.default 10_000_000
            end

            # Controls if the profiler should attempt to read context from the otel library
            # Reading span context directly from OpenTelemetry requires `opentelemetry-api` 1.5 or later.
            #
            # @default false
            option :preview_otel_context_enabled do |o|
              o.env "DD_PROFILING_PREVIEW_OTEL_CONTEXT_ENABLED"
              o.default false
              o.env_parser do |value|
                if value
                  value = value.strip.downcase
                  if ["only", "both"].include?(value)
                    value
                  elsif ["true", "1"].include?(value)
                    "both"
                  else
                    "false"
                  end
                end
              end
              o.setter do |value|
                if value == true
                  :both
                elsif ["only", "both", :only, :both].include?(value)
                  value.to_sym
                else
                  false
                end
              end
            end

            # Controls if the heap profiler should attempt to clean young objects after GC, rather than just at
            # serialization time. This lowers memory usage and high percentile latency.
            #
            # Only has effect when used together with `gc_enabled: true` and `experimental_heap_enabled: true`.
            #
            # @default true
            option :heap_clean_after_gc_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_HEAP_CLEAN_AFTER_GC_ENABLED"
              o.default true
            end

            # Controls if the profiler should use native filenames for frames in stack traces for functions implemented using
            # native code. Setting to `false` will make the profiler fall back to default Ruby stack trace behavior (only show .rb files).
            #
            # @default true
            option :native_filenames_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_NATIVE_FILENAMES_ENABLED"
              o.default true
            end

            # Controls if the profiler should sample directly from the signal handler.
            # Sampling directly from the signal handler improves accuracy of the data collected.
            #
            # We recommend using this setting with Ruby 3.2.5+ / Ruby 3.3.4+ and above
            # as they include additional safety measures added in https://github.com/ruby/ruby/pull/11036.
            # We have not validated it thoroughly with earlier versions, but in practice it should work on Ruby 3.0+
            # (the key change was https://github.com/ruby/ruby/pull/3296).
            #
            # Enabling this on Ruby 2 is not recommended as it may cause VM crashes and/or incorrect data.
            #
            # @default true on Ruby 3.2.5+ / Ruby 3.3.4+, false on older Rubies
            option :sighandler_sampling_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_SIGHANDLER_SAMPLING_ENABLED"
              o.default do
                RubyVersion.is?(">= 3.2.5") && !RubyVersion.is?(">= 3.3", "< 3.3.4")
              end
            end

            # Experimental: Controls the CPU sampling interval in milliseconds. This sets how often the profiler
            # attempts to take a CPU sample. Valid values are 1 to 10.
            #
            # Lower values increase accuracy but also increase overhead. If you need to reduce profiler overhead,
            # use the `overhead_target_percentage` setting instead.
            #
            # @warn This setting is experimental and may be removed or changed in future versions.
            #
            # # No config via environment variable yet
            # @default 10
            option :experimental_cpu_sampling_interval_ms do |o|
              o.type :int
              o.default 10
            end

            # Fallback to system dns instead of using libdatadog built-in resolver.
            #
            # @default `DD_PROFILING_EXPERIMENTAL_USE_SYSTEM_DNS` environment variable as a boolean, otherwise `true`
            option :experimental_use_system_dns do |o|
              o.type :bool
              o.env "DD_PROFILING_EXPERIMENTAL_USE_SYSTEM_DNS"
              o.default true
            end

            # Whether the profiler samples include the class/module name in stack frames, like `Foo::Bar#baz`, or not (`baz`)
            #
            # @default `DD_PROFILING_EXPERIMENTAL_SHOW_CLASSES_ENABLED` environment variable as a boolean, otherwise `true`
            option :experimental_show_classes_enabled do |o|
              o.type :bool
              o.env "DD_PROFILING_EXPERIMENTAL_SHOW_CLASSES_ENABLED"
              # Keep in sync with latest_show_classes in collectors_thread_context.c
              o.default true
            end
          end

          # @public_api
          settings :upload do
            # Network timeout for reporting profiling data to Datadog.
            #
            # @default `DD_PROFILING_UPLOAD_TIMEOUT` environment variable, otherwise `30.0`
            option :timeout_seconds do |o|
              o.type :float
              o.env Profiling::Ext::ENV_UPLOAD_TIMEOUT
              o.default 30.0
            end
          end
        end

        # [Runtime Metrics](https://docs.datadoghq.com/tracing/runtime_metrics/)
        # are StatsD metrics collected by the tracer to gain additional insights into an application's performance.
        # @public_api
        settings :runtime_metrics do
          # Enable runtime metrics.
          # @default `DD_RUNTIME_METRICS_ENABLED` environment variable, otherwise `false`
          # @return [Boolean]
          option :enabled do |o|
            o.env Core::Runtime::Ext::Metrics::ENV_ENABLED
            o.default false
            o.type :bool
          end

          # Enable the `runtime.ruby.class_count` metric.
          # Counting classes walks the whole Ruby heap while holding the GVL, so its cost grows with heap size.
          # @default `DD_RUNTIME_METRICS_CLASS_COUNT_ENABLED` environment variable, otherwise `false`
          # @return [Boolean]
          option :class_count_enabled do |o|
            o.type :bool
            o.env "DD_RUNTIME_METRICS_CLASS_COUNT_ENABLED"
            o.default false
          end

          option :experimental_runtime_id_enabled do |o|
            o.type :bool
            # Note: Alias (DD_TRACE_EXPERIMENTAL_RUNTIME_ID_ENABLED) defined in supported-configurations.json
            o.env "DD_RUNTIME_METRICS_RUNTIME_ID_ENABLED"
            o.default false
          end

          option :opts, default: {}, type: :hash
          option :statsd
        end

        # The `service` tag in Datadog. Use it to group related traces into a service.
        # @see https://docs.datadoghq.com/getting_started/tagging/unified_service_tagging
        # @default `DD_SERVICE` environment variable, otherwise the program name (e.g. `'ruby'`, `'rails'`, `'pry'`)
        # @return [String]
        option :service do |o|
          o.type :string, nilable: true

          # NOTE: service also gets set as a side effect of tags. See the WORKAROUND note in #initialize for details.
          # Note: Alias (OTEL_SERVICE_NAME) defined in supported-configurations.json
          o.env Core::Environment::Ext::ENV_SERVICE
          o.default Core::Environment::Ext::FALLBACK_SERVICE_NAME

          o.after_set do |service_name|
            Core::Environment::Process.set_service(service_name, user_configured: !using_default?(:service))
          end

          # There's a few cases where we don't want to use the fallback service name, so this helper allows us to get a
          # nil instead so that one can do
          # nice_service_name = Datadog.configuration.service_without_fallback || nice_service_name_default
          o.helper(:service_without_fallback) do
            service_name = service
            service_name unless using_default?(:service)
          end
        end

        # The Datadog site host to send data to.
        # By default, data is sent to the Datadog US site: `app.datadoghq.com`.
        #
        # If your organization is on another site, you must update this value to the new site.
        #
        # For internal use only.
        #
        # @see https://docs.datadoghq.com/agent/troubleshooting/site/
        # @default `DD_SITE` environment variable, otherwise `nil` which sends data to `app.datadoghq.com`
        # @return [String,nil]
        option :site do |o|
          o.type :string, nilable: true
          o.env Core::Environment::Ext::ENV_SITE
        end

        # Default tags
        #
        # These tags are used by all Datadog products, when applicable.
        # e.g. trace spans, profiles, etc.
        # @default `DD_TAGS` environment variable (in the format `'tag1:value1,tag2:value2'`), otherwise `{}`
        # @return [Hash<String,String>]
        option :tags do |o|
          o.type :hash, nilable: true
          # Note: Alias (OTEL_RESOURCE_ATTRIBUTES) defined in supported-configurations.json
          o.env Core::Environment::Ext::ENV_TAGS
          o.env_parser do |env_value, env_name|
            pairs = if env_name == Core::Environment::Ext::ENV_OTEL_RESOURCE_ATTRIBUTES
              # OpenTelemetry format: `key1=value1,key2=value2`. Any malformed member discards the whole value.
              members = env_value.split(",", -1).map(&:strip)

              pairs = []
              members.each_with_index do |member, index|
                reason = if member.empty? then "is empty"
                elsif !member.include?("=") then "has no '='"
                elsif member.count("=") > 1 then "has more than one '='"
                elsif member.start_with?("=") then "has an empty key"
                end

                if reason
                  # The global configuration is still being built here, so Datadog.logger would recurse into this option.
                  Datadog.config_init_logger.warn(
                    "#{env_name} ignored: member #{index + 1} #{reason}. " \
                    "No resource attributes from this variable were applied.",
                  )
                  pairs = nil
                  break
                end

                pairs << member.split("=", 2).map(&:strip)
              end
              # nil keeps the option unset, so lower-precedence sources still apply
              next if pairs.nil?

              pairs
            else
              # Datadog format: key-value pairs are delimited by ':' OR '=', and pairs are separated by commas,
              # or by whitespace when there is no comma.
              tags = env_value.split(env_value.include?(",") ? "," : " ")
              tags.map(&:strip).reject(&:empty?).map do |tag|
                key, val = tag.split(/[:=]/, 2).map(&:strip)
                [key, val || ""]
              end
            end

            result = {}
            pairs.each do |key, val|
              # Map OpenTelemetry semantic attributes to Datadog tags.
              # `deployment.environment.name` wins over `deployment.environment`, whatever their order.
              case key.downcase
              when "deployment.environment.name" then result["env"] = val
              when "deployment.environment" then result["env"] = val unless result.key?("env")
              when "service.version" then result["version"] = val
              when "service.name" then result["service"] = val
              else result[key] = val unless key.empty?
              end
            end
            result
          end
          o.setter do |new_value, old_value|
            raw_tags = new_value || {}

            env_value = env
            version_value = version
            service_name = service_without_fallback

            # Override tags if defined
            raw_tags[Core::Environment::Ext::TAG_ENV] = env_value unless env_value.nil?
            raw_tags[Core::Environment::Ext::TAG_VERSION] = version_value unless version_value.nil?

            # Coerce keys to strings
            string_tags = raw_tags.collect { |k, v| [k.to_s, v] }.to_h

            # Cross-populate tag values with other settings
            if env_value.nil? && string_tags.key?(Core::Environment::Ext::TAG_ENV)
              self.env = string_tags[Core::Environment::Ext::TAG_ENV]
            end

            if version_value.nil? && string_tags.key?(Core::Environment::Ext::TAG_VERSION)
              self.version = string_tags[Core::Environment::Ext::TAG_VERSION]
            end

            if service_name.nil? && string_tags.key?(Core::Environment::Ext::TAG_SERVICE)
              self.service = string_tags[Core::Environment::Ext::TAG_SERVICE]
            end

            # Merge with previous tags
            (old_value || {}).merge(string_tags)
          end
        end

        # Deprecated and no longer does anything.
        # This gem already takes care to not be affected by timecop.
        # DEV-3.0: Remove `time_now_provider` option
        option :time_now_provider do |o|
          o.default_proc { Datadog::Core::Utils::Time.now }
          o.type :proc
          o.after_set do |_, _, precedence|
            unless precedence == Datadog::Core::Configuration::Option::Precedence::DEFAULT
              unless defined?(Datadog::CI) # the datadog-ci gem needs to work with any datadog gem version and not warn
                Core.log_deprecation(key: :time_now_provider) do
                  "The time_now_provider setting has been deprecated for removal " \
                    "and no longer does anything. Please remove it from your Datadog.configure block. " \
                    "The datadog gem always uses the real non-mocked time, even when the timecop gem monkey-patches Time."
                end
              end
            end
          end
        end

        # Deprecated and no longer does anything.
        # This gem already takes care to not be affected by timecop.
        # DEV-3.0: Remove `get_time_provider` option
        option :get_time_provider do |o|
          o.default_proc { |unit = :float_second| Datadog::Core::Utils::Time.get_time(unit) }
          o.type :proc
          o.after_set do |_, _, precedence|
            unless precedence == Datadog::Core::Configuration::Option::Precedence::DEFAULT
              unless defined?(Datadog::CI) # the datadog-ci gem needs to work with any datadog gem version and not warn
                Core.log_deprecation(key: :get_time_provider) do
                  "The get_time_provider setting has been deprecated for removal " \
                    "and no longer does anything. Please remove it from your Datadog.configure block. " \
                    "The datadog gem always uses the real non-mocked time, even when the timecop gem monkey-patches Process.clock_gettime."
                end
              end
            end
          end
        end

        # The `version` tag in Datadog. Use it to enable [Deployment Tracking](https://docs.datadoghq.com/tracing/deployment_tracking/).
        # @see https://docs.datadoghq.com/getting_started/tagging/unified_service_tagging
        # @default `DD_VERSION` environment variable, otherwise `nils`
        # @return [String,nil]
        option :version do |o|
          # NOTE: version also gets set as a side effect of tags. See the WORKAROUND note in #initialize for details.
          o.type :string, nilable: true
          o.env Core::Environment::Ext::ENV_VERSION
        end

        # Client-side telemetry configuration
        # @public_api
        settings :telemetry do
          # Whether the bundled Ruby gems as reported through telemetry.
          #
          # @default `DD_TELEMETRY_DEPENDENCY_COLLECTION_ENABLED` environment variable, otherwise `true`.
          # @return [Boolean]
          option :dependency_collection do |o|
            o.type :bool
            o.env Core::Telemetry::Ext::ENV_DEPENDENCY_COLLECTION
            o.default true
          end

          # Enable telemetry collection. This allows telemetry events to be emitted to the telemetry API.
          #
          # @default `DD_INSTRUMENTATION_TELEMETRY_ENABLED` environment variable, otherwise `true`.
          #   Can be disabled as documented [here](https://docs.datadoghq.com/tracing/configure_data_security/#telemetry-collection).
          #   By default, telemetry is disabled in development environments.
          # @return [Boolean]
          option :enabled do |o|
            o.env Core::Telemetry::Ext::ENV_ENABLED
            o.default do
              if Datadog::Core::Environment::Execution.development?
                Datadog.logger.debug do
                  "Development environment detected, disabling Telemetry. " \
                    "You can enable it with DD_INSTRUMENTATION_TELEMETRY_ENABLED=true."
                end
                false
              else
                true
              end
            end
            o.type :bool
          end

          # Enable agentless mode for telemetry: submit telemetry events directly to the intake without Datadog Agent.
          #
          # @return [Boolean]
          # @!visibility private
          option :agentless_enabled do |o|
            o.type :bool
            o.default false
          end

          # Overrides agentless telemetry URL. To be used internally for testing purposes only.
          #
          # @default `DD_TELEMETRY_AGENTLESS_URL` environment variable, otherwise `nil`.
          # @return [String]
          # @!visibility private
          option :agentless_url_override do |o|
            o.type :string, nilable: true
            o.env Core::Telemetry::Ext::ENV_AGENTLESS_URL_OVERRIDE
          end

          # Enable metrics collection for telemetry. Metrics collection only works when telemetry is enabled and
          # metrics are enabled.
          # @default `DD_TELEMETRY_METRICS_ENABLED` environment variable, otherwise `true`.
          # @return [Boolean]
          option :metrics_enabled do |o|
            o.type :bool
            o.env Core::Telemetry::Ext::ENV_METRICS_ENABLED
            o.default true
          end

          # The interval in seconds when telemetry must be sent.
          #
          # This method is used internally, for testing purposes only.
          #
          # @default `DD_TELEMETRY_HEARTBEAT_INTERVAL` environment variable, otherwise `60`.
          # @return [Float]
          # @!visibility private
          option :heartbeat_interval_seconds do |o|
            o.type :float
            o.env Core::Telemetry::Ext::ENV_HEARTBEAT_INTERVAL
            o.default 60.0
          end

          # The interval in seconds when extended heartbeat must be sent.
          #
          # This method is used internally, for testing purposes only.
          #
          # @default `DD_TELEMETRY_EXTENDED_HEARTBEAT_INTERVAL` environment variable, otherwise `86400`.
          # @return [Integer]
          # @!visibility private
          option :extended_heartbeat_interval_seconds do |o|
            o.type :int
            o.env Core::Telemetry::Ext::ENV_EXTENDED_HEARTBEAT_INTERVAL
            o.default 86400
          end

          # The interval in seconds when telemetry metrics are aggregated.
          # Should be a denominator of `heartbeat_interval_seconds`.
          #
          # This method is used internally, for testing purposes only.
          # @default `DD_TELEMETRY_METRICS_AGGREGATION_INTERVAL` environment variable, otherwise `10`.
          # @return [Float]
          # @!visibility private
          option :metrics_aggregation_interval_seconds do |o|
            o.type :float
            o.env Core::Telemetry::Ext::ENV_METRICS_AGGREGATION_INTERVAL
            o.default 10.0
          end

          # The install id of the application.
          #
          # This method is used internally, by library injection.
          #
          # @default `DD_INSTRUMENTATION_INSTALL_ID` environment variable, otherwise `nil`.
          # @return [String,nil]
          # @!visibility private
          option :install_id do |o|
            o.type :string, nilable: true
            o.env Core::Telemetry::Ext::ENV_INSTALL_ID
          end

          # The install type of the application.
          #
          # This method is used internally, by library injection.
          #
          # @default `DD_INSTRUMENTATION_INSTALL_TYPE` environment variable, otherwise `nil`.
          # @return [String,nil]
          # @!visibility private
          option :install_type do |o|
            o.type :string, nilable: true
            o.env Core::Telemetry::Ext::ENV_INSTALL_TYPE
          end

          # The install time of the application.
          #
          # This method is used internally, by library injection.
          #
          # @default `DD_INSTRUMENTATION_INSTALL_TIME` environment variable, otherwise `nil`.
          # @return [String,nil]
          # @!visibility private
          option :install_time do |o|
            o.type :string, nilable: true
            o.env Core::Telemetry::Ext::ENV_INSTALL_TIME
          end

          # Telemetry shutdown timeout in seconds
          #
          # @!visibility private
          option :shutdown_timeout_seconds do |o|
            o.type :float
            o.default 1.0
          end

          # Enable log collection for telemetry. Log collection only works when telemetry is enabled and
          # logs are enabled.
          # @default `DD_TELEMETRY_LOG_COLLECTION_ENABLED` environment variable, otherwise `true`.
          # @return [Boolean]
          option :log_collection_enabled do |o|
            o.type :bool
            o.env Core::Telemetry::Ext::ENV_LOG_COLLECTION
            o.default true
          end

          # For internal use only.
          # Enables telemetry debugging through the Datadog platform.
          #
          # @default `false`.
          # @return [Boolean]
          option :debug do |o|
            o.type :bool
            o.default false
          end
        end

        # Remote configuration
        # @public_api
        settings :remote do
          # Enable remote configuration. This allows fetching of remote configuration for live updates.
          #
          # @default `DD_REMOTE_CONFIGURATION_ENABLED` environment variable, otherwise `true`.
          #   By default, remote configuration is disabled in development environments.
          # @return [Boolean]
          option :enabled do |o|
            o.env Core::Remote::Ext::ENV_ENABLED
            o.default do
              if Datadog::Core::Environment::Execution.development?
                Datadog.logger.debug do
                  "Development environment detected, disabling Remote Configuration. " \
                    "You can enable it with DD_REMOTE_CONFIGURATION_ENABLED=true."
                end
                false
              else
                true
              end
            end
            o.type :bool
          end

          # Tune remote configuration polling interval.
          # This is a private setting. Do not use outside of Datadog. It might change at any point in time.
          #
          # @default `DD_REMOTE_CONFIG_POLL_INTERVAL_SECONDS` environment variable, otherwise `5.0` seconds.
          # @return [Float]
          # @!visibility private
          option :poll_interval_seconds do |o|
            o.env Core::Remote::Ext::ENV_POLL_INTERVAL_SECONDS
            o.type :float
            o.default 5.0
          end

          # Tune remote configuration boot timeout.
          # Early operations such as requests are blocked until RC is ready. In
          # order to not block the application indefinitely a timeout is
          # enforced allowing requests to proceed with the local configuration.
          #
          # @default `DD_REMOTE_CONFIG_BOOT_TIMEOUT` environment variable, otherwise `1.0` seconds.
          # @return [Float]
          option :boot_timeout_seconds do |o|
            o.env Core::Remote::Ext::ENV_BOOT_TIMEOUT_SECONDS
            o.type :float
            o.default 1.0
          end

          # Declare service name to bind to remote configuration. Use when
          # DD_SERVICE does not match the correct integration for which remote
          # configuration applies.
          #
          # @default `nil`.
          # @return [String,nil]
          option :service
        end

        settings :crashtracking do
          # Enables reporting of information when Ruby VM crashes.
          option :enabled do |o|
            o.type :bool
            o.default true
            o.env "DD_CRASHTRACKING_ENABLED"
          end
        end

        # Enable process tags propagation such that payloads like spans contain the process tag.
        #
        # @default `DD_EXPERIMENTAL_PROPAGATE_PROCESS_TAGS_ENABLED` environment variable, otherwise `true`
        # @return [Boolean]
        option :experimental_propagate_process_tags_enabled do |o|
          o.env "DD_EXPERIMENTAL_PROPAGATE_PROCESS_TAGS_ENABLED"
          o.default true
          o.type :bool
        end

        # Tracer specific configuration starting with APM (e.g. DD_APM_TRACING_ENABLED).
        # @public_api
        settings :apm do
          # Tracing as a transport
          # @public_api
          settings :tracing do
            # Enables tracing as transport.
            # Disabling it will set sampling priority to -1 (FORCE_DROP) on most traces,
            # (which tells to the agent to drop these traces)
            # except heartbeat ones (1 per minute) and manually kept ones (sampling priority to 2) (e.g. appsec events)
            #
            # This is different than `DD_TRACE_ENABLED`, which completely disables tracing (sends no trace at all),
            # while this will send heartbeat traces (1 per minute) so that the service is considered alive in the backend.
            #
            # @default `DD_APM_TRACING_ENABLED` environment variable, otherwise `true`
            # @return [Boolean]
            option :enabled do |o|
              o.env Configuration::Ext::APM::ENV_TRACING_ENABLED
              o.default true
              o.type :bool
            end
          end
        end

        # TODO: Tracing should manage its own settings.
        #       Keep this extension here for now to keep things working.
        extend Datadog::Tracing::Configuration::Settings

        extend Datadog::OpenTelemetry::Configuration::Settings
      end
      # standard:enable Metrics/BlockLength
    end
  end
end

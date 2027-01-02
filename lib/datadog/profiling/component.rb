# frozen_string_literal: true

require_relative "../core/telemetry/logger"
require_relative "../core/utils/only_once"

module Datadog
  module Profiling
    # Responsible for wiring up the Profiler for execution
    module Component
      # Remote configuration can rebuild the profiler many times, and reports the reason itself.
      UNSUPPORTED_WARNING_ONLY_ONCE = Core::Utils::OnlyOnce.new

      # Passing in a `nil` tracer is supported and will disable the following profiling features:
      # * Profiling in the trace viewer, as well as scoping a profile down to a span
      # * Endpoint aggregation in the profiler UX, including normalization (resource per endpoint call)
      def self.build_profiler_component(settings:, agent_settings:, optional_tracer:, logger:) # rubocop:disable Metrics/MethodLength
        # Workaround for weird dependency direction: the Core::Configuration::Components class currently has a
        # dependency on individual products, in this case the Profiler.
        # (Note "currently": in the future we want to change this so core classes don't depend on specific products)
        #
        # If the current file included a `require 'datadog/profiler'` at its beginning, we would generate circular
        # requires when used from profiling:
        #
        # datadog/profiling
        #     └─requires─> datadog/core
        #                      └─requires─> datadog/core/configuration/components
        #                                       └─requires─> datadog/profiling       # Loop!
        #
        # ...thus in #1998 we removed such a require.
        #
        # On the other hand, if datadog/core is loaded by a different product and no general `require 'datadog'` is
        # done, then profiling may not be loaded, and thus to avoid this issue we do a require here (which is a
        # no-op if profiling is already loaded).
        require_relative "../profiling"

        return [nil, {profiling_enabled: false}, nil] unless settings.profiling.enabled

        unsupported_reason = Profiling.unsupported_reason
        if unsupported_reason
          unsupported_message = "Profiling was requested but is not supported, profiling disabled: #{unsupported_reason}"
          # Tell users who expected profiling to be enabled
          UNSUPPORTED_WARNING_ONLY_ONCE.run { logger.warn(unsupported_message) }
          return [nil, {profiling_enabled: false}, unsupported_message]
        end

        # Activate forking extensions
        Profiling::Tasks::Setup.new.run

        # NOTE: Please update the Initialization section of ProfilingDevelopment.md with any changes to this method

        no_signals_workaround_enabled = no_signals_workaround_enabled?(settings, logger)
        allocation_profiling_enabled = enable_allocation_profiling?(settings, logger)
        heap_sample_every = get_heap_sample_every(settings)
        heap_profiling_enabled = enable_heap_profiling?(settings, allocation_profiling_enabled, heap_sample_every, logger)
        heap_size_profiling_enabled = enable_heap_size_profiling?(settings, heap_profiling_enabled, logger)

        overhead_target_percentage = valid_overhead_target(settings.profiling.advanced.overhead_target_percentage, logger)
        upload_period_seconds = [60, settings.profiling.advanced.upload_period_seconds].max
        cpu_sampling_interval_ms =
          valid_cpu_sampling_interval(settings.profiling.advanced.experimental_cpu_sampling_interval_ms, logger)
        max_frames = valid_max_frames(settings.profiling.advanced.max_frames, logger)

        recorder = Datadog::Profiling::StackRecorder.new(
          alloc_samples_enabled: allocation_profiling_enabled,
          heap_samples_enabled: heap_profiling_enabled,
          heap_size_enabled: heap_size_profiling_enabled,
          heap_sample_every: heap_sample_every,
          heap_clean_after_gc_enabled: settings.profiling.advanced.heap_clean_after_gc_enabled,
        )
        thread_context_collector = build_thread_context_collector(settings, recorder, optional_tracer, max_frames)
        worker = Datadog::Profiling::Collectors::CpuAndWallTimeWorker.new(
          gc_profiling_enabled: enable_gc_profiling?(settings, logger),
          no_signals_workaround_enabled: no_signals_workaround_enabled,
          thread_context_collector: thread_context_collector,
          dynamic_sampling_rate_overhead_target_percentage: overhead_target_percentage,
          allocation_profiling_enabled: allocation_profiling_enabled,
          allocation_counting_enabled: settings.profiling.advanced.allocation_counting_enabled,
          gvl_profiling_enabled: enable_gvl_profiling?(settings, logger),
          # Default is version-gated in settings.rb; manual overrides on < 3.0 are left unguarded (see no_signals_workaround_enabled?).
          sighandler_sampling_enabled: settings.profiling.advanced.sighandler_sampling_enabled,
          cpu_sampling_interval_ms: cpu_sampling_interval_ms,
          waiting_for_gvl_threshold_ns: settings.profiling.advanced.waiting_for_gvl_threshold_ns,
        )

        internal_metadata = {
          no_signals_workaround_enabled: no_signals_workaround_enabled,
          heap_sample_every: heap_sample_every,
        }.freeze

        exporter = build_profiler_exporter(settings, worker, internal_metadata: internal_metadata)
        transport = build_profiler_transport(settings, agent_settings)
        scheduler = Profiling::Scheduler.new(exporter: exporter, transport: transport, interval: upload_period_seconds)
        profiler = Profiling::Profiler.new(worker: worker, scheduler: scheduler)

        if dir_interruption_workaround_enabled?(settings, no_signals_workaround_enabled)
          Datadog::Profiling::Ext::DirMonkeyPatches.apply!
        end

        if can_apply_exec_monkey_patch?(settings)
          Datadog::Profiling::Ext::ExecMonkeyPatch.apply!
        end

        [profiler, {profiling_enabled: true}]
      rescue Exception => e # rubocop:disable Lint/RescueException
        failure_message = "Failed to initialize profiling: #{e.class}: #{e.message}"
        logger.warn { "#{failure_message} Location: #{Array(e.backtrace).first}" }
        Datadog::Core::Telemetry::Logger.report(e, description: "Failed to initialize profiling")

        [nil, {profiling_enabled: false}, failure_message]
      end

      private_class_method def self.build_thread_context_collector(settings, recorder, optional_tracer, max_frames)
        Datadog::Profiling::Collectors::ThreadContext.new(
          recorder: recorder,
          max_frames: max_frames,
          tracer: optional_tracer,
          endpoint_collection_enabled: settings.profiling.advanced.endpoint.collection.enabled,
          otel_context_enabled: settings.profiling.advanced.preview_otel_context_enabled,
          native_filenames_enabled: settings.profiling.advanced.native_filenames_enabled,
          show_classes: settings.profiling.advanced.experimental_show_classes_enabled,
        )
      end

      private_class_method def self.build_profiler_exporter(settings, worker, internal_metadata:)
        info_collector = Profiling::Collectors::Info.new(settings)
        code_provenance_collector =
          (Profiling::Collectors::CodeProvenance.new if settings.profiling.advanced.code_provenance_enabled)

        Profiling::Exporter.new(
          worker: worker,
          info_collector: info_collector,
          code_provenance_collector: code_provenance_collector,
          internal_metadata: internal_metadata,
        )
      end

      private_class_method def self.build_profiler_transport(settings, agent_settings)
        settings.profiling.exporter.transport ||
          Profiling::HttpTransport.new(
            agent_settings: agent_settings,
            site: settings.site,
            api_key: settings.api_key,
            upload_timeout_seconds: settings.profiling.upload.timeout_seconds,
            use_system_dns: settings.profiling.advanced.experimental_use_system_dns,
          )
      end

      private_class_method def self.enable_gc_profiling?(settings, logger)
        return false unless settings.profiling.advanced.gc_enabled

        # SEVERE - Only with Ractors
        # On Ruby versions 3.0 (all), 3.1.0 to 3.1.3, and 3.2.0 to 3.2.2 gc profiling can trigger a VM bug
        # that causes a segmentation fault during garbage collection of Ractors
        # (https://bugs.ruby-lang.org/issues/18464). We don't allow enabling gc profiling on such Rubies.
        # This bug is fixed on Ruby versions 3.1.4, 3.2.3 and 3.3.0.
        if RubyVersion.is?(">= 3", "< 3.1.4") ||
            RubyVersion.is?(">= 3.2", "< 3.2.3")
          logger.warn(
            "Current Ruby version (#{RUBY_VERSION}) has a VM bug where enabling GC profiling would cause " \
            "crashes (https://bugs.ruby-lang.org/issues/18464). GC profiling has been disabled.",
          )
          return false
        elsif RubyVersion.is?(">= 3", "< 4")
          logger.debug(
            "Using Ractors may result in GC profiling unexpectedly " \
            "stopping (https://bugs.ruby-lang.org/issues/19112). Note that this stop has no impact in your " \
            "application stability or performance. This issue is fixed on Ruby 4.",
          )
        end

        true
      end

      private_class_method def self.get_heap_sample_every(settings)
        heap_sample_rate = settings.profiling.advanced.experimental_heap_sample_rate

        raise ArgumentError, "Heap sample rate must be a positive integer. Was #{heap_sample_rate}" if heap_sample_rate <= 0

        heap_sample_rate
      end

      private_class_method def self.enable_allocation_profiling?(settings, logger)
        return false unless settings.profiling.allocation_enabled

        # Allocation sampling is safe and supported on Ruby 2.x, but has a few caveats on Ruby 3.x.

        # SEVERE - All configurations
        # Ruby 3.2.0 to 3.2.2 have a bug in the newobj tracepoint (https://bugs.ruby-lang.org/issues/19482,
        # https://github.com/ruby/ruby/pull/7464) that makes this crash in any configuration. This bug is
        # fixed on Ruby versions 3.2.3 and 3.3.0.
        if RubyVersion.is?(">= 3.2", "< 3.2.3")
          logger.warn(
            "Allocation profiling is not supported in Ruby versions 3.2.0, 3.2.1 and 3.2.2 and will be forcibly " \
            "disabled. This is due to a VM bug that can lead to crashes (https://bugs.ruby-lang.org/issues/19482). " \
            "Other Ruby versions do not suffer from this issue.",
          )
          return false
        end

        # SEVERE - Only with Ractors
        # On Ruby versions 3.0 (all), 3.1.0 to 3.1.3, and 3.2.0 to 3.2.2 allocation profiling can trigger a VM bug
        # that causes a segmentation fault during garbage collection of Ractors
        # (https://bugs.ruby-lang.org/issues/18464). We don't recommend using this feature on such Rubies.
        # This bug is fixed on Ruby versions 3.1.4, 3.2.3 and 3.3.0.
        if RubyVersion.is?(">= 3", "< 3.1.4") ||
            RubyVersion.is?(">= 3.2", "< 3.2.3")
          logger.warn(
            "Current Ruby version (#{RUBY_VERSION}) has a VM bug where enabling allocation profiling while using " \
            "Ractors may cause unexpected issues, including crashes (https://bugs.ruby-lang.org/issues/18464). " \
            "This does not happen if Ractors are not used.",
          )
        # ANNOYANCE - Only with Ractors
        # On all known versions of Ruby 3.x, due to https://bugs.ruby-lang.org/issues/19112, when a ractor gets
        # garbage collected, Ruby will disable all active tracepoints, which this feature internally relies on.
        elsif RubyVersion.is?(">= 3", "< 4")
          logger.debug(
            "Using Ractors may result in allocation profiling " \
            "stopping (https://bugs.ruby-lang.org/issues/19112). Note that this stop has no impact in your " \
            "application stability or performance. This issue is fixed on Ruby 4.",
          )
        end

        logger.debug("Enabled allocation profiling")

        true
      end

      private_class_method def self.enable_heap_profiling?(settings, allocation_profiling_enabled, heap_sample_rate, logger)
        heap_profiling_enabled = settings.profiling.advanced.experimental_heap_enabled

        return false unless heap_profiling_enabled

        if RubyVersion.is?("< 3.1")
          logger.warn(
            "Current Ruby version (#{RUBY_VERSION}) cannot support heap profiling due to VM limitations. " \
            "Please upgrade to Ruby >= 3.1 in order to use this feature. Heap profiling has been disabled.",
          )
          return false
        end

        # Heap profiling tracks live objects using an `ObjectSpace::WeakMap`, which could corrupt its internal
        # state during compaction before these versions (https://bugs.ruby-lang.org/issues/19529).
        if RubyVersion.is?("< 3.1.4") || RubyVersion.is?(">= 3.2", "< 3.2.3")
          logger.warn(
            "Current Ruby version (#{RUBY_VERSION}) cannot support heap profiling due to a VM bug. " \
            "Please upgrade to Ruby >= 3.1.4 or >= 3.2.3 in order to use this feature. " \
            "Heap profiling has been disabled.",
          )
          return false
        end

        unless allocation_profiling_enabled
          logger.warn(
            "Heap profiling was requested but allocation profiling is not enabled. " \
            "Heap profiling has been disabled.",
          )
          return false
        end

        logger.debug("Enabled heap profiling: heap_sample_rate=#{heap_sample_rate}")

        true
      end

      private_class_method def self.enable_heap_size_profiling?(settings, heap_profiling_enabled, logger)
        heap_size_profiling_enabled = settings.profiling.advanced.experimental_heap_size_enabled

        heap_profiling_enabled && heap_size_profiling_enabled
      end

      private_class_method def self.no_signals_workaround_enabled?(settings, logger) # rubocop:disable Metrics/MethodLength
        setting_value = settings.profiling.advanced.no_signals_workaround_enabled

        unless [true, false, :auto].include?(setting_value)
          logger.warn(
            "Ignoring invalid value for profiling no_signals_workaround_enabled setting: #{setting_value.inspect}. " \
            "Valid options are `true`, `false` or (default) `:auto`.",
          )

          setting_value = :auto
        end

        if setting_value == false
          if RubyVersion.is?("< 2.6")
            # Ruby 2.5 has a race when identifying the GVL owner from a signal handler
            # (see main_ractor_gvl_owner in private_vm_api_access.c).
            # Direct stack sampling also has a confirmed crash hazard: vm_push_frame
            # exposes the new frame before initializing it, so a signal handler can
            # encounter a partially initialized frame.
            # https://github.com/ruby/ruby/pull/3296 fixes this + https://github.com/ruby/ruby/pull/11036 strengthens it.
            # The no-signals workaround avoids interrupting these intermediate VM states.
            #
            # Note that the vm_push_frame hazard also affects Ruby 2.6 and 2.7 (#3296 landed in 3.0).
            # Those versions can still use SIGPROF because `sighandler_sampling_enabled` defaults to
            # `false` there, deferring stack walks to a postponed job; manually forcing it `true` on
            # < 3.0 can segfault and is left unguarded.
            logger.warn(
              'The profiling "no signals" workaround has been disabled via configuration on Ruby 2.5. ' \
              "This is not recommended " \
              "in production environments, as due to limitations in Ruby APIs, we suspect it may lead to rare crashes " \
              "Please report any issues you run into to Datadog support or " \
              "via <https://github.com/datadog/dd-trace-rb/issues/new>!",
            )
          else
            logger.warn('Profiling "no signals" workaround disabled via configuration')
          end

          return false
        end

        if setting_value == true
          logger.warn(
            'Profiling "no signals" workaround enabled via configuration. Profiling data will have lower quality.',
          )

          return true
        end

        # Setting is in auto mode. Let's probe to see if we should enable it:

        # We don't warn users in this situation because "upgrade your Ruby" is not a great warning
        return true if RubyVersion.is?("< 2.6")

        if Gem.loaded_specs["mysql2"] && incompatible_libmysqlclient_version?(settings, logger)
          logger.warn(
            'Enabling the profiling "no signals" workaround because an incompatible version of the mysql2 gem is ' \
            "installed. Profiling data will have lower quality. " \
            "To fix this, upgrade the libmysqlclient in your OS image to version 8.0.0 or above.",
          )
          return true
        end

        if Gem.loaded_specs["rugged"]
          logger.warn(
            'Enabling the profiling "no signals" workaround because the rugged gem is installed. ' \
            "This is needed because some operations on this gem are currently incompatible with the normal working mode " \
            "of the profiler, as detailed in <https://github.com/datadog/dd-trace-rb/issues/2721>. " \
            "Profiling data will have lower quality.",
          )
          return true
        end

        if (defined?(::PhusionPassenger) || Gem.loaded_specs["passenger"]) && incompatible_passenger_version?
          logger.warn(
            'Enabling the profiling "no signals" workaround because an incompatible version of the passenger gem is ' \
            "installed. Profiling data will have lower quality." \
            "To fix this, upgrade the passenger gem to version 6.0.19 or above.",
          )
          return true
        end

        false
      end

      # Versions of libmysqlclient prior to 8.0.0 are known to have buggy handling of system call interruptions.
      # The profiler can sometimes cause system call interruptions, and so this combination can cause queries to fail.
      #
      # See https://bugs.mysql.com/bug.php?id=83109 and
      # https://docs.datadoghq.com/profiler/profiler_troubleshooting/ruby/#unexpected-run-time-failures-and-errors-from-ruby-gems-that-use-native-extensions-in-dd-trace-rb-1110
      # for details.
      #
      # The `mysql2` gem's `info` method can be used to determine which `libmysqlclient` version is in use, and thus to
      # detect if it's safe for the profiler to use signals or if we need to employ a fallback.
      private_class_method def self.incompatible_libmysqlclient_version?(settings, logger)
        return true if settings.profiling.advanced.skip_mysql2_check

        logger.debug(
          "Requiring `mysql2` to check if the `libmysqlclient` version it uses is compatible with profiling",
        )

        begin
          require "mysql2"

          # The mysql2-aurora gem likes to monkey patch itself in replacement of Mysql2::Client, and uses
          # `method_missing` to delegate to the original BUT unfortunately does not implement `respond_to_missing?` and
          # thus our `respond_to?(:info)` below was failing.
          #
          # But on the bright side, the gem does stash a reference to the original Mysql2::Client class in a constant,
          # so if that constant exists, we use that for our probing.
          mysql2_client_class =
            if defined?(Mysql2::Aurora::ORIGINAL_CLIENT_CLASS)
              Mysql2::Aurora::ORIGINAL_CLIENT_CLASS
            elsif defined?(Mysql2::Client)
              Mysql2::Client
            end

          return true unless mysql2_client_class && mysql2_client_class.respond_to?(:info)

          info = mysql2_client_class.info
          libmysqlclient_version = Gem::Version.new(info[:version])

          compatible =
            libmysqlclient_version >= Gem::Version.new("8.0.0") ||
            looks_like_mariadb?(info, libmysqlclient_version)

          logger.debug(
            "The `mysql2` gem is using #{compatible ? "a compatible" : "an incompatible"} version of " \
            "the `libmysqlclient` library (#{libmysqlclient_version})",
          )

          !compatible
        rescue StandardError, LoadError => e
          logger.warn(
            "Failed to probe `mysql2` gem information. " \
            "Cause: #{e.class}: #{e.message} Location: #{Array(e.backtrace).first}",
          )

          true
        end
      end

      # See https://github.com/datadog/dd-trace-rb/issues/2976 for details.
      private_class_method def self.incompatible_passenger_version?
        first_compatible_version = Gem::Version.new("6.0.19")

        if Gem.loaded_specs["passenger"]
          Gem.loaded_specs["passenger"].version < first_compatible_version
        elsif defined?(PhusionPassenger::VERSION_STRING)
          Gem::Version.new(PhusionPassenger::VERSION_STRING) < first_compatible_version
        else
          true
        end
      end

      private_class_method def self.valid_overhead_target(overhead_target_percentage, logger)
        if overhead_target_percentage > 0 && overhead_target_percentage <= 20
          overhead_target_percentage
        else
          logger.warn(
            "Ignoring invalid value for profiling overhead_target_percentage setting: " \
            "#{overhead_target_percentage.inspect}. Falling back to default value.",
          )

          2.0
        end
      end

      private_class_method def self.valid_cpu_sampling_interval(cpu_sampling_interval_ms, logger)
        if cpu_sampling_interval_ms > 10
          logger.warn(
            "Profiling cpu_sampling_interval_ms is set to #{cpu_sampling_interval_ms}ms, but values above 10ms are " \
            "not supported. Using 10ms instead. To reduce profiler overhead, consider adjusting the " \
            "overhead_target_percentage setting.",
          )
          10
        elsif cpu_sampling_interval_ms < 10
          logger.debug { "Profiling cpu_sampling_interval_ms set to #{cpu_sampling_interval_ms}ms" }
          cpu_sampling_interval_ms
        else
          cpu_sampling_interval_ms
        end
      end

      private_class_method def self.valid_max_frames(max_frames, logger)
        clamped = max_frames.clamp(400, 600)
        if clamped != max_frames
          logger.warn(
            "Profiling max_frames is set to #{max_frames}, but only values between 400 and 600 are supported. " \
            "Using #{clamped} instead.",
          )
        end
        clamped
      end

      # MariaDB's client has diverged from Oracle's and has no reported need for the "no signals" workaround, as
      # reported in https://github.com/DataDog/dd-trace-rb/issues/3334, so we flag it as compatible when it's in use.
      #
      # There's no way to ask the mysql2 gem which client it was built against, so we infer it from the two versions
      # that `Mysql2::Client.info` exposes:
      #
      # * `version` is `mysql_get_client_info()`. For MariaDB that's the version of
      #   https://github.com/mariadb-corporation/mariadb-connector-c, which is still 3.x.
      # * `header_version` is a constant baked in when mysql2 was compiled. Up to mysql2 0.5.6 it was the MariaDB
      #   server version, which is what people usually call "the mariadb version"; 0.5.7 switched it to the
      #   Connector/C version (https://github.com/brianmario/mysql2/pull/1406) and that broke our detection, as
      #   reported in https://github.com/DataDog/dd-trace-rb/issues/6536.
      #
      # So MariaDB shows up as `{version: "3.3.8", header_version: "11.2.2"}` with mysql2 < 0.5.7 and as
      # `{version: "3.4.9", header_version: "3.4.9"}` from 0.5.7 on. We accept both shapes: a header that is a server
      # version (10 or newer, a sane range for modern releases per https://endoflife.date/mariadb) or one that is a
      # Connector/C version (3.x, matching the client version).
      #
      # Oracle's client repeats one version in both fields (`{version: "8.0.35", header_version: "8.0.35"}`), and our
      # caller already considers 8.0.0 and above compatible, so only a client older than 5.0.0 gets this far -- and
      # no Oracle release has been one since libmysqlclient 4.1, which is from 2004.
      private_class_method def self.looks_like_mariadb?(info, libmysqlclient_version)
        header_version = Gem::Version.new(info[:header_version]) if info[:header_version]

        return false unless header_version && libmysqlclient_version < Gem::Version.new("5.0.0")
        return true if header_version >= Gem::Version.new("10.0.0")

        connector_c_versions = Gem::Requirement.new(">= 3.0.0", "< 4.0.0")
        connector_c_versions.satisfied_by?(libmysqlclient_version) && connector_c_versions.satisfied_by?(header_version)
      end

      private_class_method def self.dir_interruption_workaround_enabled?(settings, no_signals_workaround_enabled)
        return false if no_signals_workaround_enabled || RubyVersion.is?(">= 3.4")

        settings.profiling.advanced.dir_interruption_workaround_enabled
      end

      private_class_method def self.can_apply_exec_monkey_patch?(settings)
        return false if RubyVersion.is?("< 2.7")

        # This file is 2.7+ only so we only require it here once we've checked the Ruby version
        require "datadog/profiling/ext/exec_monkey_patch"

        settings.profiling.advanced.shutdown_on_exec_enabled
      end

      private_class_method def self.enable_gvl_profiling?(settings, logger)
        RubyVersion.is?(">= 3.2") && settings.profiling.advanced.gvl_enabled
      end
    end
  end
end

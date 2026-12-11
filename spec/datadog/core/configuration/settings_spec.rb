require "spec_helper"

require "open3"
require "securerandom"
require "logger"

require "datadog/core/configuration/settings"
require "datadog/core/environment/ext"
require "datadog/core/runtime/ext"
require "datadog/core/utils/time"
require "datadog/profiling/ext"
require_relative "settings_shared_examples"

RSpec.describe Datadog::Core::Configuration::Settings do
  subject(:settings) { described_class.new(options) }

  let(:options) { {} }

  with_env "DD_REMOTE_CONFIGURATION_ENABLED" => nil

  describe "#api_key" do
    subject(:api_key) { settings.api_key }

    context "when #{Datadog::Core::Environment::Ext::ENV_API_KEY}" do
      around do |example|
        ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_API_KEY => api_key_env) do
          example.run
        end
      end

      context "is not defined" do
        let(:api_key_env) { nil }

        it { is_expected.to be nil }
      end

      context "is defined" do
        let(:api_key_env) { SecureRandom.uuid.delete("-") }

        it "returns the api key from the environment" do
          is_expected.to eq(api_key_env)
        end
      end
    end
  end

  describe "#api_key=" do
    subject(:set_api_key) { settings.api_key = api_key }

    context "when given a value" do
      let(:api_key) { SecureRandom.uuid.delete("-") }

      before { set_api_key }

      it "sets the api key" do
        expect(settings.api_key).to eq(api_key)
      end
    end
  end

  describe "#diagnostics" do
    describe "#debug" do
      subject(:debug) { settings.diagnostics.debug }

      it { is_expected.to be false }

      context "when #{Datadog::Core::Configuration::Ext::Diagnostics::ENV_DEBUG_ENABLED}" do
        around do |example|
          ClimateControl.modify(Datadog::Core::Configuration::Ext::Diagnostics::ENV_DEBUG_ENABLED => environment) do
            example.run
          end
        end

        context "is not defined" do
          let(:environment) { nil }

          it { is_expected.to be false }
        end

        context "is set to true" do
          let(:environment) { "true" }

          it { is_expected.to be true }
        end

        context "is set to false" do
          let(:environment) { "false" }

          it { is_expected.to be false }
        end
      end

      context "when OTEL_LOG_LEVEL" do
        around do |example|
          ClimateControl.modify(
            {
              Datadog::Core::Configuration::Ext::Diagnostics::ENV_DEBUG_ENABLED => dd_debug_env,
              "OTEL_LOG_LEVEL" => otel_level_env,
            },
          ) do
            example.run
          end
        end

        context "is set to debug" do
          let(:dd_debug_env) { nil }
          let(:otel_level_env) { "DEBUG" }

          it { is_expected.to be true }
        end

        context "is not set to debug" do
          let(:dd_debug_env) { nil }
          let(:otel_level_env) { "INFO" }

          it { is_expected.to be false }
        end

        context "and DD_TRACE_DEBUG is defined" do
          let(:dd_debug_env) { "true" }
          let(:otel_level_env) { "info" }

          it { is_expected.to be true }
        end
      end
    end

    describe "#debug=" do
      context "enabled" do
        subject(:set_debug) { settings.diagnostics.debug = true }

        after { settings.diagnostics.debug = false }

        it "updates the #debug setting" do
          expect { set_debug }.to change { settings.diagnostics.debug }.from(false).to(true)
        end

        it "requires debug dependencies" do
          expect_any_instance_of(Object).to receive(:require).with("pp")
          set_debug
        end
      end

      context "disabled" do
        subject(:set_debug) { settings.diagnostics.debug = false }

        it "does not require debug dependencies" do
          expect_any_instance_of(Object).to_not receive(:require)
          set_debug
        end
      end
    end
  end

  describe "#env" do
    subject(:env) { settings.env }

    context "when #{Datadog::Core::Environment::Ext::ENV_ENVIRONMENT}" do
      around do |example|
        ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_ENVIRONMENT => environment) do
          example.run
        end
      end

      context "is not defined" do
        let(:environment) { nil }

        it { is_expected.to be nil }
      end

      context "is defined" do
        let(:environment) { "env-value" }

        it { is_expected.to eq(environment) }
      end
    end

    context "when an env tag is defined in DD_TAGS" do
      with_env Datadog::Core::Environment::Ext::ENV_TAGS => "env:env-from-tag"

      it "uses the env from DD_TAGS" do
        is_expected.to eq("env-from-tag")
      end

      context "and defined via DD_ENV" do
        with_env Datadog::Core::Environment::Ext::ENV_ENVIRONMENT => "env-from-dd-env"

        it "uses the env from DD_ENV" do
          is_expected.to eq("env-from-dd-env")
        end
      end
    end
  end

  describe "#env=" do
    subject(:set_env) { settings.env = env }

    context "when given a value" do
      let(:env) { "custom-env" }

      before { set_env }

      it { expect(settings.env).to eq(env) }
    end

    context "when given `nil`" do
      let(:env) { nil }

      before { set_env }

      it { expect(settings.env).to be_nil }
    end
  end

  describe "#container" do
    describe "#external_env" do
      subject(:external_env) { settings.container.external_env }

      context "when #{Datadog::Core::Environment::Ext::ENV_EXTERNAL_ENV}" do
        around do |example|
          ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_EXTERNAL_ENV => environment) do
            example.run
          end
        end

        context "is not defined" do
          let(:environment) { nil }

          it { is_expected.to be nil }
        end

        context "is defined" do
          let(:environment) { "provided-by-container-runner" }

          it { is_expected.to eq(environment) }
        end
      end
    end

    describe "#external_env=" do
      subject(:set_external_env) { settings.container.external_env = external_env }

      context "when given a value" do
        let(:external_env) { "provided-by-container-runner" }

        before { set_external_env }

        it { expect(settings.container.external_env).to eq(external_env) }
      end

      context "when given `nil`" do
        let(:external_env) { nil }

        before { set_external_env }

        it { expect(settings.container.external_env).to be_nil }
      end
    end
  end

  describe "#health_metrics" do
    describe "#enabled" do
      subject(:enabled) { settings.health_metrics.enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_HEALTH_METRICS_ENABLED", default: false
    end

    describe "#enabled=" do
      it "changes the #enabled setting" do
        expect { settings.health_metrics.enabled = true }
          .to change { settings.health_metrics.enabled }
          .from(false)
          .to(true)
      end
    end

    describe "#statsd" do
      subject(:statsd) { settings.health_metrics.statsd }

      it { is_expected.to be nil }
    end

    describe "#statsd=" do
      let(:statsd) { double("statsd") }

      it "changes the #statsd setting" do
        expect { settings.health_metrics.statsd = statsd }
          .to change { settings.health_metrics.statsd }
          .from(nil)
          .to(statsd)
      end
    end
  end

  describe "#logger" do
    describe "#instance" do
      subject(:instance) { settings.logger.instance }

      it { is_expected.to be nil }
    end

    describe "#instance=" do
      let(:logger) do
        double(
          :logger,
          debug: true,
          info: true,
          warn: true,
          error: true,
          level: true,
        )
      end

      it "updates the #instance setting" do
        expect { settings.logger.instance = logger }
          .to change { settings.logger.instance }
          .from(nil)
          .to(logger)
      end
    end

    describe "#level" do
      subject(:level) { settings.logger.level }

      it { is_expected.to be ::Logger::INFO }
    end

    describe "level=" do
      let(:level) { ::Logger::DEBUG }

      it "changes the #statsd setting" do
        expect { settings.logger.level = level }
          .to change { settings.logger.level }
          .from(::Logger::INFO)
          .to(level)
      end
    end
  end

  describe "#profiling" do
    describe "#enabled" do
      subject(:enabled) { settings.profiling.enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_ENABLED", default: false
    end

    describe "#enabled=" do
      it "updates the #enabled setting" do
        expect { settings.profiling.enabled = true }
          .to change { settings.profiling.enabled }
          .from(false)
          .to(true)
      end
    end

    describe "#exporter" do
      describe "#transport" do
        subject(:transport) { settings.profiling.exporter.transport }

        it { is_expected.to be nil }
      end

      describe "#transport=" do
        let(:transport) { double("transport") }

        it "updates the #transport setting" do
          expect { settings.profiling.exporter.transport = transport }
            .to change { settings.profiling.exporter.transport }
            .from(nil)
            .to(transport)
        end
      end
    end

    describe "#allocation_enabled" do
      subject(:allocation_enabled) { settings.profiling.allocation_enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_ALLOCATION_ENABLED", default: false
    end

    describe "#allocation_enabled=" do
      it "updates the #allocation_enabled setting" do
        expect { settings.profiling.allocation_enabled = true }
          .to change { settings.profiling.allocation_enabled }
          .from(false)
          .to(true)
      end
    end

    describe "#advanced" do
      describe "#max_frames" do
        subject(:max_frames) { settings.profiling.advanced.max_frames }

        context "when #{Datadog::Profiling::Ext::ENV_MAX_FRAMES}" do
          around do |example|
            ClimateControl.modify(Datadog::Profiling::Ext::ENV_MAX_FRAMES => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to eq(400) }
          end

          context "is defined" do
            let(:environment) { "123" }

            it { is_expected.to eq(123) }
          end
        end
      end

      describe "#max_frames=" do
        it "updates the #max_frames setting" do
          expect { settings.profiling.advanced.max_frames = 456 }
            .to change { settings.profiling.advanced.max_frames }
            .from(400)
            .to(456)
        end
      end

      describe "#endpoint" do
        describe "#collection" do
          describe "#enabled" do
            subject(:enabled) { settings.profiling.advanced.endpoint.collection.enabled }

            it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_ENDPOINT_COLLECTION_ENABLED", default: true
          end

          describe "#enabled=" do
            it "updates the #enabled setting" do
              expect { settings.profiling.advanced.endpoint.collection.enabled = false }
                .to change { settings.profiling.advanced.endpoint.collection.enabled }
                .from(true)
                .to(false)
            end
          end
        end
      end

      describe "#code_provenance_enabled" do
        subject(:code_provenance_enabled) { settings.profiling.advanced.code_provenance_enabled }

        it { is_expected.to be true }
      end

      describe "#code_provenance_enabled=" do
        it "updates the #code_provenance_enabled setting" do
          expect { settings.profiling.advanced.code_provenance_enabled = false }
            .to change { settings.profiling.advanced.code_provenance_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#gc_enabled" do
        subject(:gc_enabled) { settings.profiling.advanced.gc_enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_GC_ENABLED", default: true
      end

      describe "#gc_enabled=" do
        it "updates the #gc_enabled setting" do
          expect { settings.profiling.advanced.gc_enabled = false }
            .to change { settings.profiling.advanced.gc_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#allocation_counting_enabled" do
        subject(:allocation_counting_enabled) { settings.profiling.advanced.allocation_counting_enabled }

        it { is_expected.to be false }
      end

      describe "#allocation_counting_enabled=" do
        it "updates the #allocation_counting_enabled setting" do
          expect { settings.profiling.advanced.allocation_counting_enabled = true }
            .to change { settings.profiling.advanced.allocation_counting_enabled }
            .from(false)
            .to(true)
        end
      end

      describe "#experimental_heap_enabled" do
        subject(:experimental_heap_enabled) { settings.profiling.advanced.experimental_heap_enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_EXPERIMENTAL_HEAP_ENABLED", default: false
      end

      describe "#experimental_heap_enabled=" do
        it "updates the #experimental_heap_enabled setting" do
          expect { settings.profiling.advanced.experimental_heap_enabled = true }
            .to change { settings.profiling.advanced.experimental_heap_enabled }
            .from(false)
            .to(true)
        end
      end

      describe "#experimental_heap_size_enabled" do
        subject(:experimental_heap_size_enabled) { settings.profiling.advanced.experimental_heap_size_enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_EXPERIMENTAL_HEAP_SIZE_ENABLED", default: true
      end

      describe "#experimental_heap_size_enabled=" do
        it "updates the #experimental_heap_size_enabled setting" do
          expect { settings.profiling.advanced.experimental_heap_size_enabled = false }
            .to change { settings.profiling.advanced.experimental_heap_size_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#experimental_heap_sample_rate" do
        subject(:experimental_heap_sample_rate) { settings.profiling.advanced.experimental_heap_sample_rate }

        context "when DD_PROFILING_EXPERIMENTAL_HEAP_SAMPLE_RATE" do
          around do |example|
            ClimateControl.modify("DD_PROFILING_EXPERIMENTAL_HEAP_SAMPLE_RATE" => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to be 1 }
          end

          context "is defined as 100" do
            let(:environment) { "100" }

            it { is_expected.to eq(100) }
          end
        end
      end

      describe "#experimental_heap_sample_rate=" do
        it "updates the #experimental_heap_sample_rate setting" do
          expect { settings.profiling.advanced.experimental_heap_sample_rate = 100 }
            .to change { settings.profiling.advanced.experimental_heap_sample_rate }
            .from(1)
            .to(100)
        end
      end

      describe "#skip_mysql2_check" do
        subject(:skip_mysql2_check) { settings.profiling.advanced.skip_mysql2_check }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_SKIP_MYSQL2_CHECK", default: false
      end

      describe "#skip_mysql2_check=" do
        it "updates the #skip_mysql2_check setting" do
          expect { settings.profiling.advanced.skip_mysql2_check = true }
            .to change { settings.profiling.advanced.skip_mysql2_check }
            .from(false)
            .to(true)
        end
      end

      describe "#no_signals_workaround_enabled" do
        subject(:no_signals_workaround_enabled) { settings.profiling.advanced.no_signals_workaround_enabled }

        context "when DD_PROFILING_NO_SIGNALS_WORKAROUND_ENABLED" do
          around do |example|
            ClimateControl.modify("DD_PROFILING_NO_SIGNALS_WORKAROUND_ENABLED" => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to be :auto }
          end

          [true, false].each do |value|
            context "is defined as #{value}" do
              let(:environment) { value.to_s }

              it { is_expected.to be value }
            end
          end
        end
      end

      describe "#no_signals_workaround_enabled=" do
        it "updates the #no_signals_workaround_enabled setting" do
          expect { settings.profiling.advanced.no_signals_workaround_enabled = false }
            .to change { settings.profiling.advanced.no_signals_workaround_enabled }
            .from(:auto)
            .to(false)
        end
      end

      describe "#timeline_enabled" do
        subject(:timeline_enabled) { settings.profiling.advanced.timeline_enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_TIMELINE_ENABLED", default: true
      end

      describe "#timeline_enabled=" do
        before { allow(Datadog::Core).to receive(:log_deprecation) }

        it "logs a warning informing customers this no longer does anything" do
          expect(Datadog::Core).to receive(:log_deprecation)

          settings.profiling.advanced.timeline_enabled = false
        end
      end

      describe "#overhead_target_percentage" do
        subject(:timeout_seconds) { settings.profiling.advanced.overhead_target_percentage }

        context "when DD_PROFILING_OVERHEAD_TARGET_PERCENTAGE" do
          around do |example|
            ClimateControl.modify("DD_PROFILING_OVERHEAD_TARGET_PERCENTAGE" => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to eq(2.0) }
          end

          context "is defined" do
            let(:environment) { "1.23" }

            it { is_expected.to eq(1.23) }
          end
        end
      end

      describe "#overhead_target_percentage=" do
        it "updates the #overhead_target_percentage setting" do
          expect { settings.profiling.advanced.overhead_target_percentage = 4.56 }
            .to change { settings.profiling.advanced.overhead_target_percentage }
            .from(2.0)
            .to(4.56)
        end
      end

      describe "#upload_period_seconds" do
        subject(:max_frames) { settings.profiling.advanced.upload_period_seconds }

        context "when DD_PROFILING_UPLOAD_PERIOD" do
          around do |example|
            ClimateControl.modify("DD_PROFILING_UPLOAD_PERIOD" => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to eq(60) }
          end

          context "is defined" do
            let(:environment) { "123" }

            it { is_expected.to eq(123) }
          end
        end
      end

      describe "#upload_period_seconds=" do
        it "updates the #upload_period_seconds setting" do
          expect { settings.profiling.advanced.upload_period_seconds = 90 }
            .to change { settings.profiling.advanced.upload_period_seconds }
            .from(60)
            .to(90)
        end
      end

      describe "#experimental_crash_tracking_enabled" do
        subject(:experimental_crash_tracking_enabled) { settings.profiling.advanced.experimental_crash_tracking_enabled }

        it { is_expected.to be_nil } # Currently a no-op, kept for backwards compatibility
      end

      describe "#experimental_crash_tracking_enabled=" do
        before { allow(Datadog::Core).to receive(:log_deprecation) }

        it "updates the #experimental_crash_tracking_enabled setting" do
          expect { settings.profiling.advanced.experimental_crash_tracking_enabled = true }
            .to change { settings.profiling.advanced.experimental_crash_tracking_enabled }
            .from(nil).to(true)
        end

        it "logs a warning informing customers this no longer does anything" do
          expect(Datadog::Core).to receive(:log_deprecation)

          settings.profiling.advanced.experimental_crash_tracking_enabled = false
        end
      end

      describe "#dir_interruption_workaround_enabled" do
        subject(:dir_interruption_workaround_enabled) { settings.profiling.advanced.dir_interruption_workaround_enabled }

        it_behaves_like "a binary setting with",
          env_variable: "DD_PROFILING_DIR_INTERRUPTION_WORKAROUND_ENABLED",
          default: true
      end

      describe "#dir_interruption_workaround_enabled=" do
        it "updates the #dir_interruption_workaround_enabled setting from its default of true" do
          expect { settings.profiling.advanced.dir_interruption_workaround_enabled = false }
            .to change { settings.profiling.advanced.dir_interruption_workaround_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#shutdown_on_exec_enabled" do
        subject(:shutdown_on_exec_enabled) { settings.profiling.advanced.shutdown_on_exec_enabled }

        it_behaves_like "a binary setting with",
          env_variable: "DD_PROFILING_SHUTDOWN_ON_EXEC_ENABLED",
          default: true
      end

      describe "#shutdown_on_exec_enabled=" do
        it "updates the #shutdown_on_exec_enabled setting from its default of true" do
          expect { settings.profiling.advanced.shutdown_on_exec_enabled = false }
            .to change { settings.profiling.advanced.shutdown_on_exec_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#preview_gvl_enabled=" do
        it "logs a warning informing customers this no longer does anything" do
          expect(Datadog.logger).to receive(:warn).with(/no longer does anything/)

          settings.profiling.advanced.preview_gvl_enabled = true
        end
      end

      describe "#gvl_enabled" do
        subject(:gvl_enabled) { settings.profiling.advanced.gvl_enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_GVL_ENABLED", default: true

        # Defined in supported_configurations and deprecation logged during components initialization
        context "when DD_PROFILING_PREVIEW_GVL_ENABLED" do
          around do |example|
            ClimateControl.modify("DD_PROFILING_PREVIEW_GVL_ENABLED" => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to be true }
          end

          [true, false].each do |value|
            context "is defined as #{value}" do
              let(:environment) { value.to_s }

              it { is_expected.to be value }
            end
          end
        end
      end

      describe "#gvl_enabled=" do
        it "updates the #gvl_enabled setting" do
          expect { settings.profiling.advanced.gvl_enabled = false }
            .to change { settings.profiling.advanced.gvl_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#heap_clean_after_gc_enabled" do
        subject(:heap_clean_after_gc_enabled) { settings.profiling.advanced.heap_clean_after_gc_enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_HEAP_CLEAN_AFTER_GC_ENABLED", default: true
      end

      describe "#heap_clean_after_gc_enabled=" do
        it "updates the #heap_clean_after_gc_enabled setting" do
          expect { settings.profiling.advanced.heap_clean_after_gc_enabled = false }
            .to change { settings.profiling.advanced.heap_clean_after_gc_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#waiting_for_gvl_threshold_ns" do
        subject(:waiting_for_gvl_threshold_ns) { settings.profiling.advanced.waiting_for_gvl_threshold_ns }

        it { is_expected.to be 10_000_000 }
      end

      describe "#waiting_for_gvl_threshold_ns=" do
        it "updates the #waiting_for_gvl_threshold_ns setting" do
          expect { settings.profiling.advanced.waiting_for_gvl_threshold_ns = 123_000_000 }
            .to change { settings.profiling.advanced.waiting_for_gvl_threshold_ns }
            .from(10_000_000)
            .to(123_000_000)
        end
      end

      describe "#preview_otel_context_enabled" do
        subject(:preview_otel_context_enabled) { settings.profiling.advanced.preview_otel_context_enabled }

        context "when DD_PROFILING_PREVIEW_OTEL_CONTEXT_ENABLED" do
          around do |example|
            ClimateControl.modify("DD_PROFILING_PREVIEW_OTEL_CONTEXT_ENABLED" => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to eq false }
          end

          ["only", "both"].each do |value|
            context "is defined as #{value}" do
              let(:environment) { value }

              it { is_expected.to eq value.to_sym }
            end
          end

          ["true", "1"].each do |value|
            context "is defined as #{value}" do
              let(:environment) { value.to_s }

              it { is_expected.to eq :both }
            end
          end

          context "is defined as false" do
            let(:environment) { "false" }

            it { is_expected.to eq false }
          end
        end
      end

      describe "#preview_otel_context_enabled=" do
        context "with true" do
          it "updates the #preview_otel_context_enabled setting" do
            expect { settings.profiling.advanced.preview_otel_context_enabled = true }
              .to change { settings.profiling.advanced.preview_otel_context_enabled }
              .from(false)
              .to(:both)
          end
        end

        ["only", "both", :only, :both].each do |value|
          context "with #{value.inspect}" do
            it "updates the #preview_otel_context_enabled setting" do
              expect { settings.profiling.advanced.preview_otel_context_enabled = value }
                .to change { settings.profiling.advanced.preview_otel_context_enabled }
                .from(false)
                .to(value.to_sym)
            end
          end
        end

        context "with false" do
          it "updates the #preview_otel_context_enabled setting" do
            settings.profiling.advanced.preview_otel_context_enabled = true

            expect { settings.profiling.advanced.preview_otel_context_enabled = false }
              .to change { settings.profiling.advanced.preview_otel_context_enabled }
              .from(:both)
              .to(false)
          end
        end
      end

      describe "#native_filenames_enabled" do
        subject(:native_filenames_enabled) { settings.profiling.advanced.native_filenames_enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_NATIVE_FILENAMES_ENABLED", default: true
      end

      describe "#native_filenames_enabled=" do
        it "updates the #native_filenames_enabled setting" do
          expect { settings.profiling.advanced.native_filenames_enabled = false }
            .to change { settings.profiling.advanced.native_filenames_enabled }
            .from(true)
            .to(false)
        end
      end

      describe "#sighandler_sampling_enabled" do
        subject(:sighandler_sampling_enabled) { settings.profiling.advanced.sighandler_sampling_enabled }

        context "on Ruby 3.2.4 and below" do
          before do
            stub_const("RUBY_VERSION", "3.2.4")
            stub_const("Datadog::RubyVersion::CURRENT_RUBY_VERSION", Gem::Version.new(RUBY_VERSION))
          end

          it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_SIGHANDLER_SAMPLING_ENABLED", default: false
        end

        context "on Ruby 3.3 < 3.3.4" do
          before do
            stub_const("RUBY_VERSION", "3.3.3")
            stub_const("Datadog::RubyVersion::CURRENT_RUBY_VERSION", Gem::Version.new(RUBY_VERSION))
          end

          it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_SIGHANDLER_SAMPLING_ENABLED", default: false
        end

        context "on Ruby 3.2 >= 3.2.5" do
          before do
            stub_const("RUBY_VERSION", "3.2.5")
            stub_const("Datadog::RubyVersion::CURRENT_RUBY_VERSION", Gem::Version.new(RUBY_VERSION))
          end

          it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_SIGHANDLER_SAMPLING_ENABLED", default: true
        end

        context "on Ruby 3.3 >= 3.3.4" do
          before do
            stub_const("RUBY_VERSION", "3.3.4")
            stub_const("Datadog::RubyVersion::CURRENT_RUBY_VERSION", Gem::Version.new(RUBY_VERSION))
          end

          it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_SIGHANDLER_SAMPLING_ENABLED", default: true
        end

        context "on Ruby 3.4" do
          before do
            stub_const("RUBY_VERSION", "3.4.0")
            stub_const("Datadog::RubyVersion::CURRENT_RUBY_VERSION", Gem::Version.new(RUBY_VERSION))
          end

          it_behaves_like "a binary setting with", env_variable: "DD_PROFILING_SIGHANDLER_SAMPLING_ENABLED", default: true
        end
      end

      describe "#sighandler_sampling_enabled=" do
        it "updates the #sighandler_sampling_enabled setting" do
          default = settings.profiling.advanced.sighandler_sampling_enabled # Default is already tested in the getter

          expect { settings.profiling.advanced.sighandler_sampling_enabled = !default }
            .to change { settings.profiling.advanced.sighandler_sampling_enabled }
            .from(default)
            .to(!default)
        end
      end

      describe "#experimental_cpu_sampling_interval_ms" do
        subject(:experimental_cpu_sampling_interval_ms) { settings.profiling.advanced.experimental_cpu_sampling_interval_ms }

        it { is_expected.to eq 10 }
      end

      describe "#experimental_cpu_sampling_interval_ms=" do
        it "updates the #experimental_cpu_sampling_interval_ms setting" do
          expect { settings.profiling.advanced.experimental_cpu_sampling_interval_ms = 5 }
            .to change { settings.profiling.advanced.experimental_cpu_sampling_interval_ms }
            .from(10)
            .to(5)
        end
      end

      describe "#experimental_use_system_dns" do
        subject(:experimental_use_system_dns) { settings.profiling.advanced.experimental_use_system_dns }

        it_behaves_like "a binary setting with",
          env_variable: "DD_PROFILING_EXPERIMENTAL_USE_SYSTEM_DNS",
          default: true
      end

      describe "#experimental_use_system_dns=" do
        it "updates the #experimental_use_system_dns setting" do
          expect { settings.profiling.advanced.experimental_use_system_dns = false }
            .to change { settings.profiling.advanced.experimental_use_system_dns }
            .from(true)
            .to(false)
        end
      end

      describe "#experimental_miteruby_enabled" do
        subject(:experimental_miteruby_enabled) { settings.profiling.advanced.experimental_miteruby_enabled }

        it_behaves_like "a binary setting with",
          env_variable: "DD_PROFILING_EXPERIMENTAL_MITERUBY_ENABLED",
          default: false
      end

      describe "#experimental_miteruby_enabled=" do
        it "updates the #experimental_miteruby_enabled setting" do
          expect { settings.profiling.advanced.experimental_miteruby_enabled = true }
            .to change { settings.profiling.advanced.experimental_miteruby_enabled }
            .from(false)
            .to(true)
        end

        context "when enabled via the environment" do
          with_env "DD_PROFILING_EXPERIMENTAL_MITERUBY_ENABLED" => "true"

          it "can be disabled via Ruby configuration" do
            expect { settings.profiling.advanced.experimental_miteruby_enabled = false }
              .to change { settings.profiling.advanced.experimental_miteruby_enabled }
              .from(true)
              .to(false)
          end
        end
      end

      describe "#experimental_show_classes_enabled" do
        subject(:experimental_show_classes_enabled) { settings.profiling.advanced.experimental_show_classes_enabled }

        it_behaves_like "a binary setting with",
          env_variable: "DD_PROFILING_EXPERIMENTAL_SHOW_CLASSES_ENABLED",
          default: true
      end

      describe "#experimental_show_classes_enabled=" do
        it "updates the #experimental_show_classes_enabled setting" do
          expect { settings.profiling.advanced.experimental_show_classes_enabled = false }
            .to change { settings.profiling.advanced.experimental_show_classes_enabled }
            .from(true)
            .to(false)
        end
      end
    end

    describe "#upload" do
      describe "#timeout_seconds" do
        subject(:timeout_seconds) { settings.profiling.upload.timeout_seconds }

        context "when #{Datadog::Profiling::Ext::ENV_UPLOAD_TIMEOUT}" do
          around do |example|
            ClimateControl.modify(Datadog::Profiling::Ext::ENV_UPLOAD_TIMEOUT => environment) do
              example.run
            end
          end

          context "is not defined" do
            let(:environment) { nil }

            it { is_expected.to eq(30.0) }
          end

          context "is defined" do
            let(:environment) { "10.0" }

            it { is_expected.to eq(10.0) }
          end
        end
      end

      describe "#timeout_seconds=" do
        it "updates the #timeout_seconds setting" do
          expect { settings.profiling.upload.timeout_seconds = 10.0 }
            .to change { settings.profiling.upload.timeout_seconds }
            .from(30.0)
            .to(10.0)
        end
      end
    end
  end

  describe "#runtime_metrics" do
    describe "#enabled" do
      subject(:enabled) { settings.runtime_metrics.enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_RUNTIME_METRICS_ENABLED", default: false
    end

    describe "#enabled=" do
      after { settings.runtime_metrics.reset! }

      it "changes the #enabled setting" do
        expect { settings.runtime_metrics.enabled = true }
          .to change { settings.runtime_metrics.enabled }
          .from(false)
          .to(true)
      end
    end

    describe "#class_count_enabled" do
      subject(:class_count_enabled) { settings.runtime_metrics.class_count_enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_RUNTIME_METRICS_CLASS_COUNT_ENABLED", default: false
    end

    describe "#class_count_enabled=" do
      after { settings.runtime_metrics.reset! }

      it "changes the #class_count_enabled setting" do
        expect { settings.runtime_metrics.class_count_enabled = true }
          .to change { settings.runtime_metrics.class_count_enabled }
          .from(false)
          .to(true)
      end
    end

    describe "#experimental_runtime_id_enabled" do
      subject(:experimental_runtime_id_enabled) { settings.runtime_metrics.experimental_runtime_id_enabled }

      let(:primary_env_var) { "DD_RUNTIME_METRICS_RUNTIME_ID_ENABLED" }
      let(:fallback_env_var) { "DD_TRACE_EXPERIMENTAL_RUNTIME_ID_ENABLED" }

      around do |example|
        ClimateControl.modify(
          primary_env_var => primary_enabled,
          fallback_env_var => fallback_enabled,
        ) do
          example.run
        end
      end

      context "by default" do
        let(:primary_enabled) { nil }
        let(:fallback_enabled) { nil }

        it { is_expected.to be false }
      end

      context "when only the primary env var DD_RUNTIME_METRICS_RUNTIME_ID_ENABLED is set to true" do
        let(:primary_enabled) { "true" }
        let(:fallback_enabled) { nil }

        it { is_expected.to be true }
      end

      context "when only the fallback env var DD_TRACE_EXPERIMENTAL_RUNTIME_ID_ENABLED is set to true" do
        let(:primary_enabled) { nil }
        let(:fallback_enabled) { "true" }

        it { is_expected.to be true }
      end

      context "when both env vars are set to true" do
        let(:primary_enabled) { "true" }
        let(:fallback_enabled) { "true" }

        it { is_expected.to be true }
      end

      context "when primary env var is false and fallback is true" do
        let(:primary_enabled) { "false" }
        let(:fallback_enabled) { "true" }

        it { is_expected.to be false }
      end
    end

    describe "#opts" do
      subject(:opts) { settings.runtime_metrics.opts }

      it { is_expected.to eq({}) }
    end

    describe "#opts=" do
      let(:opts) { {a: :b} }

      it "changes the #opts setting" do
        expect { settings.runtime_metrics.opts = opts }
          .to change { settings.runtime_metrics.opts }
          .from({})
          .to(opts)
      end
    end

    describe "#statsd" do
      subject(:statsd) { settings.runtime_metrics.statsd }

      it { is_expected.to be nil }
    end

    describe "#statsd=" do
      let(:statsd) { double("statsd") }

      it "changes the #statsd setting" do
        expect { settings.runtime_metrics.statsd = statsd }
          .to change { settings.runtime_metrics.statsd }
          .from(nil)
          .to(statsd)
      end
    end
  end

  describe "#service" do
    subject(:service) { settings.service }

    context "when #{Datadog::Core::Environment::Ext::ENV_SERVICE}" do
      around do |example|
        ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_SERVICE => env_service) do
          example.run
        end
      end

      context "is not defined" do
        let(:env_service) { nil }

        it { is_expected.to include "rspec" }
      end

      context "is defined" do
        let(:env_service) { "service-value" }

        it { is_expected.to eq(service) }
      end
    end

    context "when a service tag is defined in DD_TAGS" do
      with_env Datadog::Core::Environment::Ext::ENV_TAGS => "service:service-name-from-tag"

      it "uses the service name from DD_TAGS" do
        is_expected.to eq("service-name-from-tag")
      end

      context "and defined via DD_SERVICE and OTEL_SERVICE_NAME" do
        with_env Datadog::Core::Environment::Ext::ENV_SERVICE => "service-name-from-dd-service",
          "OTEL_SERVICE_NAME" => "otel-service-name"

        it "uses the service name from DD_SERVICE" do
          is_expected.to eq("service-name-from-dd-service")
        end
      end

      context "and defined via OTEL_SERVICE_NAME" do
        with_env "OTEL_SERVICE_NAME" => "otel-service-name"

        it "uses the service name from OTEL_SERVICE_NAME" do
          is_expected.to eq("otel-service-name")
        end
      end
    end
  end

  describe "#service=" do
    subject(:set_service) { settings.service = service }

    context "when given a value" do
      let(:service) { "custom-service" }

      before { set_service }

      it { expect(settings.service).to eq(service) }
    end

    context "when given `nil`" do
      let(:service) { nil }

      before { set_service }

      it { expect(settings.service).to be_nil }
    end
  end

  describe "#service_without_fallback" do
    subject(:service_without_fallback) { settings.service_without_fallback }

    context "when no service name is configured" do
      around do |example|
        ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_SERVICE => nil) do
          example.run
        end
      end

      it { is_expected.to be nil }
    end

    context "when a service name is configured" do
      with_env Datadog::Core::Environment::Ext::ENV_SERVICE => "test_service_name"

      it "returns the service name" do
        is_expected.to eq "test_service_name"
      end
    end
  end

  describe "#site" do
    subject(:site) { settings.site }

    context "when #{Datadog::Core::Environment::Ext::ENV_SITE}" do
      around do |example|
        ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_SITE => site_env) do
          example.run
        end
      end

      context "is not defined" do
        let(:site_env) { nil }

        it { is_expected.to be nil }
      end

      context "is defined" do
        let(:site_env) { "datadoghq.com" }

        it { is_expected.to eq(site_env) }
      end
    end
  end

  describe "#site=" do
    subject(:set_site) { settings.site = site }

    context "when given a value" do
      let(:site) { "datadoghq.com" }

      before { set_site }

      it { expect(settings.site).to eq(site) }
    end
  end

  describe "#tags" do
    subject(:tags) { settings.tags }

    context "when #{Datadog::Core::Environment::Ext::ENV_TAGS}" do
      around do |example|
        ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_TAGS => env_tags) do
          example.run
        end
      end

      context "is not defined" do
        let(:env_tags) { nil }

        it { is_expected.to eq({}) }
      end

      context "is defined" do
        let(:env_tags) { "a:1,b:2" }

        it { is_expected.to include("a" => "1", "b" => "2") }

        context "with an invalid tag" do
          ["", ":", ","].each do |invalid_tag|
            context "when tag is #{invalid_tag.inspect}" do
              let(:env_tags) { invalid_tag }

              it { is_expected.to eq({}) }
            end
          end
        end

        context "with no seperator" do
          ["key", "key:", "key: "].each do |tag|
            context "when tag is #{tag.inspect}" do
              let(:env_tags) { tag }
              it { is_expected.to eq({"key" => ""}) }
            end
          end
        end

        context "with multiple colons" do
          let(:env_tags) { "key:va:lue" }

          it "allows for colons in value" do
            is_expected.to eq("key" => "va:lue")
          end
        end

        context "and when #env" do
          let(:options) { {**super(), env: env} }

          context "is set" do
            let(:env) { "env-value" }

            it { is_expected.to include("env" => env) }
          end

          context "is not set" do
            let(:env) { nil }

            it { is_expected.to_not include("env") }
          end
        end

        context "and when #version" do
          let(:options) { {**super(), version: version} }

          context "is set" do
            let(:version) { "version-value" }

            it { is_expected.to include("version" => version) }
          end

          context "is not set" do
            let(:version) { nil }

            it { is_expected.to_not include("version") }
          end
        end
      end

      context "conflicts with #env" do
        let(:options) { {**super(), env: env_value} }

        let(:env_tags) { "env:#{tag_env_value}" }
        let(:tag_env_value) { "tag-env-value" }
        let(:env_value) { "env-value" }

        it { is_expected.to include("env" => env_value) }
      end

      context "conflicts with #version" do
        let(:options) { {**super(), version: version_value} }

        let(:env_tags) { "env:#{tag_version_value}" }
        let(:tag_version_value) { "tag-version-value" }
        let(:version_value) { "version-value" }

        it { is_expected.to include("version" => version_value) }
      end
    end

    context "when OTEL_RESOURCE_ATTRIBUTES" do
      around do |example|
        ClimateControl.modify(
          "OTEL_RESOURCE_ATTRIBUTES" => otel_tags,
          Datadog::Core::Environment::Ext::ENV_TAGS => dd_tags,
          Datadog::Core::Environment::Ext::ENV_ENVIRONMENT => dd_env,
          Datadog::Core::Environment::Ext::ENV_SERVICE => dd_service,
          Datadog::Core::Environment::Ext::ENV_VERSION => dd_version,
        ) do
          example.run
        end
      end

      let(:dd_env) { nil }
      let(:dd_service) { nil }
      let(:dd_version) { nil }

      context "is defined and DD_TAGS is set" do
        let(:otel_tags) { "deployment.environment=prod,service.name=bleh,service.version=1.0,mkey=val1" }
        let(:dd_tags) { "service:moon-test,version:v42069,env:prod,token:gg" }
        it { is_expected.to include("service" => "moon-test", "version" => "v42069", "env" => "prod", "token" => "gg") }
      end

      context "is defined and DD_TAGS is not set" do
        let(:dd_tags) { nil }

        context "with only deployment.environment.name" do
          let(:otel_tags) { "deployment.environment.name=stable" }

          it { is_expected.to eq("env" => "stable") }
        end

        context "with only deployment.environment" do
          let(:otel_tags) { "deployment.environment=legacy" }

          it { is_expected.to eq("env" => "legacy") }
        end

        context "with deployment.environment.name before deployment.environment" do
          let(:otel_tags) { "deployment.environment.name=stable,deployment.environment=legacy" }

          it { is_expected.to eq("env" => "stable") }
        end

        context "with deployment.environment before deployment.environment.name" do
          let(:otel_tags) { "deployment.environment=legacy,deployment.environment.name=stable" }

          it { is_expected.to eq("env" => "stable") }
        end

        context "with both deployment environment attributes and an unrelated attribute" do
          let(:otel_tags) do
            "deployment.environment.name=stable,deployment.environment=legacy,custom.attribute=value"
          end

          it "consumes the deployment environment attributes and preserves the unrelated attribute" do
            is_expected.to eq("env" => "stable", "custom.attribute" => "value")
          end
        end

        context "with service, version, and an unrelated attribute" do
          let(:otel_tags) { "deployment.environment=prod,service.name=bleh,service.version=1.0,mkey=val1" }

          it { is_expected.to include("env" => "prod", "service" => "bleh", "version" => "1.0", "mkey" => "val1") }
        end

        context "and DD_ENV is set" do
          let(:otel_tags) { "deployment.environment.name=stable,deployment.environment=legacy" }
          let(:dd_env) { "datadog" }

          it { is_expected.to eq("env" => "datadog") }
        end

        context "with a malformed member" do
          let(:otel_tags) { "resource.test=discarded,invalid" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it "discards the whole value and logs one warning without the value" do
            is_expected.to eq({})

            expect(Datadog.config_init_logger).to have_received(:warn).once do |message|
              expect(message).to include("OTEL_RESOURCE_ATTRIBUTES")
              expect(message).to include("member 2 has no '='")
              expect(message).not_to include("discarded")
            end
          end

          it "does not recurse into the configuration while loading the gem" do
            code = 'require "datadog"; p Datadog.configuration.tags'
            env = {"OTEL_RESOURCE_ATTRIBUTES" => otel_tags}
            out, err, status = Open3.capture3(env, "ruby", stdin_data: code)

            expect(status).to be_success, err
            expect(out.strip).to eq("{}")
            expect(err.scan("OTEL_RESOURCE_ATTRIBUTES ignored").size).to eq(1)
            expect(err).not_to include("discarded")
          end

          context "and DD_SERVICE, DD_ENV and DD_VERSION are set" do
            let(:dd_service) { "dd-service" }
            let(:dd_env) { "dd-env" }
            let(:dd_version) { "dd-version" }

            it "keeps the Datadog values" do
              expect(settings.service).to eq("dd-service")
              expect(settings.env).to eq("dd-env")
              expect(settings.version).to eq("dd-version")
            end
          end
        end

        context "with a malformed member after reserved attributes" do
          let(:otel_tags) do
            "deployment.environment.name=prod,service.name=svc,service.version=1,invalid"
          end

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it "discards the reserved attribute mapping too" do
            is_expected.to eq({})

            expect(settings.service).not_to eq("svc")
            expect(settings.env).to be_nil
            expect(settings.version).to be_nil
          end
        end

        context "with a ':' separator" do
          let(:otel_tags) { "a:b" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with a member with more than one '='" do
          let(:otel_tags) { "k=a=b" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with a member with an empty key" do
          let(:otel_tags) { "=v" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with a trailing comma" do
          let(:otel_tags) { "a=b," }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with a leading comma" do
          let(:otel_tags) { ",a=b" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with an empty member" do
          let(:otel_tags) { "a=b,,c=d" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with space separated members" do
          let(:otel_tags) { "a=b c=d" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with an empty value" do
          let(:otel_tags) { "k=" }

          it { is_expected.to eq("k" => "") }
        end

        context "with whitespace around keys and values" do
          let(:otel_tags) { " a = b , c=d " }

          it { is_expected.to eq("a" => "b", "c" => "d") }
        end

        context "with a ':' inside the key" do
          let(:otel_tags) { "a:b=c" }

          it { is_expected.to eq("a:b" => "c") }
        end

        context "with a whitespace only value" do
          let(:otel_tags) { "  " }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it "applies no attributes and logs the empty member warning" do
            is_expected.to eq({})

            expect(Datadog.config_init_logger).to have_received(:warn).once.with(/member 1 is empty/)
          end
        end

        context "with a valid value" do
          let(:otel_tags) { "a=b,c=d" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it "does not warn" do
            is_expected.to eq("a" => "b", "c" => "d")

            expect(Datadog.config_init_logger).not_to have_received(:warn)
          end
        end
      end

      context "is malformed and DD_TAGS is set" do
        let(:otel_tags) { "resource.test=discarded,invalid" }
        let(:dd_tags) { "resource.test=discarded,invalid" }

        it "parses the value leniently, as DD_TAGS" do
          is_expected.to eq("resource.test" => "discarded", "invalid" => "")
        end
      end

      context "is set in the local stable config" do
        let(:otel_tags) { nil }
        let(:dd_tags) { nil }

        before do
          allow(Datadog::Core::Configuration::StableConfig).to receive(:configuration).and_return(
            {local: {id: "12345", config: {"OTEL_RESOURCE_ATTRIBUTES" => stable_value}}},
          )
        end

        context "with a malformed value" do
          let(:stable_value) { "resource.test=discarded,invalid" }

          before { allow(Datadog.config_init_logger).to receive(:warn) }

          it { is_expected.to eq({}) }
        end

        context "with a valid value" do
          let(:stable_value) { "a=b" }

          it { is_expected.to eq("a" => "b") }
        end

        context "with a malformed DD_TAGS value" do
          before do
            allow(Datadog::Core::Configuration::StableConfig).to receive(:configuration).and_return(
              {local: {id: "12345", config: {"DD_TAGS" => "resource.test=discarded,invalid"}}},
            )
          end

          let(:stable_value) { nil }

          it { is_expected.to eq("resource.test" => "discarded", "invalid" => "") }
        end
      end

      context "is not defined and DD_TAGS is not set" do
        let(:otel_tags) { nil }
        let(:dd_tags) { nil }
        it { is_expected.to eq({}) }
      end
    end
  end

  describe "#tags=" do
    subject(:set_tags) { settings.tags = tags }

    context "when given a Hash" do
      context "with Symbol keys" do
        let(:tags) { {"custom-tag": "custom-value"} }

        before { set_tags }

        it { expect(settings.tags).to eq("custom-tag" => "custom-value") }
      end

      context "with String keys" do
        let(:tags) { {"custom-tag" => "custom-value"} }

        before { set_tags }

        it { expect(settings.tags).to eq(tags) }
      end
    end

    context "called consecutively" do
      subject(:set_tags) do
        settings.tags = {foo: "foo", bar: "bar"}
        settings.tags = {"foo" => "oof", "baz" => "baz"}
      end

      before { set_tags }

      it { expect(settings.tags).to eq("foo" => "oof", "bar" => "bar", "baz" => "baz") }
    end
  end

  describe "#experimental_propagate_process_tags_enabled" do
    subject(:experimental_propagate_process_tags_enabled) { settings.experimental_propagate_process_tags_enabled }

    it_behaves_like "a binary setting with",
      env_variable: "DD_EXPERIMENTAL_PROPAGATE_PROCESS_TAGS_ENABLED",
      default: true
  end

  describe "#experimental_propagate_process_tags_enabled=" do
    it "updates the #experimental_propagate_process_tags_enabled setting" do
      expect { settings.experimental_propagate_process_tags_enabled = false }
        .to change { settings.experimental_propagate_process_tags_enabled }
        .from(true)
        .to(false)
    end
  end

  describe "#time_now_provider=" do
    subject(:set_time_now_provider) { settings.time_now_provider = time_now_provider }

    after { settings.reset! }

    let(:time_now) { double("time") }
    let(:time_now_provider) do
      now = time_now # Capture for closure
      -> { now }
    end

    context "when default" do
      it "delegates to Time.now" do
        expect(settings.time_now_provider.call).to be_a(::Time)
      end
    end

    context "when given a value" do
      before { set_time_now_provider }

      it "returns the provided time" do
        expect(settings.time_now_provider.call).to be(time_now)
      end
    end

    context "then reset" do
      before { set_time_now_provider }

      it "returns the default time after reset" do
        expect(settings.time_now_provider.call).to be(time_now)

        settings.reset!

        expect(settings.time_now_provider.call).to be_a(::Time)
      end
    end
  end

  describe "#get_time_provider=" do
    subject(:set_get_time_provider) { settings.get_time_provider = get_time_provider }

    after { settings.reset! }

    let(:get_time_new_milliseconds) { 42 }
    let(:get_time_new_seconds) { 0.042 }

    let(:unit) { :float_second }
    let(:get_time_provider) do
      new_milliseconds = get_time_new_milliseconds # Capture for closure
      new_seconds = get_time_new_seconds # Capture for closure

      ->(unit) { (unit == :float_millisecond) ? new_milliseconds : new_seconds }
    end

    context "when default" do
      it "delegates to Core::Utils::Time.get_time" do
        expect(settings.get_time_provider.call(unit)).to be_a(Float)
      end
    end

    context "when given a value" do
      before { set_get_time_provider }

      context "when unit is :float_second" do
        it "returns the provided time in float seconds" do
          expect(settings.get_time_provider.call(unit)).to eq(get_time_new_seconds)
        end
      end

      context "when unit is :float_millisecond" do
        let(:unit) { :float_millisecond }

        it "returns the provided time in float milliseconds" do
          expect(settings.get_time_provider.call(unit)).to eq(get_time_new_milliseconds)
        end
      end
    end

    context "then reset" do
      before { set_get_time_provider }

      it "returns the default time after reset" do
        expect(settings.get_time_provider.call(unit)).to eq(get_time_new_seconds)

        settings.reset!

        expect(settings.get_time_provider.call(unit)).to be_a(Float)
      end
    end
  end

  # Important note: These settings are used as inputs of the AgentSettingsResolver and are used by all components
  # that consume its result (e.g. tracing, profiling, and telemetry, as of January 2023).
  describe "#agent" do
    describe "#host" do
      subject(:host) { settings.agent.host }

      it { is_expected.to be nil }
    end

    describe "#host=" do
      let(:host) { "my-agent" }

      it "updates the #host setting" do
        expect { settings.agent.host = host }
          .to change { settings.agent.host }
          .from(nil)
          .to(host)
      end
    end

    describe "#tracer" do
      describe "#port" do
        subject(:port) { settings.agent.port }

        it { is_expected.to be nil }
      end

      describe "#port=" do
        let(:port) { 1234 }

        it "updates the #port setting" do
          expect { settings.agent.port = port }
            .to change { settings.agent.port }
            .from(nil)
            .to(port)
        end
      end
    end
  end

  describe "#version" do
    subject(:version) { settings.version }

    context "when #{Datadog::Core::Environment::Ext::ENV_VERSION}" do
      around do |example|
        ClimateControl.modify(Datadog::Core::Environment::Ext::ENV_VERSION => version) do
          example.run
        end
      end

      context "is not defined" do
        let(:version) { nil }

        it { is_expected.to be nil }
      end

      context "is defined" do
        let(:version) { "version-value" }

        it { is_expected.to eq(version) }
      end
    end

    context "when a version tag is defined in DD_TAGS" do
      with_env Datadog::Core::Environment::Ext::ENV_TAGS => "version:version-from-tag"

      it "uses the version from DD_TAGS" do
        is_expected.to eq("version-from-tag")
      end

      context "and defined via DD_VERSION" do
        with_env Datadog::Core::Environment::Ext::ENV_VERSION => "version-from-dd-version"

        it "uses the version from DD_VERSION" do
          is_expected.to eq("version-from-dd-version")
        end
      end
    end
  end

  describe "#version=" do
    subject(:set_version) { settings.version = version }

    context "when given a value" do
      let(:version) { "0.1.0.alpha" }

      before { set_version }

      it { expect(settings.version).to eq(version) }
    end
  end

  describe "#telemetry" do
    let(:env_var_name) { "no_var" }
    let(:env_var_value) { "no_val" }

    around do |example|
      ClimateControl.modify(env_var_name => env_var_value) do
        example.run
      end
    end

    describe "#enabled" do
      subject(:enabled) { settings.telemetry.enabled }
      let(:env_var_name) { "DD_INSTRUMENTATION_TELEMETRY_ENABLED" }

      context "when DD_INSTRUMENTATION_TELEMETRY_ENABLED" do
        context "is not defined" do
          let(:env_var_value) { nil }

          context "in a development environment" do
            it { is_expected.to be false }
          end

          context "not in a development environment" do
            include_context "non-development execution environment"

            it { is_expected.to be true }
          end
        end

        [true, false].each do |value|
          context "is defined as #{value}" do
            let(:env_var_value) { value.to_s }

            it { is_expected.to be value }
          end
        end
      end
    end

    describe "#enabled=" do
      let(:env_var_name) { "DD_INSTRUMENTATION_TELEMETRY_ENABLED" }
      let(:env_var_value) { "true" }

      it "updates the #enabled setting" do
        expect { settings.telemetry.enabled = false }
          .to change { settings.telemetry.enabled }
          .from(true)
          .to(false)
      end
    end

    describe "#agentless_enabled" do
      subject(:agentless_enabled) { settings.telemetry.agentless_enabled }

      it { is_expected.to be false }
    end

    describe "#agentless_enabled=" do
      it "updates the #agentless_enabled setting" do
        expect { settings.telemetry.agentless_enabled = true }
          .to change { settings.telemetry.agentless_enabled }
          .from(false)
          .to(true)
      end
    end

    describe "#metrics_enabled" do
      subject(:metrics_enabled) { settings.telemetry.metrics_enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_TELEMETRY_METRICS_ENABLED", default: true
    end

    describe "#metrics_enabled=" do
      let(:env_var_name) { "DD_TELEMETRY_METRICS_ENABLED" }
      let(:env_var_value) { "true" }

      it "updates the #metrics_enabled setting" do
        expect { settings.telemetry.metrics_enabled = false }
          .to change { settings.telemetry.metrics_enabled }
          .from(true)
          .to(false)
      end
    end

    describe "#log_collection_enabled" do
      subject(:log_collection_enabled) { settings.telemetry.log_collection_enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_TELEMETRY_LOG_COLLECTION_ENABLED", default: true
    end

    describe "#log_collection_enabled=" do
      let(:env_var_name) { "DD_TELEMETRY_LOG_COLLECTION_ENABLED" }
      let(:env_var_value) { "true" }

      it "updates the #log_collection_enabled setting" do
        expect { settings.telemetry.log_collection_enabled = false }
          .to change { settings.telemetry.log_collection_enabled }
          .from(true)
          .to(false)
      end
    end

    describe "#heartbeat_interval" do
      subject(:heartbeat_interval_seconds) { settings.telemetry.heartbeat_interval_seconds }
      let(:env_var_name) { "DD_TELEMETRY_HEARTBEAT_INTERVAL" }

      context "when DD_TELEMETRY_HEARTBEAT_INTERVAL" do
        context "is not defined" do
          let(:env_var_value) { nil }

          it { is_expected.to eq 60.0 }
        end

        context "is defined" do
          let(:env_var_value) { "1.1" }

          it { is_expected.to eq 1.1 }
        end
      end
    end

    describe "#heartbeat_interval=" do
      let(:env_var_name) { "DD_TELEMETRY_HEARTBEAT_INTERVAL" }
      let(:env_var_value) { "1.1" }

      it "updates the #heartbeat_interval setting" do
        expect { settings.telemetry.heartbeat_interval_seconds = 2.2 }
          .to change { settings.telemetry.heartbeat_interval_seconds }.from(1.1).to(2.2)
      end
    end

    describe "#metrics_aggregation_interval_seconds" do
      subject(:metrics_aggregation_interval_seconds) { settings.telemetry.metrics_aggregation_interval_seconds }
      let(:env_var_name) { "DD_TELEMETRY_METRICS_AGGREGATION_INTERVAL" }

      context "when DD_TELEMETRY_METRICS_AGGREGATION_INTERVAL" do
        context "is not defined" do
          let(:env_var_value) { nil }

          it { is_expected.to eq 10.0 }
        end

        context "is defined" do
          let(:env_var_value) { "1.1" }

          it { is_expected.to eq 1.1 }
        end
      end
    end

    describe "#metrics_aggregation_interval_seconds=" do
      let(:env_var_name) { "DD_TELEMETRY_METRICS_AGGREGATION_INTERVAL" }
      let(:env_var_value) { "1.1" }

      it "updates the #metrics_aggregation_interval_seconds setting" do
        expect { settings.telemetry.metrics_aggregation_interval_seconds = 2.2 }
          .to change { settings.telemetry.metrics_aggregation_interval_seconds }.from(1.1).to(2.2)
      end
    end

    describe "#install_id" do
      subject(:install_id) { settings.telemetry.install_id }
      let(:env_var_name) { "DD_INSTRUMENTATION_INSTALL_ID" }

      context "when DD_INSTRUMENTATION_INSTALL_ID" do
        context "is not defined" do
          let(:env_var_value) { nil }

          it { is_expected.to eq nil }
        end

        context "is defined" do
          let(:env_var_value) { "68e75c48-57ca-4a12-adfc-575c4b05fcbe" }

          it { is_expected.to eq "68e75c48-57ca-4a12-adfc-575c4b05fcbe" }
        end
      end
    end

    describe "#install_id=" do
      let(:env_var_name) { "DD_INSTRUMENTATION_INSTALL_ID" }
      let(:env_var_value) { "68e75c48-57ca-4a12-adfc-575c4b05fcbe" }

      it "updates the #install_id setting" do
        expect { settings.telemetry.install_id = "abc123" }
          .to change { settings.telemetry.install_id }
          .from("68e75c48-57ca-4a12-adfc-575c4b05fcbe")
          .to("abc123")
      end
    end

    describe "#install_type" do
      subject(:install_id) { settings.telemetry.install_type }
      let(:env_var_name) { "DD_INSTRUMENTATION_INSTALL_TYPE" }

      context "when DD_INSTRUMENTATION_INSTALL_TYPE" do
        context "is not defined" do
          let(:env_var_value) { nil }

          it { is_expected.to eq nil }
        end

        context "is defined" do
          let(:env_var_value) { "k8s_single_step" }

          it { is_expected.to eq "k8s_single_step" }
        end
      end
    end

    describe "#install_type=" do
      let(:env_var_name) { "DD_INSTRUMENTATION_INSTALL_TYPE" }
      let(:env_var_value) { "k8s_single_step" }

      it "updates the #install_type setting" do
        expect { settings.telemetry.install_type = "abc123" }
          .to change { settings.telemetry.install_type }
          .from("k8s_single_step")
          .to("abc123")
      end
    end

    describe "#install_time" do
      subject(:install_id) { settings.telemetry.install_time }
      let(:env_var_name) { "DD_INSTRUMENTATION_INSTALL_TIME" }

      context "when DD_INSTRUMENTATION_INSTALL_TIME" do
        context "is not defined" do
          let(:env_var_value) { nil }

          it { is_expected.to eq nil }
        end

        context "is defined" do
          let(:env_var_value) { "1703188212" }

          it { is_expected.to eq "1703188212" }
        end
      end
    end

    describe "#install_time=" do
      let(:env_var_name) { "DD_INSTRUMENTATION_INSTALL_TIME" }
      let(:env_var_value) { "1703188212" }

      it "updates the #install_time setting" do
        expect { settings.telemetry.install_time = "abc123" }
          .to change { settings.telemetry.install_time }
          .from("1703188212")
          .to("abc123")
      end
    end

    describe "#shutdown_timeout_seconds" do
      subject(:shutdown_timeout_seconds) { settings.telemetry.shutdown_timeout_seconds }

      it { is_expected.to eq 1.0 }
    end

    describe "#shutdown_timeout_seconds=" do
      it "updates the #shutdown_timeout_seconds setting" do
        expect { settings.telemetry.shutdown_timeout_seconds = 42.0 }
          .to change { settings.telemetry.shutdown_timeout_seconds }
          .from(1.0)
          .to(42.0)
      end
    end
  end

  describe "#remote" do
    describe "#enabled" do
      subject(:enabled) { settings.remote.enabled }

      context "when #{Datadog::Core::Remote::Ext::ENV_ENABLED}" do
        around do |example|
          ClimateControl.modify(Datadog::Core::Remote::Ext::ENV_ENABLED => environment) do
            example.run
          end
        end

        context "is not defined" do
          let(:environment) { nil }

          context "in a development environment" do
            it { is_expected.to be false }
          end

          context "not in a development environment" do
            include_context "non-development execution environment"

            it { is_expected.to be true }
          end
        end

        context "is defined" do
          let(:environment) { "true" }

          it { is_expected.to be true }
        end
      end
    end

    describe "#enabled=" do
      include_context "non-development execution environment"

      it "updates the #enabled setting" do
        expect { settings.remote.enabled = false }
          .to change { settings.remote.enabled }
          .from(true)
          .to(false)
      end
    end

    describe "#poll_interval_seconds" do
      subject(:enabled) { settings.remote.poll_interval_seconds }

      context "when #{Datadog::Core::Remote::Ext::ENV_POLL_INTERVAL_SECONDS}" do
        around do |example|
          ClimateControl.modify(Datadog::Core::Remote::Ext::ENV_POLL_INTERVAL_SECONDS => environment) do
            example.run
          end
        end

        context "is not defined" do
          let(:environment) { nil }

          it { is_expected.to eq 5.0 }
        end

        context "is defined" do
          let(:environment) { "1" }

          it { is_expected.to eq 1.0 }
        end
      end
    end

    describe "#poll_interval_seconds=" do
      it "updates the #poll_interval_seconds setting" do
        expect { settings.remote.poll_interval_seconds = 1.0 }
          .to change { settings.remote.poll_interval_seconds }
          .from(5.0)
          .to(1.0)
      end
    end

    describe "#boot_timeout_seconds" do
      subject(:enabled) { settings.remote.boot_timeout_seconds }

      context "when #{Datadog::Core::Remote::Ext::ENV_BOOT_TIMEOUT_SECONDS}" do
        around do |example|
          ClimateControl.modify(Datadog::Core::Remote::Ext::ENV_BOOT_TIMEOUT_SECONDS => environment) do
            example.run
          end
        end

        context "is not defined" do
          let(:environment) { nil }

          it { is_expected.to eq 1.0 }
        end

        context "is defined" do
          let(:environment) { "2" }

          it { is_expected.to eq 2.0 }
        end
      end
    end

    describe "#boot_timeout_seconds=" do
      it "updates the #boot_timeout_seconds setting" do
        expect { settings.remote.boot_timeout_seconds = 2.0 }
          .to change { settings.remote.boot_timeout_seconds }
          .from(1.0)
          .to(2.0)
      end
    end

    describe "#service" do
      subject(:service) { settings.remote.service }

      context "defaults to nil" do
        it { is_expected.to be nil }
      end
    end

    describe "#service=" do
      it "updates the #service setting" do
        expect { settings.remote.service = "foo" }
          .to change { settings.remote.service }
          .from(nil)
          .to("foo")
      end
    end
  end

  describe "#crashtracking" do
    describe "#enabled" do
      subject(:crashtracking_enabled) { settings.crashtracking.enabled }

      it_behaves_like "a binary setting with", env_variable: "DD_CRASHTRACKING_ENABLED", default: true
    end

    describe "#enabled=" do
      it "updates the #enabled setting" do
        expect { settings.crashtracking.enabled = false }
          .to change { settings.crashtracking.enabled }
          .from(true).to(false)
      end
    end
  end

  describe "#apm" do
    describe "#tracing" do
      describe "#enabled" do
        subject(:apm_tracing_enabled) { settings.apm.tracing.enabled }

        it_behaves_like "a binary setting with", env_variable: "DD_APM_TRACING_ENABLED", default: true
      end

      describe "#enabled=" do
        it "updates the #enabled setting" do
          expect { settings.apm.tracing.enabled = false }
            .to change { settings.apm.tracing.enabled }
            .from(true).to(false)
        end
      end
    end
  end
end

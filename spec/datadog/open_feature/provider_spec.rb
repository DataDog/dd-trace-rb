# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "open_feature/sdk"
require "datadog/open_feature/provider"
require "datadog/open_feature/evaluation_engine"
require "datadog/open_feature/hooks/flag_eval_metrics_hook"
require "datadog/open_feature/hooks/flag_eval_evp_hook"
require "datadog/open_feature/flag_evaluation/writer"
require "datadog/open_feature/hooks/span_enrichment_hook"
require "datadog/open_feature/hooks/debug_logging_hook"

RSpec.describe Datadog::OpenFeature, ".activate_provider" do
  subject(:activate_provider) { described_class.activate_provider(provider) }

  let(:provider) { instance_double(Datadog::OpenFeature::Provider, shutdown?: provider_shutdown) }
  let(:second_provider) { instance_double(Datadog::OpenFeature::Provider, shutdown?: false) }
  let(:provider_shutdown) { false }
  let(:component) { instance_double(Datadog::OpenFeature::Component) }
  let(:activation) do
    instance_double(
      Datadog::OpenFeature::Activation,
      activate: component,
      deactivate: nil,
      failure: activation_failure,
    )
  end
  let(:activation_failure) { nil }
  let(:replacement_activation) do
    instance_double(Datadog::OpenFeature::Activation, activate: component)
  end
  let(:components) do
    instance_double(
      Datadog::Core::Configuration::Components,
      open_feature_activation: activation,
    )
  end

  before do
    allow(Datadog).to receive(:send).and_call_original
    allow(Datadog).to receive(:send).with(:components).and_return(components)
    allow(Datadog).to receive(:send).with(:components, allow_initialization: false).and_return(components)
    allow(Datadog).to receive(:send).with(:safely_synchronize).and_yield
  end

  after do
    described_class.deactivate_provider(provider)
    described_class.deactivate_provider(second_provider)
  end

  it "adopts the provider through the active component tree" do
    expect(activate_provider).to eq([component, nil])
    expect(activation).to have_received(:activate).with(provider)
  end

  it "reattaches the adopted provider to a replacement component tree" do
    activate_provider

    described_class.reattach(replacement_activation)

    expect(replacement_activation).to have_received(:activate).with(provider)
  end

  it "does not detach the adopted provider for a different instance" do
    other_provider = instance_double(Datadog::OpenFeature::Provider)
    activate_provider

    described_class.deactivate_provider(other_provider)
    described_class.reattach(replacement_activation)

    expect(replacement_activation).to have_received(:activate).with(provider)
  end

  it "does not reattach a provider after it is deactivated" do
    activate_provider

    described_class.deactivate_provider(provider)
    described_class.reattach(replacement_activation)

    expect(replacement_activation).not_to have_received(:activate)
  end

  it "reattaches every provider except the deactivated instance" do
    activate_provider
    described_class.activate_provider(second_provider)

    described_class.deactivate_provider(provider)
    described_class.reattach(replacement_activation)

    expect(replacement_activation).not_to have_received(:activate).with(provider)
    expect(replacement_activation).to have_received(:activate).with(second_provider)
  end

  context "when delivery cannot be activated" do
    let(:component) { nil }
    let(:activation_failure) { "Feature Flags Remote Configuration is unavailable" }

    it do
      expect(activate_provider).to eq([nil, "Feature Flags Remote Configuration is unavailable"])
    end

    it "retains the provider for a later activation attempt" do
      activate_provider

      described_class.reattach(replacement_activation)

      expect(replacement_activation).to have_received(:activate).with(provider)
    end
  end

  context "when the provider is shut down" do
    let(:provider_shutdown) { true }

    it "does not adopt the provider" do
      expect(activate_provider).to eq([nil, nil])
      expect(activation).not_to have_received(:activate)
    end
  end
end

RSpec.describe Datadog::OpenFeature, ".deactivate_provider" do
  subject(:deactivate_provider) { described_class.deactivate_provider(provider) }

  let(:provider) { instance_double(Datadog::OpenFeature::Provider) }
  let(:activation) { instance_double(Datadog::OpenFeature::Activation, deactivate: nil) }
  let(:components) do
    instance_double(
      Datadog::Core::Configuration::Components,
      open_feature_activation: activation,
    )
  end

  before do
    allow(Datadog).to receive(:send).and_call_original
    allow(Datadog).to receive(:send).with(:components, allow_initialization: false).and_return(components)
    allow(Datadog).to receive(:send).with(:safely_synchronize).and_yield
  end

  it "detaches the provider through the active component tree" do
    deactivate_provider

    expect(activation).to have_received(:deactivate).with(provider)
  end
end

RSpec.describe Datadog::OpenFeature::Provider do
  before do
    allow(telemetry).to receive(:report)
    allow(Datadog::OpenFeature).to receive(:engine).and_return(engine)
    allow(Datadog::OpenFeature).to receive(:deactivate_provider).with(provider)
  end

  let(:engine) { Datadog::OpenFeature::EvaluationEngine.new(telemetry: telemetry, logger: logger) }
  let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component) }
  # Allows warn so a logging regression in init fails an example instead of blocking the queue-driven ones.
  let(:logger) { instance_double(Datadog::Core::Logger, error: nil, debug: nil, debug?: false, warn: nil) }

  subject(:provider) { described_class.new }

  describe "experimentation opt-out configuration" do
    let(:provider) { described_class.new(experimentation_opt_out_mode: :disabled) }
    let(:mode) { nil }
    let(:environment_mode) { nil }
    let(:native_supported) { true }
    subject(:configured_provider) { described_class.new(experimentation_opt_out_mode: mode) }

    before do
      allow(Datadog::Core::FeatureFlags::Configuration).to receive(:method_defined?).and_call_original
      allow(Datadog::Core::FeatureFlags::Configuration).to receive(:method_defined?)
        .with(:get_assignment_with_options).and_return(native_supported)
      allow(Datadog::Core::FeatureFlags::Configuration).to receive(:method_defined?)
        .with(:get_assignment_with_opt_out_mode).and_return(native_supported)
      allow(engine).to receive(:fetch_value).and_return(
        Datadog::OpenFeature::ResolutionDetails.build_error(
          value: false, error_code: "PROVIDER_NOT_READY", error_message: "Waiting for configuration",
        ),
      )
    end

    around do |example|
      ClimateControl.modify("DD_FEATURE_FLAGS_EXPERIMENTATION_OPT_OUT_MODE" => environment_mode) { example.run }
    end

    [
      [nil, nil, :disabled],
      [nil, "", :disabled],
      [nil, " disabled ", :disabled],
      [nil, " IMMEDIATE ", :immediate],
      [nil, " FUTURE_EXPERIMENTS_ONLY ", :future_experiments_only],
      [:disabled, "immediate", :disabled],
      [:immediate, "disabled", :immediate],
      [:disabled, "unsupported", :disabled],
      [:immediate, "unsupported", :immediate],
      [:future_experiments_only, "unsupported", :future_experiments_only],
      [:disabled, "future_experiments_only", :disabled],
    ].each do |explicit_mode, env_mode, expected_mode|
      context "with explicit #{explicit_mode.inspect} and environment #{env_mode.inspect}" do
        let(:mode) { explicit_mode }
        let(:environment_mode) { env_mode }

        it "passes the resolved mode into evaluation" do
          configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false)
          expect(engine).to have_received(:fetch_value).with(
            "flag", default_value: false, expected_type: :boolean, evaluation_context: nil,
            experimentation_opt_out_mode: expected_mode,
          )
        end
      end
    end

    context "with an unsupported environment mode" do
      let(:environment_mode) { "unsupported" }

      it "rejects construction" do
        expect { configured_provider }.to raise_error(ArgumentError, /disabled, immediate, or future_experiments_only/)
      end
    end

    [:disabled, :immediate, :future_experiments_only].product([false, true]).each do |experiment_mode, telemetry_enabled|
      context "with experimentation #{experiment_mode} and telemetry opt-out #{telemetry_enabled}" do
        let(:mode) { experiment_mode }
        let(:flag_eval_metrics_hook) { instance_double(Datadog::OpenFeature::Hooks::FlagEvalMetricsHook) }
        let(:flag_eval_evp_hook) { instance_double(Datadog::OpenFeature::Hooks::FlagEvalEVPHook) }
        let(:component) do
          instance_double(
            Datadog::OpenFeature::Component,
            flag_eval_metrics_hook: flag_eval_metrics_hook,
            flag_eval_evp_hook: flag_eval_evp_hook,
            exposure_logging_hook: nil,
            debug_logging_hook: nil,
          )
        end
        let(:components) { instance_double(Datadog::Core::Configuration::Components, open_feature: component) }
        subject(:configured_provider) do
          described_class.new(
            experimentation_opt_out_mode: mode,
            enable_evaluation_telemetry_opt_out_parameter: telemetry_enabled,
          )
        end

        before { allow(Datadog).to receive(:send).with(:components).and_return(components) }

        it "keeps the controls independent" do
          configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false)
          expect(engine).to have_received(:fetch_value).with(
            "flag", default_value: false, expected_type: :boolean, evaluation_context: nil,
            experimentation_opt_out_mode: experiment_mode,
          )
          if telemetry_enabled
            expect(configured_provider.hooks.first).to be(flag_eval_metrics_hook)
            expect(configured_provider.hooks.last).to be_a(Datadog::OpenFeature::Hooks::EvaluationTelemetryOptOutHook)
          else
            expect(configured_provider.hooks).to eq([flag_eval_metrics_hook, flag_eval_evp_hook])
          end
        end
      end
    end

    context "with an unsupported explicit mode" do
      let(:mode) { :unknown }

      it "rejects construction" do
        expect { configured_provider }.to raise_error(ArgumentError, /disabled, immediate, or future_experiments_only/)
      end
    end

    context "when native support is unavailable" do
      let(:native_supported) { false }
      let(:mode) { :immediate }

      it "rejects activation rather than permitting experiment enrollment" do
        expect { configured_provider }.to raise_error(ArgumentError, /requires a libdatadog build/)
      end

      context "when disabled" do
        let(:mode) { :disabled }

        it { expect { configured_provider }.not_to raise_error }
      end

      context "with future mode" do
        let(:mode) { :future_experiments_only }

        it "rejects activation" do
          expect { configured_provider }.to raise_error(ArgumentError, /requires a libdatadog build with opt-out modes/)
        end
      end
    end

    context "when only immediate native support is available" do
      before do
        allow(Datadog::Core::FeatureFlags::Configuration).to receive(:method_defined?)
          .with(:get_assignment_with_opt_out_mode).and_return(false)
      end

      context "with immediate mode" do
        let(:mode) { :immediate }

        it { expect { configured_provider }.not_to raise_error }
      end

      context "with future mode" do
        let(:mode) { :future_experiments_only }

        it { expect { configured_provider }.to raise_error(ArgumentError, /requires a libdatadog build/) }
      end
    end

    it "keeps the construction-time mode after configuration changes" do
      configured_provider
      Datadog.configuration.feature_flags.experimentation_opt_out_mode = "immediate"
      configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false)

      expect(engine).to have_received(:fetch_value).with(
        "flag", default_value: false, expected_type: :boolean, evaluation_context: nil,
        experimentation_opt_out_mode: :disabled,
      )
    end

    def activate_feature_flags
      Datadog.configuration.feature_flags.enabled = true
      Datadog.configuration.feature_flags.configuration_source = "agentless"
      stub_const("Datadog::Core::LIBDATADOG_API_FAILURE", nil)
    end

    [:kill_switch, :offline, :unknown_source, :legacy_disabled, :unloaded_extension].each do |inactive_reason|
      context "when initially inactive through #{inactive_reason}" do
        let(:mode) { +"unsupported" }
        let(:native_supported) { false }

        before do
          case inactive_reason
          when :kill_switch
            Datadog.configuration.feature_flags.enabled = false
          when :offline, :unknown_source
            Datadog.configuration.feature_flags.configuration_source = inactive_reason.to_s
          when :legacy_disabled
            Datadog.configuration.open_feature.enabled = false
          when :unloaded_extension
            stub_const("Datadog::Core::LIBDATADOG_API_FAILURE", "extension unavailable")
          end
        end

        it "constructs without validating the unused policy or native support" do
          expect { configured_provider }.not_to raise_error
          expect(Datadog::Core::FeatureFlags::Configuration).not_to have_received(:method_defined?)
        end

        it "returns the existing default when no engine is available" do
          allow(Datadog::OpenFeature).to receive(:engine).and_return(nil)
          result = configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false)

          expect(result.value).to be(false)
          expect(result.error_code).to eq("PROVIDER_FATAL")
          expect(engine).not_to have_received(:fetch_value)
        end

        [nil, "2026-10-01T00:00:00Z"].each do |cutoff|
          it "rejects a captured invalid policy before evaluation with cutoff #{cutoff.inspect}" do
            configured_provider
            activate_feature_flags
            mode.replace("disabled")
            Datadog.configuration.feature_flags.experimentation_opt_out_mode = "disabled"
            context = if cutoff
              ::OpenFeature::SDK::EvaluationContext.new(dd_experimentation_opt_out_at: cutoff)
            end

            result = configured_provider.fetch_boolean_value(
              flag_key: "flag", default_value: false, evaluation_context: context,
            )

            expect(result.value).to be(false)
            expect(result.error_code).to eq("GENERAL")
            expect(result.error_message).to include("Experimentation opt-out mode must be")
            expect(engine).not_to have_received(:fetch_value)
            expect(result.flag_metadata).not_to include(Datadog::OpenFeature::Ext::METADATA_DO_LOG)
          end
        end

        [:immediate, :future_experiments_only].each do |requested_mode|
          context "with deferred #{requested_mode}" do
            let(:mode) { requested_mode }

            it "rejects missing native support without caching a disabled fallback" do
              configured_provider
              activate_feature_flags
              result = configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false)
              expect(result.value).to be(false)
              expect(result.error_code).to eq("GENERAL")
              expect(result.error_message).to include("requires a libdatadog build")
              expect(engine).not_to have_received(:fetch_value)

              allow(Datadog::Core::FeatureFlags::Configuration).to receive(:method_defined?).and_return(true)
              configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false)
              expect(engine).to have_received(:fetch_value).with(
                "flag", default_value: false, expected_type: :boolean, evaluation_context: nil,
                experimentation_opt_out_mode: requested_mode,
              )
            end
          end
        end

        context "with an explicit disabled override" do
          let(:mode) { :disabled }
          let(:environment_mode) { "unsupported" }

          it "keeps the override without requiring native opt-out support" do
            configured_provider
            activate_feature_flags
            configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false)
            expect(engine).to have_received(:fetch_value).with(
              "flag", default_value: false, expected_type: :boolean, evaluation_context: nil,
              experimentation_opt_out_mode: :disabled,
            )
          end
        end
      end
    end
  end

  describe "invalid opt-out containers" do
    let(:provider) { described_class.new(experimentation_opt_out_mode: :disabled) }
    let(:configured_provider) { described_class.new(experimentation_opt_out_mode: :immediate) }
    let(:configuration) do
      instance_double(Datadog::Core::FeatureFlags::Configuration, observe_full_evaluation_data: false)
    end

    before do
      allow(Datadog::Core::FeatureFlags::Configuration).to receive(:method_defined?).and_call_original
      allow(Datadog::Core::FeatureFlags::Configuration).to receive(:method_defined?)
        .with(:get_assignment_with_options).and_return(true)
      allow(Datadog::Core::FeatureFlags::Configuration).to receive(:new).and_return(configuration)
      engine.reconfigure!('{"flags":{}}')
    end

    [[], {"timestamp" => "2026-10-19T12:00:00Z"}].each do |value|
      it "rejects #{value.class} before conversion to native attributes" do
        context = ::OpenFeature::SDK::EvaluationContext.new(
          targeting_key: "subject", dd_experimentation_opt_out_at: value,
        )
        expect(configuration).not_to receive(:get_assignment)

        result = configured_provider.fetch_boolean_value(flag_key: "flag", default_value: false, evaluation_context: context)

        expect(result.value).to be(false)
        expect(result.error_code).to eq("INVALID_CONTEXT")
        expect(result.error_message).to include(
          "dd_experimentation_opt_out_at", "RFC3339", "supply a valid timestamp", "omit the attribute",
        )
        expect(context.fields["dd_experimentation_opt_out_at"]).to eq(value)
      end
    end
  end

  describe "native opt-out string boundaries" do
    let(:provider) do
      unless Datadog::Core::FeatureFlags::Configuration.method_defined?(:get_assignment_with_opt_out_mode)
        skip "Requires a libdatadog build with opt-out modes"
      end

      described_class.new(experimentation_opt_out_mode: mode)
    end
    let(:mode) { :disabled }

    let(:flag_configuration) do
      JSON.generate(
        "createdAt" => "2026-01-01T00:00:00Z", "environment" => {"name" => "test"},
        "flags" => {"feature" => {
          "key" => "feature", "enabled" => true, "variationType" => "STRING",
          "variations" => {
            "experiment" => {"key" => "experiment", "value" => "experiment"},
            "ordinary" => {"key" => "ordinary", "value" => "ordinary"},
          },
          "allocations" => [
            {"key" => "experiment", "doLog" => true, "randomizationActivatedAt" => "2025-01-01T00:00:00Z",
             "splits" => [{"variationKey" => "experiment", "shards" => []}]},
            {"key" => "ordinary", "doLog" => false, "splits" => [{"variationKey" => "ordinary", "shards" => []}]},
          ],
        }},
      )
    end

    before { engine.reconfigure!(flag_configuration) }

    [:disabled, :immediate, :future_experiments_only].each do |selected_mode|
      context "in #{selected_mode} mode" do
        let(:mode) { selected_mode }

        ["\xFF".b, (+"\xFF").force_encoding(Encoding::UTF_8),
          "2026-10-01T00:00:00Z".encode(Encoding::UTF_16LE),
          "2026-\u00a010-01T00:00:00Z"].each do |timestamp|
          it "rejects invalid native timestamp bytes #{timestamp.inspect} only when enabled" do
            context = ::OpenFeature::SDK::EvaluationContext.new(
              "targeting_key" => "subject", "dd_experimentation_opt_out_at" => timestamp,
            )
            result = provider.fetch_string_value(flag_key: "feature", default_value: "default", evaluation_context: context)
            expect(result.value).to eq((mode == :disabled) ? "experiment" : "default")
            expect(result.error_code).to eq((mode == :disabled) ? nil : "INVALID_CONTEXT")
            expect(context.fields["dd_experimentation_opt_out_at"].encoding).to eq(timestamp.encoding)
          end
        end

        ["2026-10-01T00:00:00Z".b, "2026-10-01T00:00:00Z"].each do |timestamp|
          it "preserves valid native timestamp bytes #{timestamp.inspect}" do
            context = ::OpenFeature::SDK::EvaluationContext.new(
              "targeting_key" => "subject", "dd_experimentation_opt_out_at" => timestamp,
            )
            result = provider.fetch_string_value(flag_key: "feature", default_value: "default", evaluation_context: context)
            expect(result.value).to eq((mode == :immediate) ? "ordinary" : "experiment")
            expect(result.error_code).to be_nil
            expect(context.fields["dd_experimentation_opt_out_at"].encoding).to eq(timestamp.encoding)
          end
        end

        it "does not alias an attribute containing NUL to the opt-out key" do
          context = ::OpenFeature::SDK::EvaluationContext.new(
            "targeting_key" => "subject", "dd_experimentation_opt_out_at\0suffix" => "invalid",
          )
          result = provider.fetch_string_value(flag_key: "feature", default_value: "default", evaluation_context: context)
          expect(result.value).to eq("experiment")
          expect(result.error_code).to be_nil
        end
      end
    end

    [:immediate, :future_experiments_only].product([:explicit, :configuration]).each do |requested_mode, source|
      context "when #{requested_mode} is captured from #{source} while offline" do
        let(:mode) { (source == :explicit) ? requested_mode.to_s.dup : nil }
        let(:setting) { requested_mode.to_s.dup }
        let(:provider) do
          unless Datadog::Core::FeatureFlags::Configuration.method_defined?(:get_assignment_with_opt_out_mode)
            skip "Requires a libdatadog build with opt-out modes"
          end

          Datadog.configuration.feature_flags.configuration_source = "offline"
          Datadog.configuration.feature_flags.experimentation_opt_out_mode = setting
          described_class.new(experimentation_opt_out_mode: mode)
        end

        it "preserves the requested policy through activation and configuration arrival" do
          waiting_engine = Datadog::OpenFeature::EvaluationEngine.new(telemetry: telemetry, logger: logger)
          allow(Datadog::OpenFeature).to receive(:engine).and_return(waiting_engine)
          provider
          setting.replace("disabled")
          mode&.replace("disabled")
          Datadog.configuration.feature_flags.configuration_source = "agentless"
          Datadog.configuration.feature_flags.experimentation_opt_out_mode = "disabled"
          context = ::OpenFeature::SDK::EvaluationContext.new(
            targeting_key: "subject", dd_experimentation_opt_out_at: "2024-01-01T00:00:00Z",
          )

          result = provider.fetch_string_value(flag_key: "feature", default_value: "default", evaluation_context: context)
          expect(result.value).to eq("default")
          expect(result.error_code).to eq("PROVIDER_NOT_READY")

          waiting_engine.reconfigure!(flag_configuration)
          result = provider.fetch_string_value(flag_key: "feature", default_value: "default", evaluation_context: context)

          expect(result.value).to eq("ordinary")
          expect(result.error_code).to be_nil
          expect(result.flag_metadata).not_to include(Datadog::OpenFeature::Ext::METADATA_DO_LOG)
        end
      end
    end
  end

  describe "initialization" do
    let(:component) do
      instance_double(
        Datadog::OpenFeature::Component,
        initialization_deadline: 30.0,
        wait_for_configuration: wait_result,
        configuration_received?: false,
        wake_configuration_waiters: nil,
      )
    end
    let(:activation) do
      instance_double(Datadog::OpenFeature::Activation, activate: component, failure: activation_failure)
    end
    let(:activation_failure) { nil }
    let(:components) do
      instance_double(
        Datadog::Core::Configuration::Components,
        open_feature_activation: activation,
      )
    end
    let(:wait_result) { Datadog::OpenFeature::Component::CONFIGURATION_READY }

    before do
      allow(Datadog).to receive(:logger).and_return(logger)
      allow(Datadog::OpenFeature).to receive(:activate_provider)
        .with(provider)
        .and_return([component, activation_failure])
    end

    it "activates delivery and waits for configuration" do
      expect { provider.init }.not_to raise_error

      expect(Datadog::OpenFeature).to have_received(:activate_provider).with(provider)
      expect(component).to have_received(:wait_for_configuration)
    end

    context "when Datadog.configure replaces the component during initialization" do
      let(:replacement) do
        instance_double(
          Datadog::OpenFeature::Component,
          initialization_deadline: 90.0,
          configuration_received?: false,
          wake_configuration_waiters: nil,
        )
      end

      it "waits on the replacement until the original deadline" do
        deadlines = []
        allow(component).to receive(:wait_for_configuration) do |deadline|
          deadlines << deadline
          Datadog::OpenFeature::Component::CONFIGURATION_SHUTDOWN
        end
        allow(replacement).to receive(:wait_for_configuration) do |deadline|
          deadlines << deadline
          Datadog::OpenFeature::Component::CONFIGURATION_READY
        end
        allow(Datadog::Core::Utils::Time).to receive(:get_time).and_return(10.0)
        allow(Datadog::OpenFeature).to receive(:reactivate_provider).with(provider).and_return(replacement)

        expect { provider.init }.not_to raise_error

        expect(deadlines).to eq([30.0, 30.0])
      end

      it "keeps a lookup error that arrives after the timeout inside the lookup thread" do
        lookup = Queue.new
        lookup_threads = Queue.new
        allow(component).to receive(:wait_for_configuration)
          .and_return(Datadog::OpenFeature::Component::CONFIGURATION_SHUTDOWN)
        allow(Datadog::Core::Utils::Time).to receive(:get_time).and_return(29.95)
        allow(Datadog::OpenFeature).to receive(:reactivate_provider).with(provider) do
          lookup_threads << Thread.current
          lookup.pop
          raise "late lookup failure"
        end

        expect { provider.init }.to raise_error(RuntimeError, /timed out/)
        lookup << true

        lookup_thread = Timeout.timeout(5) { lookup_threads.pop }
        expect(lookup_thread.join(5)).to eq(lookup_thread)
      end

      it "raises a lookup error to an initialization still waiting for it" do
        allow(component).to receive(:wait_for_configuration)
          .and_return(Datadog::OpenFeature::Component::CONFIGURATION_SHUTDOWN)
        allow(Datadog::Core::Utils::Time).to receive(:get_time).and_return(10.0)
        allow(Datadog::OpenFeature).to receive(:reactivate_provider).with(provider).and_raise("lookup failure")

        expect { provider.init }.to raise_error(RuntimeError, "lookup failure")
      end

      it "times out when the replacement lookup outlasts the deadline" do
        lookup = Queue.new
        lookup_threads = Queue.new
        allow(component).to receive(:wait_for_configuration)
          .and_return(Datadog::OpenFeature::Component::CONFIGURATION_SHUTDOWN)
        allow(replacement).to receive(:wait_for_configuration)
        allow(Datadog::Core::Utils::Time).to receive(:get_time).and_return(29.95)
        allow(Datadog::OpenFeature).to receive(:reactivate_provider).with(provider) do
          lookup_threads << Thread.current
          lookup.pop
        end

        begin
          expect { provider.init }
            .to raise_error(RuntimeError, "Feature Flags provider initialization timed out while waiting for configuration")
          expect(replacement).not_to have_received(:wait_for_configuration)
        ensure
          lookup << replacement
        end

        lookup_thread = Timeout.timeout(5) { lookup_threads.pop }
        expect(lookup_thread.join(5)).to eq(lookup_thread)
      end
    end

    describe "openfeature-sdk hook support" do
      before { described_class::HOOKS_UNSUPPORTED_WARNING.send(:reset_ran_once_state_for_tests) }
      after { described_class::HOOKS_UNSUPPORTED_WARNING.send(:reset_ran_once_state_for_tests) }

      it "does not warn when the SDK runs provider hooks" do
        provider.init

        expect(logger).not_to have_received(:warn)
      end

      context "when the SDK runs no provider hooks" do
        before { hide_const("OpenFeature::SDK::Hooks::HookExecutor") }

        it "warns once and still initializes" do
          2.times { expect { provider.init }.not_to raise_error }

          expect(logger).to have_received(:warn).with(described_class::HOOKS_UNSUPPORTED_MESSAGE).once
          expect(component).to have_received(:wait_for_configuration).twice
        end
      end
    end

    it "installs the initialization ready handler once" do
      configuration = ::OpenFeature::SDK::Configuration.new
      provider.send(:attach, configuration)
      allow(configuration).to receive(:add_handler).and_call_original

      2.times { provider.init }

      expect(configuration).to have_received(:add_handler)
        .with(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, anything)
        .once
    ensure
      provider.shutdown
      configuration&.send(:reset)
    end

    it "deactivates delivery on shutdown" do
      provider.init

      provider.shutdown

      expect(Datadog::OpenFeature).to have_received(:deactivate_provider).with(provider).once
    end

    it "does not activate after shutdown begins" do
      initialization_started = SizedQueue.new(1)
      continue_initialization = SizedQueue.new(1)
      allow(Datadog::OpenFeature).to receive(:activate_provider).and_call_original
      allow(Datadog).to receive(:send).and_call_original
      allow(Datadog).to receive(:send).with(:components) do
        initialization_started.push(true)
        continue_initialization.pop
        components
      end
      allow(Datadog).to receive(:send).with(:components, allow_initialization: false).and_return(components)
      allow(Datadog).to receive(:send).with(:safely_synchronize).and_yield

      initialization = Thread.new do
        provider.init
      rescue => error
        error
      end
      initialization_started.pop

      provider.shutdown
      continue_initialization.push(true)

      expect(initialization.value.message).to eq(described_class::INITIALIZATION_CANCELLED_MESSAGE)
      expect(activation).not_to have_received(:activate)
    ensure
      continue_initialization&.push(true, true)
      initialization&.join(1)
    end

    it "does not complete initialization after shutdown while waiting" do
      wait_started = SizedQueue.new(1)
      continue_wait = SizedQueue.new(1)
      allow(component).to receive(:wait_for_configuration) do
        wait_started.push(true)
        continue_wait.pop
        Datadog::OpenFeature::Component::CONFIGURATION_READY
      end

      initialization = Thread.new do
        provider.init
      rescue => error
        error
      end
      wait_started.pop

      provider.shutdown
      continue_wait.push(true)

      expect(initialization.value.message).to eq(described_class::INITIALIZATION_CANCELLED_MESSAGE)
      expect(Datadog::OpenFeature).to have_received(:deactivate_provider).with(provider).once
    ensure
      continue_wait&.push(true, true)
      initialization&.join(1)
    end

    context "with shared configuration delivery" do
      let(:settings) do
        Datadog::Core::Configuration::Settings.new.tap do |config|
          config.feature_flags.initialization_timeout_ms = 30_000
          config.open_feature.evaluation_counts_enabled = false
        end
      end
      let(:agent_settings) { Datadog::Core::Configuration::AgentSettingsResolver.call(settings) }
      let(:component) do
        Datadog::OpenFeature::Component.new(settings, agent_settings, logger: logger, telemetry: telemetry)
      end
      let(:second_provider) { described_class.new }

      before do
        allow(component.engine).to receive(:reconfigure!)
        allow(Datadog::OpenFeature).to receive(:activate_provider).with(second_provider).and_return([component, nil])
        allow(Datadog::OpenFeature).to receive(:deactivate_provider).with(second_provider)
      end

      after do
        provider.shutdown
        second_provider.shutdown
        component.shutdown!
      end

      it "cancels only the departing provider while another provider waits" do
        wait_started = SizedQueue.new(4)
        allow_any_instance_of(ConditionVariable).to receive(:wait).and_wrap_original do |method, *arguments|
          wait_started.push(Thread.current, true)
          method.call(*arguments)
        end
        component
        initializations = [provider, second_provider].map do |waiting_provider|
          Thread.new do
            waiting_provider.init
          rescue => error
            error
          end
        end
        Timeout.timeout(1) { 2.times { wait_started.pop } }

        provider.shutdown

        expect(initializations.first.join(1)).to eq(initializations.first)
        expect(initializations.first.value.message).to eq(described_class::INITIALIZATION_CANCELLED_MESSAGE)
        expect(initializations.last).to be_alive

        component.reconfigure!("configuration")
        expect(initializations.last.join(1)).to eq(initializations.last)
        expect(initializations.last.value).not_to be_a(Exception)
        expect(component.wait_for_configuration).to eq(:ready)
      ensure
        initializations&.each do |initialization|
          initialization.kill
          initialization.join(1)
        end
      end

      it "cancels shutdown between waiter registration and entering the wait" do
        allow(component).to receive(:wait_for_configuration).and_wrap_original do |method, &cancelled|
          provider.shutdown
          method.call(&cancelled)
        end

        expect { Timeout.timeout(1) { provider.init } }
          .to raise_error(RuntimeError, described_class::INITIALIZATION_CANCELLED_MESSAGE)
      end
    end

    context "when no delivery source can start" do
      let(:component) { nil }
      let(:activation_failure) { "Feature Flags Remote Configuration is unavailable" }

      it "fails without waiting for the initialization timeout" do
        expect { provider.init }
          .to raise_error(RuntimeError, "Feature Flags Remote Configuration is unavailable")
      end
    end

    context "when initialization times out" do
      let(:wait_result) { Datadog::OpenFeature::Component::CONFIGURATION_TIMEOUT }

      it "raises and logs an error" do
        expect { provider.init }.to raise_error(RuntimeError, /initialization timed out/)

        expect(logger).to have_received(:error).with(/initialization timed out/)
      end

      describe "OpenFeature SDK events" do
        let(:configuration) { ::OpenFeature::SDK::Configuration.new }
        let(:events) { [] }

        before do
          configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR, ->(_) { events << :error })
          configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, ->(_) { events << :ready })
        end

        after do
          provider.shutdown
          configuration.send(:reset)
        end

        it "reports ERROR on timeout and READY when configuration arrives later" do
          expect { configuration.set_provider_and_wait(provider) }
            .to raise_error(::OpenFeature::SDK::ProviderInitializationError)
          expect(events).to eq([:error])

          provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)

          expect(events).to eq([:error, :ready])
        end

        it "preserves ERROR then READY ordering when configuration races the SDK error" do
          allow(provider).to receive(:install_error_handler).and_wrap_original do |method|
            method.call
            provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)
          end

          expect { configuration.set_provider_and_wait(provider) }
            .to raise_error(::OpenFeature::SDK::ProviderInitializationError)

          expect(events).to eq([:error, :ready])
        end

        it "does not report READY when raced configuration is withdrawn before the SDK error" do
          configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE, ->(_) { events << :stale })
          allow(provider).to receive(:install_error_handler).and_wrap_original do |method|
            method.call
            provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)
            provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_LOST)
          end

          expect { configuration.set_provider_and_wait(provider) }
            .to raise_error(::OpenFeature::SDK::ProviderInitializationError)

          expect(events).to eq([:stale, :error])
        end

        it "recovers after configuration is lost and restored before the SDK error" do
          configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE, ->(_) { events << :stale })
          allow(provider).to receive(:install_error_handler).and_wrap_original do |method|
            method.call
            provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)
            provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_LOST)
            provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)
          end

          expect { configuration.set_provider_and_wait(provider) }
            .to raise_error(::OpenFeature::SDK::ProviderInitializationError)

          expect(events).to eq([:stale, :error, :ready])
          expect(configuration.send(:provider_state, provider)).to eq(::OpenFeature::SDK::ProviderState::READY)

          provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_LOST)
          provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)
          expect(events).to eq([:stale, :error, :ready, :stale, :ready])
        end

        [:before_registration, :during_registration].each do |shutdown_timing|
          it "removes the error callback when shutdown occurs #{shutdown_timing}" do
            if shutdown_timing == :before_registration
              allow(provider).to receive(:install_error_handler).and_wrap_original do |method|
                provider.shutdown
                method.call
              end
            else
              allow(configuration).to receive(:add_handler).and_wrap_original do |method, event, handler|
                provider.shutdown if event == ::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR
                method.call(event, handler)
              end
            end
            expect(provider).not_to receive(:provider_error)

            expect { configuration.set_provider_and_wait(provider) }
              .to raise_error(::OpenFeature::SDK::ProviderInitializationError)
            provider.emit_event(::OpenFeature::SDK::ProviderEvent::PROVIDER_ERROR)
          end
        end
      end
    end

    it "emits configuration-changed after successful initialization" do
      configuration = ::OpenFeature::SDK::Configuration.new
      events = []
      configuration.add_handler(
        ::OpenFeature::SDK::ProviderEvent::PROVIDER_CONFIGURATION_CHANGED,
        ->(_) { events << :changed },
      )
      configuration.set_provider_and_wait(provider)

      provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_CHANGED)

      expect(events).to eq([:changed])
    ensure
      provider.shutdown
      configuration&.send(:reset)
    end

    it "emits STALE when configuration is lost and READY when it returns" do
      configuration = ::OpenFeature::SDK::Configuration.new
      events = []
      configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE, ->(_) { events << :stale })
      configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, ->(_) { events << :ready })
      configuration.set_provider_and_wait(provider)

      provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_LOST)
      provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)

      expect(events).to eq([:ready, :stale, :ready])
    ensure
      provider.shutdown
      configuration&.send(:reset)
    end

    it "logs the STALE and READY transitions" do
      configuration = ::OpenFeature::SDK::Configuration.new
      messages = []
      allow(logger).to receive(:debug?).and_return(true)
      configuration.set_provider_and_wait(provider)
      allow(logger).to receive(:debug) { |message, &block| messages << (block ? block.call : message) }

      provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_LOST)
      provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)

      expect(messages).to eq([
        "Feature Flags: provider emitted PROVIDER_STALE; configuration is no longer available",
        "Feature Flags: provider emitted PROVIDER_READY; configuration is available",
      ])
    ensure
      provider.shutdown
      configuration&.send(:reset)
    end

    it "emits STALE after SDK readiness when configuration is lost during initialization" do
      configuration = ::OpenFeature::SDK::Configuration.new
      events = []
      configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_READY, ->(_) { events << :ready })
      configuration.add_handler(::OpenFeature::SDK::ProviderEvent::PROVIDER_STALE, ->(_) { events << :stale })
      allow(component).to receive(:wait_for_configuration) do
        provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_READY)
        provider.send(:configuration_changed, Datadog::OpenFeature::Component::CONFIGURATION_LOST)
        Datadog::OpenFeature::Component::CONFIGURATION_READY
      end

      configuration.set_provider_and_wait(provider)

      expect(events).to eq([:ready, :stale])
      expect(configuration.send(:provider_state, provider)).to eq(::OpenFeature::SDK::ProviderState::STALE)
    ensure
      provider.shutdown
      configuration&.send(:reset)
    end
  end

  describe "#fetch_boolean_value" do
    context "when engine is not configured" do
      before { allow(Datadog::OpenFeature).to receive(:engine).and_return(nil) }

      it "returns default value with error details" do
        result = provider.fetch_boolean_value(flag_key: "flag", default_value: false)

        expect(result.value).to eq(false)
        expect(result.error_message).to match(/OpenFeature component must be configured/)
      end

      it "logs why the default was returned without logging the default value" do
        allow(Datadog).to receive(:logger).and_return(logger)
        allow(logger).to receive(:debug?).and_return(true)

        provider.fetch_boolean_value(flag_key: "flag", default_value: false)

        expect(logger).to have_lazy_debug_logged(
          'Feature Flags: provider returned the default value for "flag" (type=boolean): ' \
            "the Feature Flags component is not active; see the provider initialization logs " \
            "(error_code=PROVIDER_FATAL)",
        )
      end
    end
  end

  describe "#fetch_string_value" do
    context "when engine is not configured" do
      before { allow(Datadog::OpenFeature).to receive(:engine).and_return(nil) }

      it "returns default value with error details" do
        result = provider.fetch_string_value(flag_key: "flag", default_value: "default")

        expect(result.value).to eq("default")
        expect(result.error_message).to match(/OpenFeature component must be configured/)
      end
    end
  end

  describe "#fetch_number_value" do
    context "when engine is not configured" do
      before { allow(Datadog::OpenFeature).to receive(:engine).and_return(nil) }

      it "returns default value with error details" do
        result = provider.fetch_number_value(flag_key: "flag", default_value: 0)

        expect(result.value).to eq(0)
        expect(result.error_message).to match(/OpenFeature component must be configured/)
      end
    end
  end

  describe "#fetch_integer_value" do
    context "when engine is not configured" do
      before { allow(Datadog::OpenFeature).to receive(:engine).and_return(nil) }

      it "returns default value with error details" do
        result = provider.fetch_integer_value(flag_key: "flag", default_value: 1)

        expect(result.value).to eq(1)
        expect(result.error_message).to match(/OpenFeature component must be configured/)
      end
    end
  end

  describe "#fetch_float_value" do
    context "when engine is not configured" do
      before { allow(Datadog::OpenFeature).to receive(:engine).and_return(nil) }

      it "returns default value with error details" do
        result = provider.fetch_float_value(flag_key: "flag", default_value: 0.0)

        expect(result.value).to eq(0.0)
        expect(result.error_message).to match(/OpenFeature component must be configured/)
      end
    end
  end

  describe "#fetch_object_value" do
    context "when engine is not configured" do
      before { allow(Datadog::OpenFeature).to receive(:engine).and_return(nil) }

      it "returns default value with error details" do
        result = provider.fetch_object_value(flag_key: "flag", default_value: {"default" => true})

        expect(result.value).to eq({"default" => true})
        expect(result.error_message).to match(/OpenFeature component must be configured/)
      end
    end

    context "when value is a JSON string" do
      before do
        allow(engine).to receive(:fetch_value).and_return(details)
        allow(details).to receive(:value).and_raise(Datadog::Core::FeatureFlags::Error, "Ooops")
      end

      let(:details) do
        Datadog::OpenFeature::ResolutionDetails.new(
          value: "{}", reason: "MATCH", variant: "blue",
          flag_metadata: {Datadog::OpenFeature::Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => true},
          allocation_key: "joe", extra_logging: {}, log?: true, error?: false,
        )
      end

      it "returns error and fallback to the default value" do
        result = provider.fetch_object_value(flag_key: "flag", default_value: {"default" => true})

        expect(result.value).to eq("default" => true)
        expect(result.reason).to eq("ERROR")
        expect(result.flag_metadata).to include(
          Datadog::OpenFeature::Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => true,
        )
      end
    end
  end

  describe "#hooks" do
    let(:components) { instance_double(Datadog::Core::Configuration::Components) }
    let(:open_feature_component) { instance_double(Datadog::OpenFeature::Component) }

    before do
      allow(Datadog).to receive(:send).with(:components).and_return(components)
    end

    context "when OpenFeature component is configured" do
      let(:flag_eval_metrics_hook) { instance_double(Datadog::OpenFeature::Hooks::FlagEvalMetricsHook) }
      let(:flag_eval_evp_hook) { instance_double(Datadog::OpenFeature::Hooks::FlagEvalEVPHook) }

      before do
        allow(components).to receive(:open_feature).and_return(open_feature_component)
        allow(open_feature_component).to receive(:flag_eval_metrics_hook).and_return(flag_eval_metrics_hook)
        allow(open_feature_component).to receive(:flag_eval_evp_hook).and_return(flag_eval_evp_hook)
        allow(open_feature_component).to receive(:debug_logging_hook).and_return(nil)
        allow(open_feature_component).to receive(:exposure_logging_hook).and_return(nil)
      end

      it "returns OTel and EVP hooks so both observe SDK-final details" do
        expect(provider.hooks).to eq([flag_eval_metrics_hook, flag_eval_evp_hook])
      end

      context "when debug logging is enabled" do
        let(:debug_logging_hook) { instance_double(Datadog::OpenFeature::Hooks::DebugLoggingHook) }

        before { allow(open_feature_component).to receive(:debug_logging_hook).and_return(debug_logging_hook) }

        it "also returns the debug logging hook" do
          expect(provider.hooks).to eq([flag_eval_metrics_hook, flag_eval_evp_hook, debug_logging_hook])
        end
      end

      context "when the exposure logging hook is available" do
        let(:exposure_logging_hook) { instance_double(Datadog::OpenFeature::Hooks::ExposureLoggingHook) }

        before { allow(open_feature_component).to receive(:exposure_logging_hook).and_return(exposure_logging_hook) }

        it "returns it with the telemetry hooks" do
          expect(provider.hooks).to eq([exposure_logging_hook, flag_eval_metrics_hook, flag_eval_evp_hook])
        end
      end

      context "when EVP hook is disabled (killswitch)" do
        before { allow(open_feature_component).to receive(:flag_eval_evp_hook).and_return(nil) }

        it "returns array with only the OTel flag eval hook" do
          expect(provider.hooks).to eq([flag_eval_metrics_hook])
        end
      end
    end

    context "when OpenFeature component is not configured" do
      before do
        allow(components).to receive(:open_feature).and_return(nil)
      end

      it "returns empty array" do
        expect(provider.hooks).to eq([])
      end
    end
  end

  describe "SDK-final EVP hook dispatch" do
    let(:components) { instance_double(Datadog::Core::Configuration::Components) }
    let(:open_feature_component) { instance_double(Datadog::OpenFeature::Component) }
    let(:flag_eval_metrics_hook) do
      double("FlagEvalMetricsHook", before: nil, after: nil, error: nil, finally: nil)
    end
    let(:flag_eval_evp_hook) do
      double("FlagEvalEVPHook", before: nil, after: nil, error: nil, finally: nil)
    end
    let(:evaluation_context) do
      ::OpenFeature::SDK::EvaluationContext.new(targeting_key: "user-1", env: "prod")
    end
    let(:client) { ::OpenFeature::SDK::Client.new(provider: provider) }

    before do
      allow(Datadog).to receive(:send).with(:components).and_return(components)
      allow(components).to receive(:open_feature).and_return(open_feature_component)
      allow(open_feature_component).to receive(:flag_eval_metrics_hook).and_return(flag_eval_metrics_hook)
      allow(open_feature_component).to receive(:flag_eval_evp_hook).and_return(flag_eval_evp_hook)
      allow(open_feature_component).to receive(:span_enrichment_hook).and_return(nil)
      allow(open_feature_component).to receive(:debug_logging_hook).and_return(nil)
      allow(open_feature_component).to receive(:exposure_logging_hook).and_return(nil)
    end

    it "passes provider success details to the EVP hook after SDK finalization" do
      result = Datadog::OpenFeature::ResolutionDetails.new(
        value: "variant-a", reason: "TARGETING_MATCH", variant: "variant-a",
        flag_metadata: {}, allocation_key: nil, extra_logging: {}, log?: false, error?: false,
      )
      allow(engine).to receive(:fetch_value).and_return(result)

      details = client.fetch_string_details(
        flag_key: "my-flag", default_value: "default", evaluation_context: evaluation_context,
      )

      expect(details.value).to eq("variant-a")
      expect(flag_eval_evp_hook).to have_received(:finally) do |hook_context:, evaluation_details:, **|
        expect(hook_context.flag_key).to eq("my-flag")
        expect(hook_context.evaluation_context.targeting_key).to eq("user-1")
        expect(evaluation_details.variant).to eq("variant-a")
        expect(evaluation_details.error_message).to be_nil
        expect(evaluation_details.flag_metadata).to include("dd.eval.timestamp_ms")
      end
    end

    it "passes SDK-final type mismatch details to the EVP hook" do
      result = Datadog::OpenFeature::ResolutionDetails.new(
        value: 123, reason: "TARGETING_MATCH", variant: "variant-a",
        flag_metadata: {}, allocation_key: nil, extra_logging: {}, log?: false, error?: false,
      )
      allow(engine).to receive(:fetch_value).and_return(result)

      details = client.fetch_string_details(
        flag_key: "type-mismatch-flag", default_value: "default", evaluation_context: evaluation_context,
      )

      expect(details.value).to eq("default")
      expect(details.error_code).to eq("TYPE_MISMATCH")
      expect(details.reason).to eq("ERROR")
      expect(flag_eval_evp_hook).to have_received(:finally) do |evaluation_details:, **|
        expect(evaluation_details.value).to eq("default")
        expect(evaluation_details.error_code).to eq("TYPE_MISMATCH")
        expect(evaluation_details.reason).to eq("ERROR")
        expect(evaluation_details.flag_metadata).to include("dd.eval.timestamp_ms")
      end
    end

    it "passes SDK-final after-hook failure details to the EVP hook" do
      result = Datadog::OpenFeature::ResolutionDetails.new(
        value: "variant-a", reason: "TARGETING_MATCH", variant: "variant-a",
        flag_metadata: {}, allocation_key: nil, extra_logging: {}, log?: false, error?: false,
      )
      failing_after_hook = double("FailingAfterHook", before: nil, error: nil, finally: nil)
      allow(failing_after_hook).to receive(:after).and_raise(RuntimeError, "after boom")
      allow(engine).to receive(:fetch_value).and_return(result)

      details = client.fetch_string_details(
        flag_key: "after-hook-flag",
        default_value: "default",
        evaluation_context: evaluation_context,
        hooks: [failing_after_hook],
      )

      expect(details.value).to eq("default")
      expect(details.reason).to eq("ERROR")
      expect(details.error_message).to eq("after boom")
      expect(flag_eval_evp_hook).to have_received(:finally) do |hook_context:, evaluation_details:, **|
        expect(hook_context.flag_key).to eq("after-hook-flag")
        expect(evaluation_details.value).to eq("default")
        expect(evaluation_details.variant).to be_nil
        expect(evaluation_details.reason).to eq("ERROR")
        expect(evaluation_details.error_message).to eq("after boom")
      end
    end

    it "passes provider error details to the EVP hook" do
      result = Datadog::OpenFeature::ResolutionDetails.new(
        value: "default", reason: "ERROR", variant: nil, error_code: "FLAG_NOT_FOUND",
        error_message: "nope", flag_metadata: {}, allocation_key: nil, extra_logging: {},
        log?: false, error?: true,
      )
      allow(engine).to receive(:fetch_value).and_return(result)

      details = client.fetch_string_details(flag_key: "err-flag", default_value: "default")

      expect(details.value).to eq("default")
      expect(details.error_message).to eq("nope")
      expect(flag_eval_evp_hook).to have_received(:finally) do |evaluation_details:, **|
        expect(evaluation_details.variant).to be_nil
        expect(evaluation_details.error_message).to eq("nope")
        expect(evaluation_details.flag_metadata).to include("dd.eval.timestamp_ms")
      end
    end

    context "with rendered debug diagnostics" do
      let(:output) { StringIO.new }
      let(:logger) { Datadog::Core::Logger.new(output).tap { |log| log.level = Logger::DEBUG } }
      let(:debug_hook) { Datadog::OpenFeature::Hooks::DebugLoggingHook.new(logger) }
      let(:expected_attributes) { {"global" => "global", "client" => "client", "shared" => "invocation", "from_hook" => true} }
      let(:client) do
        ::OpenFeature::SDK::Client.new(provider: provider, evaluation_context: OpenFeature::SDK::EvaluationContext.new(client: "client", shared: "client"))
      end

      before do
        allow(open_feature_component).to receive(:debug_logging_hook).and_return(debug_hook)
        allow(OpenFeature::SDK).to receive(:evaluation_context)
          .and_return(OpenFeature::SDK::EvaluationContext.new(global: "global", shared: "global"))
      end

      it "does not inspect values or emit diagnostics for success and fallback with debug off" do
        logger.level = Logger::INFO
        value = +"uninspected"
        inspections = 0
        value.define_singleton_method(:inspect) do
          inspections += 1
          super()
        end
        client.fetch_string_details(flag_key: "unready", default_value: value)
        allow(engine).to receive(:fetch_value).and_return(Datadog::OpenFeature::ResolutionDetails.new(value: value, flag_metadata: {}))
        client.fetch_string_details(flag_key: "success", default_value: value)
        expect(output.string).to eq("")
        expect(inspections).to eq(0)
      end

      [
        [:boolean, true, false, nil], [:string, "targeted", "default", nil],
        [:integer, 42, 0, nil], [:float, 1.25, 0.0, nil], [:number, 2.5, 0, nil],
        [:object, {"nested" => Array.new(100) { {"text" => "x" * 100} }}, {}, nil],
        [:string, 123, "default", "TYPE_MISMATCH"],
        [:string, "default", "default", "FLAG_NOT_FOUND"],
        [:string, "default", "default", "PROVIDER_NOT_READY"],
        [:string, "targeted", "default", "GENERAL"],
      ].each do |type, value, default, error|
        it "logs caller-visible #{type} details for #{error || "success"} and the effective context" do
          result = Datadog::OpenFeature::ResolutionDetails.new(
            value: value, reason: "TARGETING_MATCH", variant: "treatment", flag_metadata: {}, log?: false,
          )
          result = Datadog::OpenFeature::ResolutionDetails.build_error(value: default, error_code: error, error_message: "missing flag") if error == "FLAG_NOT_FOUND"
          allow(engine).to receive(:fetch_value).and_return(result) unless error == "PROVIDER_NOT_READY"
          application_hook = instance_double(OpenFeature::SDK::Hooks::Hook)
          allow(application_hook).to receive(:before).and_return(OpenFeature::SDK::EvaluationContext.new(from_hook: true))
          allow(application_hook).to receive(:after) { raise "after boom" if error == "GENERAL" }
          allow(application_hook).to receive(:error)
          allow(application_hook).to receive(:finally)
          allow(debug_hook).to receive(:finally).and_call_original
          details = client.public_send(
            "fetch_#{type}_details", flag_key: "diagnostic", default_value: default,
            evaluation_context: OpenFeature::SDK::EvaluationContext.new(targeting_key: "subject", shared: "invocation"), hooks: [application_hook],
          )
          expect(details.value).to eq(error ? default : value)
          expect(details.error_code).to eq(error)
          expect(debug_hook).to have_received(:finally) do |evaluation_details:, hook_context:, **|
            expect(evaluation_details).to equal(details)
            expect(hook_context.evaluation_context.fields).to eq(expected_attributes.merge("targeting_key" => "subject"))
          end
          hook_lines = output.string.lines.grep(/Feature Flags: evaluated "diagnostic" /)
          expect(hook_lines.size).to eq(1)
          hook_line = hook_lines.first
          expect(hook_line).to include(
            "value=#{details.value.inspect}", "default=#{default.inspect}",
            "variant=#{details.variant.inspect}", "reason=#{details.reason.inspect}", "error_code=#{error.inspect}",
            "error_message=#{details.error_message.inspect}", 'targeting_key="subject"',
          )
          expected_attributes.each do |key, attribute_value|
            expect(hook_line).to include({key => attribute_value}.inspect[1...-1])
          end
        end
      end
    end

    context "with a real EVP hook and Writer" do
      let(:writer) { Datadog::OpenFeature::FlagEvaluation::Writer.new(transport: evp_transport, logger: logger) }
      let(:evp_transport) { instance_double(Datadog::OpenFeature::Transport::HTTP, send_flag_evaluations: nil) }
      let(:real_flag_eval_evp_hook) { Datadog::OpenFeature::Hooks::FlagEvalEVPHook.new(writer) }

      before do
        allow_any_instance_of(Datadog::OpenFeature::FlagEvaluation::Writer)
          .to receive(:start_background_thread).and_return(nil)
        allow(open_feature_component).to receive(:flag_eval_metrics_hook).and_return(nil)
        allow(open_feature_component).to receive(:flag_eval_evp_hook).and_return(real_flag_eval_evp_hook)
        allow(logger).to receive(:debug)
      end

      it "emits a privacy-preserving event for a wrong-typed native configuration opt-in" do
        engine.reconfigure!(JSON.generate(
          "createdAt" => "2024-04-17T19:40:53.716Z",
          "environment" => {"name" => "test"},
          "observeFullEvaluationData" => 42,
          "flags" => {
            "real-flag" => {
              "key" => "real-flag",
              "enabled" => true,
              "variationType" => "STRING",
              "variations" => {"on" => {"key" => "on", "value" => "enabled"}},
              "allocations" => [{
                "key" => "allocation",
                "splits" => [{"variationKey" => "on", "shards" => []}],
                "doLog" => false,
              }],
            },
          },
        ))

        result = client.fetch_string_value(
          flag_key: "real-flag", default_value: "default", evaluation_context: evaluation_context,
        )

        expect(result).to eq("enabled")
        writer.send(:drain_and_flush)
        expect(evp_transport).to have_received(:send_flag_evaluations).once do |payload|
          expect(payload["flagEvaluations"].size).to eq(1)
          event = payload["flagEvaluations"].first
          expect(event["flag"]).to eq("key" => "real-flag")
          expect(event["variant"]).to eq("key" => "on")
          expect(event["targeting_key"]).to eq("sha256_#{Digest::SHA256.hexdigest("user-1")}")
          expect(event).not_to have_key("context")
        end
      ensure
        writer.stop
      end

      it "enqueues an event into the Writer when the SDK client evaluates successfully" do
        result = Datadog::OpenFeature::ResolutionDetails.new(
          value: "variant-a", reason: "TARGETING_MATCH", variant: "variant-a",
          flag_metadata: {Datadog::OpenFeature::Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => true},
          allocation_key: "alloc-9", extra_logging: {}, log?: false, error?: false,
        )
        allow(engine).to receive(:fetch_value).and_return(result)

        client.fetch_string_value(
          flag_key: "real-flag", default_value: "default", evaluation_context: evaluation_context,
        )

        writer.send(:drain_and_flush)
        expect(evp_transport).to have_received(:send_flag_evaluations) do |payload|
          row = payload["flagEvaluations"].first
          expect(row["flag"]["key"]).to eq("real-flag")
          expect(row["variant"]).to eq("key" => "variant-a")
          expect(row["allocation"]).to eq("key" => "alloc-9")
          expect(row["targeting_key"]).to eq("user-1")
          expect(row["context"]).to eq("evaluation" => {"env" => "prod"})
        end
      ensure
        writer.stop
      end

      [false, true].each do |do_log|
        it "protects targeting data through the SDK hook and Writer when DoLog is #{do_log}" do
          result = Datadog::OpenFeature::ResolutionDetails.new(
            value: "variant-a", reason: "TARGETING_MATCH", variant: "variant-a",
            flag_metadata: {},
            allocation_key: "alloc-9", extra_logging: {}, log?: do_log, error?: false,
          )
          allow(engine).to receive(:fetch_value).and_return(result)

          client.fetch_string_value(
            flag_key: "protected-flag", default_value: "default", evaluation_context: evaluation_context,
          )

          writer.send(:drain_and_flush)
          expect(evp_transport).to have_received(:send_flag_evaluations).once do |payload|
            expect(payload["flagEvaluations"].size).to eq(1)
            row = payload["flagEvaluations"].first
            expect(row["targeting_key"]).to eq(
              "sha256_c6c289e49e9c05b2145860387b73bcb18df43fb09a1e4a4a9713c76c88bb541b",
            )
            expect(row).not_to have_key("context")
            expect(Datadog::Core::Encoding::JSONEncoder.encode(payload)).not_to include("user-1")
          end
        ensure
          writer.stop
        end
      end

      it "normalizes SDK-final type mismatches in the emitted row" do
        result = Datadog::OpenFeature::ResolutionDetails.new(
          value: 123, reason: "TARGETING_MATCH", variant: "variant-a",
          flag_metadata: {Datadog::OpenFeature::Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => true},
          allocation_key: "alloc-9", extra_logging: {}, log?: false, error?: false,
        )
        allow(engine).to receive(:fetch_value).and_return(result)

        client.fetch_string_value(
          flag_key: "typed-default-flag", default_value: "default", evaluation_context: evaluation_context,
        )

        writer.send(:drain_and_flush)
        expect(evp_transport).to have_received(:send_flag_evaluations) do |payload|
          row = payload["flagEvaluations"].first
          expect(row["flag"]["key"]).to eq("typed-default-flag")
          expect(row["runtime_default_used"]).to be(true)
          expect(row["error"]).to eq("message" => "TYPE_MISMATCH")
          expect(row).not_to have_key("variant")
          expect(row).not_to have_key("allocation")
        end
      ensure
        writer.stop
      end

      it "emits the stable code instead of a raw provider error message" do
        result = Datadog::OpenFeature::ResolutionDetails.new(
          value: "default", reason: "ERROR", variant: nil, error_code: "FLAG_NOT_FOUND",
          error_message: "flag user-1 was not found", flag_metadata: {
            Datadog::OpenFeature::Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => true,
          }, allocation_key: nil, extra_logging: {}, log?: false, error?: true,
        )
        allow(engine).to receive(:fetch_value).and_return(result)

        client.fetch_string_value(
          flag_key: "missing-flag", default_value: "default", evaluation_context: evaluation_context,
        )

        writer.send(:drain_and_flush)
        expect(evp_transport).to have_received(:send_flag_evaluations) do |payload|
          row = payload["flagEvaluations"].first
          expect(row["runtime_default_used"]).to be(true)
          expect(row["error"]).to eq("message" => "FLAG_NOT_FOUND")
          expect(Datadog::Core::Encoding::JSONEncoder.encode(payload)).not_to include("flag user-1 was not found")
        end
      ensure
        writer.stop
      end
    end
  end

  context "serial ID metadata" do
    let(:metadata) { {"existing" => "kept"}.freeze }
    let(:serial_id) { 12345 }
    let(:span_enrichment_hook) { instance_double(Datadog::OpenFeature::Hooks::SpanEnrichmentHook) }
    let(:component) { instance_double(Datadog::OpenFeature::Component, span_enrichment_hook: span_enrichment_hook) }
    let(:components) { instance_double(Datadog::Core::Configuration::Components, open_feature: component) }
    let(:details) do
      Datadog::OpenFeature::ResolutionDetails.new(
        value: "enabled", reason: "STATIC", variant: "enabled",
        flag_metadata: metadata, serial_id: serial_id, log?: false, error?: false,
      )
    end

    before do
      allow(engine).to receive(:fetch_value).and_return(details)
      allow(Datadog).to receive(:send).with(:components).and_return(components)
      allow(Datadog::Tracing).to receive(:active_trace).and_return(nil)
    end

    subject(:evaluation_details) { provider.fetch_string_value(flag_key: "flag", default_value: "default") }

    it "includes the serial ID without requiring an active span or mutating existing metadata" do
      expect(evaluation_details.flag_metadata).to include("existing" => "kept", "__dd_split_serial_id" => 12345)
      expect(metadata).to eq("existing" => "kept")
    end

    [12345, 0, nil].each do |selected_serial_id|
      context "when the hook lookup fails with serial ID #{selected_serial_id.inspect}" do
        let(:serial_id) { selected_serial_id }

        it "preserves the successful flag assignment" do
          expect(component).to receive(:span_enrichment_hook).once.and_raise(StandardError, "lookup failed")

          expect(evaluation_details.value).to eq("enabled")
          expect(evaluation_details.variant).to eq("enabled")
          expect(evaluation_details.reason).to eq("STATIC")
          expect(evaluation_details.error_code).to be_nil
          expect(evaluation_details.flag_metadata).to include("existing" => "kept")
          expect(evaluation_details.flag_metadata).not_to have_key("__dd_split_serial_id")
          expect(metadata).to eq("existing" => "kept")
        end
      end
    end

    context "when evaluation telemetry is disabled" do
      let(:provider) { described_class.new(evaluation_telemetry_enabled: false) }

      it "does not look up the hook or add span enrichment metadata" do
        expect(provider).not_to receive(:span_enrichment_hook)
        expect(evaluation_details.flag_metadata).not_to have_key("__dd_split_serial_id")
      end
    end

    context "when the serial ID is zero" do
      let(:serial_id) { 0 }

      it "preserves zero" do
        expect(evaluation_details.flag_metadata["__dd_split_serial_id"]).to eq(0)
      end
    end

    context "when the serial ID is missing" do
      let(:serial_id) { nil }

      it "omits the serial ID key" do
        expect(evaluation_details.flag_metadata).not_to have_key("__dd_split_serial_id")
      end
    end

    context "when the engine metadata is nil" do
      let(:metadata) { nil }

      it "creates metadata with the serial ID" do
        expect(evaluation_details.flag_metadata["__dd_split_serial_id"]).to eq(12345)
      end
    end

    context "when span enrichment is disabled" do
      let(:span_enrichment_hook) { nil }

      it "does not add a serial ID" do
        expect(evaluation_details.flag_metadata).not_to have_key("__dd_split_serial_id")
      end
    end
  end

  # Provider stamps 'dd.eval.timestamp_ms' into flag metadata at eval entry, which the
  # EVP hook reads for first/last_evaluation.
  context "eval-time metadata stamping" do
    before do
      allow(Datadog::Core::Utils::Time).to receive(:now).and_return(Time.at(1_700_000_000))
    end

    it "exposes the stamped timestamp on the success-path ResolutionDetails metadata" do
      result = Datadog::OpenFeature::ResolutionDetails.new(
        value: "v", reason: "STATIC", variant: "v",
        flag_metadata: {"existing" => "kept"}, allocation_key: nil, extra_logging: {},
        log?: false, error?: false,
      )
      allow(engine).to receive(:fetch_value).and_return(result)

      res = provider.fetch_string_value(flag_key: "ts-flag2", default_value: "d")

      expect(res.flag_metadata["dd.eval.timestamp_ms"]).to eq(1_700_000_000_000)
      expect(res.flag_metadata["existing"]).to eq("kept")
      expect(res.flag_metadata["__dd_observe_full_evaluation_data"]).to be(false)
    end

    it "does not mutate the engine result metadata when stamping evaluation metadata" do
      metadata = {"existing" => "kept"}
      result = Datadog::OpenFeature::ResolutionDetails.new(
        value: "v", reason: "STATIC", variant: "v",
        flag_metadata: metadata, allocation_key: "alloc-9", extra_logging: {},
        log?: false, error?: false,
      )
      allow(engine).to receive(:fetch_value).and_return(result)

      res = provider.fetch_string_value(flag_key: "ts-flag3", default_value: "d")

      expect(res.flag_metadata).to include(
        "dd.eval.timestamp_ms" => 1_700_000_000_000,
        "__dd_allocation_key" => "alloc-9",
      )
      expect(res.flag_metadata).not_to equal(metadata)
      expect(metadata).to eq("existing" => "kept")
    end

    it "exposes the stamped timestamp on provider error metadata" do
      result = Datadog::OpenFeature::ResolutionDetails.new(
        value: "d", reason: "ERROR", variant: nil, error_code: "FLAG_NOT_FOUND",
        error_message: "missing", flag_metadata: {}, allocation_key: nil, extra_logging: {},
        log?: false, error?: true,
      )
      allow(engine).to receive(:fetch_value).and_return(result)

      res = provider.fetch_string_value(flag_key: "ts-err", default_value: "d")

      expect(res.flag_metadata["dd.eval.timestamp_ms"]).to eq(1_700_000_000_000)
      expect(res.error_message).to eq("missing")
    end
  end
end

RSpec.describe Datadog::OpenFeature::Provider, "prerequisite observations" do
  subject(:record) { provider.send(:record_dependency_evaluations, result, evaluation_context, 1234) }

  let(:provider) { described_class.new(enable_evaluation_telemetry_opt_out_parameter: false) }
  let(:evaluation_context) { nil }
  let(:evp_hook) { instance_double(Datadog::OpenFeature::Hooks::FlagEvalEVPHook, capture: nil) }
  let(:metrics_hook) { instance_double(Datadog::OpenFeature::Hooks::FlagEvalMetricsHook, capture: nil) }
  let(:component) do
    instance_double(Datadog::OpenFeature::Component, flag_eval_evp_hook: evp_hook, flag_eval_metrics_hook: metrics_hook, debug_logging_hook: nil)
  end
  let(:components) { instance_double(Datadog::Core::Configuration::Components, open_feature: component) }
  let(:dependency) do
    Datadog::OpenFeature::ResolutionDetails.new(
      value: true, variant: "on", reason: "STATIC", allocation_key: "parent-allocation",
      flag_metadata: {Datadog::OpenFeature::Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => false},
    )
  end
  let(:result) do
    Datadog::OpenFeature::ResolutionDetails.new(dependency_evaluations: [["parent", dependency, false]])
  end

  before do
    allow(Datadog).to receive(:send).and_call_original
    allow(Datadog).to receive(:send).with(:components).and_return(components)
  end

  it "records reached prerequisites even when their exposure is ineligible" do
    record
    expect(evp_hook).to have_received(:capture) do |key, context, details|
      expect(key).to eq("parent")
      expect(context).to be_nil
      expect(details.variant).to eq("on")
      expect(details.flag_metadata).to include("dd.eval.timestamp_ms" => 1234,
        Datadog::OpenFeature::Ext::METADATA_OBSERVE_FULL_EVALUATION_DATA => false)
    end
    expect(metrics_hook).to have_received(:capture).with("parent", kind_of(OpenFeature::SDK::EvaluationDetails))
  end

  context "when the subject opts out of evaluation telemetry" do
    let(:provider) { described_class.new(enable_evaluation_telemetry_opt_out_parameter: true) }
    let(:evaluation_context) do
      OpenFeature::SDK::EvaluationContext.new(
        targeting_key: "subject", dd_evaluation_telemetry_opt_out: true,
      )
    end

    it "suppresses prerequisite events and records metrics with the caller context" do
      record

      expect(evp_hook).not_to have_received(:capture)
      expect(metrics_hook).to have_received(:capture)
        .with("parent", kind_of(OpenFeature::SDK::EvaluationDetails))
    end

    it "preserves prerequisite errors in the metric" do
      dependency.error_code = "FLAG_NOT_FOUND"
      dependency.error_message = "missing prerequisite"
      dependency.reason = "ERROR"
      dependency[:error?] = true

      record

      expect(metrics_hook).to have_received(:capture) do |_key, details|
        expect(details.error_code).to eq("FLAG_NOT_FOUND")
        expect(details.reason).to eq("ERROR")
      end
    end
  end

  [[true, false], [true, nil], [false, true]].each do |parameter_enabled, opt_out_value|
    context "with opt-out parameter #{parameter_enabled} and subject value #{opt_out_value.inspect}" do
      let(:provider) { described_class.new(enable_evaluation_telemetry_opt_out_parameter: parameter_enabled) }
      let(:evaluation_context) do
        OpenFeature::SDK::EvaluationContext.new(
          targeting_key: "subject", dd_evaluation_telemetry_opt_out: opt_out_value,
        )
      end

      it "records prerequisite events and metrics with the caller context" do
        record

        expect(evp_hook).to have_received(:capture)
          .with("parent", evaluation_context, kind_of(OpenFeature::SDK::EvaluationDetails)).once
        expect(metrics_hook).to have_received(:capture)
          .with("parent", kind_of(OpenFeature::SDK::EvaluationDetails)).once
      end
    end
  end

  context "when evaluation telemetry is disabled" do
    let(:provider) do
      described_class.new(
        enable_evaluation_telemetry_opt_out_parameter: true,
        evaluation_telemetry_enabled: false,
      )
    end

    it "records no prerequisite observations" do
      record

      expect(evp_hook).not_to have_received(:capture)
      expect(metrics_hook).not_to have_received(:capture)
    end
  end

  it "preserves prerequisite errors" do
    dependency.error_code = "FLAG_NOT_FOUND"
    dependency.error_message = "missing prerequisite"
    dependency.reason = "ERROR"
    dependency[:error?] = true
    record
    expect(metrics_hook).to have_received(:capture) do |_key, details|
      expect(details.error_code).to eq("FLAG_NOT_FOUND")
      expect(details.reason).to eq("ERROR")
    end
  end

  it "does not let telemetry failures escape" do
    allow(evp_hook).to receive(:capture).and_raise(StandardError)
    expect { record }.not_to raise_error
  end

  ["EVP", "metrics"].each do |sink|
    it "continues other observations after a prerequisite #{sink} capture fails" do
      result.dependency_evaluations << ["other-parent", dependency, true]
      failing_hook = (sink == "EVP") ? evp_hook : metrics_hook
      allow(failing_hook).to receive(:capture).with("parent", any_args).and_raise(StandardError)

      record

      expect(evp_hook).to have_received(:capture).with("parent", nil, kind_of(OpenFeature::SDK::EvaluationDetails))
      expect(metrics_hook).to have_received(:capture).with("parent", kind_of(OpenFeature::SDK::EvaluationDetails))
      expect(evp_hook).to have_received(:capture).with("other-parent", nil, kind_of(OpenFeature::SDK::EvaluationDetails))
      expect(metrics_hook).to have_received(:capture).with("other-parent", kind_of(OpenFeature::SDK::EvaluationDetails))
    end
  end

  context "with a nested JSON prerequisite" do
    let(:engine) { Datadog::OpenFeature::EvaluationEngine.new(telemetry: telemetry, logger: logger) }
    let(:reporter) { instance_double(Datadog::OpenFeature::Exposures::Reporter, record: false) }
    let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component, report: nil) }
    let(:logger) { instance_double(Datadog::Core::Logger, debug: nil, debug?: false) }
    let(:evaluation_context) { OpenFeature::SDK::EvaluationContext.new(targeting_key: "subject") }
    let(:configuration_json) do
      configuration = JSON.parse(File.read(File.expand_path("../../fixtures/ffe/dependent_flags.json", __dir__)))
      parent = configuration.fetch("flags").fetch("parent")
      parent["variationType"] = "JSON"
      nested_value = true
      101.times { nested_value = {"nested" => nested_value} }
      parent.fetch("variations").fetch("on")["value"] = nested_value
      parent.fetch("variations").fetch("off")["value"] = {}
      parent.fetch("allocations").fetch(0).fetch("splits").fetch(0)["serialId"] = 42
      configuration["observeFullEvaluationData"] = true
      JSON.generate(configuration, max_nesting: false)
    end

    before do
      skip "requires the prerequisite-aware native library" unless Datadog::Core::FeatureFlags.evaluator_capabilities.include?("dependent-flag-variant-key-v1")
      allow(Datadog::OpenFeature).to receive(:engine).and_return(engine)
      allow(component).to receive(:span_enrichment_hook).and_return(nil)
      allow(component).to receive(:exposure_logging_hook).and_return(
        Datadog::OpenFeature::Hooks::ExposureLoggingHook.new(reporter, telemetry: telemetry, logger: logger),
      )
      engine.reconfigure!(configuration_json)
    end

    it "preserves the native root assignment, prerequisite observations, and eligible exposures" do
      details = ::OpenFeature::SDK::Client.new(provider: provider).fetch_boolean_details(
        flag_key: "root", default_value: false, evaluation_context: evaluation_context,
      )

      expect(details.value).to be(true)
      expect(details.variant).to eq("on")
      expect(details.reason).to eq("TARGETING_MATCH")
      expect(details.error_code).to be_nil
      expect(evp_hook).to have_received(:capture) do |key, context, observation|
        expect(key).to eq("parent")
        expect(context).to eq(evaluation_context)
        expect(observation.variant).to eq("on")
        expect(observation.error_code).to be_nil
        expect(observation.flag_metadata).to include(
          "__dd_allocation_key" => "parent-allocation",
          "__dd_observe_full_evaluation_data" => true,
        )
      end
      expect(metrics_hook).to have_received(:capture).with("parent", kind_of(OpenFeature::SDK::EvaluationDetails))
      expect(reporter).to have_received(:record).with(
        flag_key: "parent", allocation_key: "parent-allocation", variant: "on", serial_id: 42,
        context: evaluation_context, features: {},
      )
      expect(reporter).to have_received(:record).with(
        flag_key: "root", allocation_key: "root-allocation", variant: "on", serial_id: nil,
        context: evaluation_context, features: {},
      )
      expect(telemetry).not_to have_received(:report)
    end
  end
end

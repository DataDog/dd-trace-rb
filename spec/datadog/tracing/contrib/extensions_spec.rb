require "datadog/tracing/contrib/support/spec_helper"

require "datadog/tracing/contrib"

RSpec.describe Datadog::Tracing::Contrib::Extensions do
  shared_context "registry with integration" do
    let(:registry) { Datadog::Tracing::Contrib::Registry.new }
    let(:integration_name) { :example }
    let(:integration) { integration_class.new(integration_name) }
    let(:integration_class) do
      Class.new do
        include Datadog::Tracing::Contrib::Integration
        include Datadog::Tracing::Contrib::Configurable
      end
    end

    let(:configurable_module) do
      stub_const(
        "Configurable",
        Module.new do
          include Datadog::Tracing::Contrib::Configurable
        end,
      )
    end

    before { registry.add(integration_name, integration) }
  end

  before do
    allow(Datadog.logger).to receive(:warn)
  end

  context "for" do
    describe Datadog do
      describe "#configure" do
        include_context "registry with integration" do
          before { stub_const("Datadog::Tracing::Contrib::REGISTRY", registry) }
        end

        context "given a block" do
          subject(:configure) { described_class.configure(&block) }

          context "that calls #instrument for an integration" do
            let(:block) { proc { |c| c.tracing.instrument integration_name } }

            it "configures & patches the integration" do
              expect(integration).to receive(:configure).with(:default, any_args)
              expect(integration).to receive(:patch).and_call_original
              configure
            end

            it "sends a telemetry integrations change event" do
              expect_any_instance_of(Datadog::Core::Telemetry::Component).to receive(:integrations_change!)
              configure
            end
          end
        end
      end
    end

    describe Datadog::Core::Configuration::Settings do
      include_context "registry with integration"

      subject(:settings) { described_class.new }

      before { stub_const("Datadog::Tracing::Contrib::REGISTRY", registry) }

      describe ".tracing" do
        subject(:settings) { described_class.new.tracing }

        describe "#settings" do
          describe "#peer_service_mapping" do
            subject { settings.contrib.peer_service_mapping }

            context "when given environment variable DD_TRACE_PEER_SERVICE_MAPPING" do
              around do |example|
                ClimateControl.modify(
                  "DD_TRACE_PEER_SERVICE_MAPPING" => env_var,
                ) do
                  example.run
                end
              end

              context "is not defined" do
                let(:env_var) { nil }

                it { is_expected.to eq({}) }
              end

              context "is defined" do
                let(:env_var) { "key:value" }

                it { is_expected.to eq({"key" => "value"}) }
              end
            end
          end

          describe "#peer_service_defaults" do
            subject { settings.contrib.peer_service_defaults }

            context "when given environment variable DD_TRACE_PEER_SERVICE_DEFAULTS_ENABLED" do
              around do |example|
                ClimateControl.modify("DD_TRACE_PEER_SERVICE_DEFAULTS_ENABLED" => env_var) do
                  example.run
                end
              end

              context "is not defined" do
                let(:env_var) { nil }

                it { is_expected.to be false }
              end

              context "is defined" do
                let(:env_var) { "true" }

                it { is_expected.to be true }
              end
            end
          end

          describe "#global_default_service_name_enabled" do
            subject { settings.contrib.global_default_service_name.enabled }

            context "when given environment variable DD_TRACE_REMOVE_INTEGRATION_SERVICE_NAMES_ENABLED" do
              around do |example|
                ClimateControl.modify(
                  "DD_TRACE_REMOVE_INTEGRATION_SERVICE_NAMES_ENABLED" => env_var,
                ) do
                  example.run
                end
              end

              context "is not defined" do
                let(:env_var) { nil }

                it { is_expected.to be false }
              end

              context "is defined" do
                let(:env_var) { "true" }

                it { is_expected.to be true }
              end
            end
          end
        end

        describe "#[]" do
          subject(:get) { settings[integration_name] }
          let(:default_settings) { integration.default_configuration }

          context "when the integration doesn't exist" do
            it do
              expect { settings[:foobar] }.to raise_error(
                Datadog::Tracing::Contrib::Extensions::Configuration::Settings::InvalidIntegrationError,
              )
            end
          end

          context "when integration exists" do
            include_context "registry with integration"

            context "and is instrumented" do
              let(:instrument_options) { {} }

              before { settings.send(:instrument, integration_name, instrument_options) }

              context "with a matching described configuration" do
                let(:matcher) { double("matcher") }
                let(:instrument_options) { {describes: matcher} }

                context "using the same matcher" do
                  subject(:get) { settings[integration_name, matcher] }

                  it "retrieves the described configuration" do
                    is_expected.to_not be(default_settings)
                    is_expected.to be_a(Datadog::Tracing::Contrib::Configuration::Settings)
                  end
                end

                context "using a different matcher" do
                  subject(:get) { settings[integration_name, other_matcher] }
                  let(:other_matcher) { double("other matcher") }

                  it "retrieves the default configuration" do
                    is_expected.to be(default_settings)
                  end
                end
              end

              context "with no matching described configuration" do
                it "retrieves the default configuration" do
                  is_expected.to be(default_settings)
                end
              end
            end
          end
        end

        describe "#instrument" do
          subject(:result) { settings.send(:instrument, integration_name, options) }

          let(:options) { {} }

          context "for a generic integration" do
            include_context "registry with integration"

            before do
              expect(integration).to receive(:configure).with(:default, options).and_return([])
              expect(integration).to_not receive(:patch)
            end

            it do
              expect { result }.to_not raise_error
              expect(settings.integrations_pending_activation).to include(integration)
              expect(settings.instrumented_integrations).to include(integration_name => integration)
            end
          end

          context "for a custom integration that does not define disabled?" do
            include_context "registry with integration" do
              let(:integration) { double("custom integration", default_configuration: default_configuration) }
            end

            let(:default_configuration) { double("default configuration", enabled: default_configuration_enabled) }

            context "when its default configuration is enabled" do
              let(:default_configuration_enabled) { true }

              it "configures and instruments it" do
                expect(integration).to receive(:configure).with(:default, options)

                result

                expect(settings.instrumented_integrations).to include(integration_name => integration)
              end
            end

            context "when its default configuration is disabled" do
              let(:default_configuration_enabled) { false }

              it "does not configure or instrument it" do
                expect(integration).to_not receive(:configure)

                result

                expect(settings.instrumented_integrations).to_not include(integration_name)
              end
            end
          end

          context "for a custom integration with a configuration accessor that takes no arguments" do
            include_context "registry with integration" do
              let(:integration) do
                Class.new do
                  attr_reader :default_configuration

                  def initialize(default_configuration)
                    @default_configuration = default_configuration
                  end

                  def configuration
                    default_configuration
                  end

                  def configure(_matcher, _options)
                  end
                end.new(default_configuration)
              end
            end

            let(:default_configuration) { double("default configuration", enabled: default_configuration_enabled) }
            let(:options) { {describes: /api\.example/, service_name: "other"} }

            context "when its default configuration is enabled" do
              let(:default_configuration_enabled) { true }

              it "configures the described configuration and instruments it" do
                expect(integration).to receive(:configure).with(/api\.example/, {service_name: "other"})

                result

                expect(settings.instrumented_integrations).to include(integration_name => integration)
              end
            end

            context "when its default configuration is disabled" do
              let(:default_configuration_enabled) { false }

              it "does not configure or instrument it" do
                expect(integration).to_not receive(:configure)

                result

                expect(settings.instrumented_integrations).to_not include(integration_name)
              end
            end
          end

          context "for an integration that includes Datadog::Tracing::Contrib::Integration" do
            include_context "registry with integration" do
              let(:integration) do
                integration_class.new(integration_name)
              end

              let(:integration_class) do
                patcher_module

                Class.new do
                  include Datadog::Tracing::Contrib::Integration
                  include Datadog::Tracing::Contrib::Configurable

                  def self.version
                    Gem::Version.new("0.1")
                  end

                  def patcher
                    Patcher
                  end
                end
              end

              let(:patcher_module) do
                stub_const(
                  "Patcher",
                  Module.new do
                    include Datadog::Tracing::Contrib::Patcher

                    def self.patch
                      true
                    end
                  end,
                )
              end
            end

            context "which is provided only a name" do
              it do
                expect(integration).to receive(:configure).with(:default, {})
                settings.send(:instrument, integration_name)
              end
            end

            context "which is provided a block" do
              it do
                expect(integration).to receive(:configure).with(:default, {}).and_call_original
                expect { |b| settings.send(:instrument, integration_name, options, &b) }.to yield_with_args(
                  a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings),
                )
              end
            end
          end

          context "when the integration's default configuration is disabled" do
            include_context "registry with integration"

            context "before it was instrumented" do
              before { integration.default_configuration.enabled = false }

              it "enables it when given enabled: true" do
                expect { settings.send(:instrument, integration_name, enabled: true) }
                  .to change { integration.default_configuration.enabled }.from(false).to(true)

                expect(settings.instrumented_integrations).to include(integration_name => integration)
                expect(settings.integrations_pending_activation).to include(integration)
              end

              it "does not configure or instrument it without an explicit enabled option" do
                expect(integration).to_not receive(:configure)

                settings.send(:instrument, integration_name, service_name: "other")

                expect(settings.instrumented_integrations).to_not include(integration_name)
                expect(integration.default_configuration.enabled).to be false
              end

              it "does not configure or instrument it when enabled: true is scoped to a describes matcher" do
                expect(integration).to_not receive(:configure)

                settings.send(:instrument, integration_name, describes: /api\.example/, enabled: true)

                expect(settings.instrumented_integrations).to_not include(integration_name)
                expect(settings.integrations_pending_activation).to_not include(integration)
                expect(integration.configurations.keys).to eq([:default])
                expect(integration.default_configuration.enabled).to be false
              end
            end

            context "with a described configuration enabled before the integration was disabled" do
              before do
                integration.configure(/api\.example/, enabled: true)
                integration.default_configuration.enabled = false
              end

              it "disables the described configuration without instrumenting it when given enabled: false for its matcher" do
                settings.send(:instrument, integration_name, describes: /api\.example/, enabled: false)

                expect(integration.configuration(/api\.example/).enabled).to be false
                expect(settings.instrumented_integrations).to_not include(integration_name)
                expect(settings.integrations_pending_activation).to_not include(integration)
              end

              it "applies a configuration block for its matcher without instrumenting it" do
                settings.send(:instrument, integration_name, describes: /api\.example/) { |c| c.enabled = false }

                expect(integration.configuration(/api\.example/).enabled).to be false
                expect(settings.instrumented_integrations).to_not include(integration_name)
                expect(settings.integrations_pending_activation).to_not include(integration)
              end

              it "applies options for its matcher without instrumenting it" do
                settings.send(:instrument, integration_name, describes: /api\.example/, service_name: "other")

                expect(integration.configuration(/api\.example/).service_name).to eq("other")
                expect(settings.instrumented_integrations).to_not include(integration_name)
              end
            end

            context "with a described configuration enabled before the integration was disabled and a resolver of request objects" do
              let(:integration_class) do
                Class.new do
                  include Datadog::Tracing::Contrib::Integration
                  include Datadog::Tracing::Contrib::Configurable

                  def resolver
                    @resolver ||= Class.new(Datadog::Tracing::Contrib::Configuration::Resolver) do
                      def resolve(request)
                        configurations[request.host]
                      end
                    end.new
                  end
                end
              end

              before do
                integration.configure("api.example.com", enabled: true)
                integration.default_configuration.enabled = false
              end

              it "applies options for its matcher without instrumenting it" do
                settings.send(:instrument, integration_name, describes: "api.example.com", service_name: "other")

                expect(integration.configuration("api.example.com").service_name).to eq("other")
                expect(settings.instrumented_integrations).to_not include(integration_name)
              end
            end

            context "with a Proc-matched configuration enabled before the integration was disabled" do
              let(:integration_class) do
                Class.new do
                  include Datadog::Tracing::Contrib::Integration
                  include Datadog::Tracing::Contrib::Configurable

                  def resolver
                    @resolver ||= Datadog::Tracing::Contrib::Configuration::Resolvers::PatternResolver.new
                  end
                end
              end

              before do
                integration.configure(->(host) { host.split(".").last == "com" }, enabled: true)
                integration.default_configuration.enabled = false
              end

              it "does not apply options for a Symbol matcher that has no configuration" do
                expect { settings.send(:instrument, integration_name, describes: :"api.example.com", service_name: "other") }
                  .to_not change { integration.configurations.keys }
              end
            end

            context "with a described configuration disabled before the integration was disabled" do
              before do
                integration.configure(/api\.example/, enabled: false)
                integration.default_configuration.enabled = false
              end

              it "does not apply options for its matcher other than enabled: false" do
                expect { settings.send(:instrument, integration_name, describes: /api\.example/, service_name: "other") }
                  .to_not change { integration.configuration(/api\.example/).service_name }
              end
            end

            context "after it was instrumented" do
              before do
                settings.send(:instrument, integration_name)
                settings.send(:instrument, integration_name, enabled: false)
              end

              it "enables it when given enabled: true" do
                expect { settings.send(:instrument, integration_name, enabled: true) }
                  .to change { integration.default_configuration.enabled }.from(false).to(true)
              end

              it "stays disabled when given other options" do
                expect(integration).to_not receive(:configure)

                settings.send(:instrument, integration_name, service_name: "other")

                expect(integration.default_configuration.enabled).to be false
              end
            end
          end

          context "when the integration reports itself enabled while its default configuration is disabled" do
            include_context "registry with integration" do
              let(:integration_class) do
                Class.new do
                  include Datadog::Tracing::Contrib::Integration
                  include Datadog::Tracing::Contrib::Configurable

                  def disabled?
                    false
                  end
                end
              end
            end

            before { integration.default_configuration.enabled = false }

            it "configures and instruments it for a describes matcher" do
              settings.send(:instrument, integration_name, describes: /api\.example/, enabled: false)

              expect(integration.configurations.keys).to include(/api\.example/)
              expect(settings.instrumented_integrations).to include(integration_name => integration)
            end
          end
        end

        describe "#instrumented_integrations" do
          subject(:instrumented_integrations) { settings.instrumented_integrations }

          it { is_expected.to be_frozen }
        end

        describe "#instrumented_built_in_integrations" do
          subject(:instrumented_built_in_integrations) { settings.instrumented_built_in_integrations }

          include_context "registry with integration"

          let(:alias_name) { :example_alias }
          let(:custom_integration_name) { :custom }
          let(:custom_integration) { integration_class.new(custom_integration_name) }

          before do
            stub_const("Datadog::Tracing::Contrib::BUILT_IN_INTEGRATIONS", [integration])
            registry.add(alias_name, integration)
            registry.add(custom_integration_name, custom_integration)

            settings.send(:instrument, integration_name)
            settings.send(:instrument, alias_name)
            settings.send(:instrument, custom_integration_name)
          end

          it "returns instrumented built-in integrations only once" do
            expect(instrumented_built_in_integrations).to contain_exactly(integration)
            expect(instrumented_built_in_integrations).to be_frozen
          end
        end
      end
    end
  end
end

require "datadog/tracing/contrib/support/spec_helper"

require "datadog"
require "datadog/tracing/contrib/configuration/resolvers/pattern_resolver"

RSpec.describe Datadog::Tracing::Contrib::Configurable do
  describe "implemented" do
    subject(:configurable_class) do
      Class.new.tap do |klass|
        klass.include(described_class)
      end
    end

    describe "instance behavior" do
      subject(:configurable_object) { configurable_class.new }

      describe "#default_configuration" do
        subject(:default_configuration) { configurable_object.default_configuration }

        it { is_expected.to be_a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings) }

        it "defaults to being enabled" do
          expect(default_configuration[:enabled]).to be true
        end

        context "when the integration provides a name and custom settings" do
          let(:settings_class) do
            Class.new do
              include Datadog::Core::Configuration::Base

              option :enabled, default: true

              settings :cache_key do
                option :enabled, default: true
              end
            end
          end

          let(:configurable_class) do
            configuration_settings_class = settings_class

            Class.new.tap do |klass|
              klass.include(described_class)
              klass.send(:define_method, :name) { :test }
              klass.send(:define_method, :new_configuration) { configuration_settings_class.new }
              klass.send(:protected, :new_configuration)
            end
          end

          it "assigns the integration settings path to the configuration and nested settings" do
            expect(default_configuration.class.settings_path).to eq("tracing.test")
            expect(default_configuration.cache_key.class.settings_path).to eq("tracing.test.cache_key")
          end
        end
      end

      describe "#reset_configuration!" do
        subject(:reset_configuration!) { configurable_object.reset_configuration! }

        it "generates a new default configuration" do
          expect { reset_configuration! }.to(change { configurable_object.configuration })
        end

        context "when a configuration has been added" do
          before { configurable_object.configure(:foo, service_name: "bar") }

          it do
            expect { reset_configuration! }.to change { configurable_object.configurations.keys }
              .from(match_array([:default, :foo]))
              .to([:default])
          end
        end
      end

      describe "#configuration" do
        context "when no key is provided" do
          subject(:configuration) { configurable_object.configuration }

          it { is_expected.to be_a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings) }
          it { is_expected.to be(configurable_object.configurations[:default]) }
        end

        context "when a key is provided" do
          subject(:configuration) { configurable_object.configuration(key) }

          let(:key) { :foo }

          context "and the configuration exists" do
            before { configurable_object.configure(:foo, service_name: "bar") }

            it { is_expected.to be_a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings) }
            it { is_expected.to be(configurable_object.configurations[:foo]) }
          end

          context "but the configuration doesn't exist" do
            it { is_expected.to be_a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings) }
            it { is_expected.to be(configurable_object.configurations[:default]) }
          end
        end
      end

      describe "#matching_configuration" do
        subject(:matching_configuration) { configurable_object.matching_configuration(:foo) }

        context "when a configuration matches the value" do
          before { configurable_object.configure(:foo, service_name: "bar") }

          it { is_expected.to be(configurable_object.configuration(:foo)) }
        end

        context "when no configuration matches the value" do
          it { is_expected.to be nil }
        end
      end

      describe "#configurations" do
        subject(:configurations) { configurable_object.configurations }

        context "when nothing has been explicitly configured" do
          it { is_expected.to include(default: a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings)) }
        end

        context "when a configuration has been added" do
          before { configurable_object.configure(:foo, service_name: "bar") }

          it do
            is_expected.to include(
              default: a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings),
              foo: a_kind_of(Datadog::Tracing::Contrib::Configuration::Settings),
            )
          end
        end
      end

      describe "#configure" do
        context "when provided a key" do
          subject(:configure) { configurable_object.configure(key, service_name: "bar") }

          let(:key) { :foo }

          context "as nil or :default" do
            [nil, :default].each do |k|
              let(:key) { k }

              it "reuses the default configuration object" do
                expect { configure }.to_not(change { configurable_object.configuration(key) })
                expect(configurable_object.configuration(key)).to be(configurable_object.configuration(:default))
                expect(configurable_object.configuration(:default).service_name).to eq("bar")
              end
            end
          end

          context "that matches an existing configuration" do
            before { configurable_object.configure(key, service_name: "baz") }

            it "updates the configuration" do
              expect { configure }.to change { configurable_object.configuration(key).service_name }
                .from("baz")
                .to("bar")
            end

            it "reuses the same configuration object" do
              expect { configure }.to_not(change { configurable_object.configuration(key) })
            end
          end

          context "that does not match any configuration" do
            it do
              expect { configure }.to(change { configurable_object.configuration(key) })
            end

            context "when the integration provides a name and custom settings" do
              let(:settings_class) do
                Class.new do
                  include Datadog::Core::Configuration::Base

                  option :enabled, default: true

                  settings :cache_key do
                    option :enabled, default: true
                  end
                end
              end

              let(:configurable_class) do
                configuration_settings_class = settings_class

                Class.new.tap do |klass|
                  klass.include(described_class)
                  klass.send(:define_method, :name) { :test }
                  klass.send(:define_method, :new_configuration) { configuration_settings_class.new }
                  klass.send(:protected, :new_configuration)
                end
              end

              it "assigns the integration settings path to the created configuration" do
                configuration = configure

                expect(configuration.class.settings_path).to eq("tracing.test")
                expect(configuration.cache_key.class.settings_path).to eq("tracing.test.cache_key")
              end
            end
          end
        end
      end

      describe "#configure_fallback" do
        subject(:configure_fallback) { configurable_object.configure_fallback(matcher, service_name: "fallback") }

        let(:configurable_class) do
          Class.new.tap do |klass|
            klass.include(described_class)
            klass.send(:define_method, :resolver) do
              @resolver ||= Datadog::Tracing::Contrib::Configuration::Resolvers::PatternResolver.new
            end
          end
        end
        let(:matcher) { /^orders-/ }

        context "when a configuration with an overlapping matcher exists" do
          before { configurable_object.configure("orders-priority", service_name: "explicit") }

          it "resolves values that both matchers match to the existing configuration" do
            configure_fallback

            expect(configurable_object.resolve("orders-priority").service_name).to eq("explicit")
            expect(configurable_object.resolve("orders-other").service_name).to eq("fallback")
          end

          context "when a configuration with an overlapping matcher is configured afterwards" do
            it "resolves values that both matchers match to the configuration configured afterwards" do
              configure_fallback
              configurable_object.configure("orders-other", service_name: "later")

              expect(configurable_object.resolve("orders-other").service_name).to eq("later")
            end
          end
        end

        context "when a configuration with the same matcher exists" do
          before { configurable_object.configure(matcher, service_name: "explicit") }

          it "updates the existing configuration object" do
            expect { configure_fallback }.to change { configurable_object.configuration(matcher).service_name }
              .from("explicit")
              .to("fallback")
            expect(configure_fallback).to be(configurable_object.configuration(matcher))
          end
        end

        context "when the matcher is :default" do
          let(:matcher) { :default }

          it "raises an ArgumentError" do
            expect { configure_fallback }.to raise_error(ArgumentError, /matcher other than :default/)
          end
        end
      end
    end
  end
end

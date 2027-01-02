require "datadog/di/spec_helper"
require "datadog/di"
require "timeout"

# Note: this file contains integration tests for instrumentation.
# This level of testing requires using ProbeManager in addition to Instrumenter.
# For Instrumenter-only tests, use instrumenter_spec.rb in the parent
# directory.

# rubocop:disable Style/RescueModifier

class InstrumentationSpecTestClass
  class TestException < StandardError
  end

  def initialize
    @ivar = "start value"
  end

  def test_method(a = 1)
    42
  end

  def long_test_method
    # This method is used to assert on @duration, and +test_method+
    # somehow managed to report an execution time of 0.0 in CI one time
    # (though normally it takes about 1 microsecond).
    Object.methods.length > 0 and 42
  end

  def mutating_method(greeting)
    greeting.sub!("hello", "bye")
  end

  def ivar_mutating_method
    @ivar.sub!("start value", "altered value")
  end

  def exception_method
    raise TestException, "Test exception"
  end

  def binary_data_method
    # Return a string with high bytes that will fail JSON encoding
    # 300 bytes to exceed default max_capture_string_length of 255
    ((128..255).to_a * 3)[0...300].map { |i| i.chr(Encoding::BINARY) }.join.force_encoding(Encoding::BINARY)
  end

  def binary_data_param_method(binary_param, normal_param)
    # Method with binary data in parameters
    binary_param.length + normal_param.length
  end

  def collection_method(items)
    items
  end

  def called_while_sending
    nil
  end
end

RSpec.describe "Instrumentation integration" do
  di_test

  let(:diagnostics_transport) do
    double(Datadog::DI::Transport::Diagnostics::Transport)
  end

  let(:input_transport) do
    double(Datadog::DI::Transport::Input::Transport)
  end

  before do
    # We do not have any configurations in CI that have an agent
    # implementing debugger endpoints that are used by DI transport
    # (besides system tests which use an actual agent).
    # Therefore, if we attempt to actually put payloads on the network,
    # the requests will fail.
    # Since this test enables propagation of all exceptions through DI
    # for early detection of problems, these failing requests would
    # manifest in the test suite rather than being ignored as they would be
    # in customer applications.
    allow(Datadog::DI::Transport::HTTP).to receive(:diagnostics).and_return(diagnostics_transport)
    allow(Datadog::DI::Transport::HTTP).to receive(:input).and_return(input_transport)
    allow(diagnostics_transport).to receive(:send_diagnostics)
    allow(input_transport).to receive(:send_input)
  end

  after do
    component.shutdown!
  end

  let(:settings) do
    Datadog::Core::Configuration::Settings.new.tap do |settings|
      settings.remote.enabled = true
      settings.dynamic_instrumentation.enabled = true
      settings.dynamic_instrumentation.internal.development = true
      settings.dynamic_instrumentation.internal.propagate_all_exceptions = true
    end
  end

  let(:instrumenter) do
    component.instrumenter
  end

  let(:probe_manager) do
    component.probe_manager
  end

  let(:agent_settings) do
    instance_double_agent_settings
  end

  let(:logger) { logger_allowing_debug }

  let(:telemetry) { nil }

  let(:component) do
    # TODO should this use Component.new? We have to manually pass in
    # the code tracker in that case.
    #
    # Call start! so probe installation actually proceeds — the
    # definition trace point is disabled until start!, and the probe
    # notifier worker isn't running until start!.
    Datadog::DI::Component.build(settings, agent_settings, logger, telemetry: telemetry, statsd: nil).tap do |component|
      if component.nil?
        raise "Component failed to create - unsuitable environment? Check log entries"
      end
      component.start!
    end
  end

  let(:expected_installed_payload) do
    {ddsource: "dd_debugger",
     debugger: {
       diagnostics: {
         parentId: nil,
         probeId: String,
         probeVersion: 0,
         runtimeId: String,
         status: "INSTALLED",
       },
     },
     message: String,
     service: "rspec",
     timestamp: Integer}
  end

  let(:expected_emitting_payload) do
    {ddsource: "dd_debugger",
     debugger: {
       diagnostics: {
         parentId: nil,
         probeId: String,
         probeVersion: 0,
         runtimeId: String,
         status: "EMITTING",
       },
     },
     message: String,
     service: "rspec",
     timestamp: Integer}
  end

  context "log probe" do
    before do
      allow(Datadog::DI).to receive(:current_component).and_return(component)
    end

    let(:agent_settings) do
      instance_double_agent_settings_with_stubs
    end

    context "method probe" do
      context "basic probe" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            type_name: "InstrumentationSpecTestClass", method_name: "test_method",
            capture_snapshot: false)
        end

        it "invokes probe" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          expect(input_transport).to receive(:send_input)
          probe_manager.add_probe(probe)
          expect(component.probe_notifier_worker).to receive(:add_snapshot).once.and_call_original
          expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
          component.probe_notifier_worker.flush
        end

        def run_test
          expect(diagnostics_transport).to receive(:send_diagnostics)
          # add_snapshot expectation replaces assertion on send_input
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          yield

          component.probe_notifier_worker.flush

          expect(payload).to be_a(Hash)
          expect(payload).to include(:debugger)
          snapshot = payload.fetch(:debugger).fetch(:snapshot)
          expect(snapshot.fetch(:captures)).to eq({})
        end

        it "assembles expected notification payload which does not include captures" do
          run_test do
            expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
          end
        end

        # Removes the top-level constants that the example defined, so its
        # test classes do not leak into later examples.
        def remove_top_level_constants(*names)
          names.each do |name|
            Object.send(:remove_const, name) if Object.const_defined?(name, false)
          end
        end

        context "when class with target method is defined after probe is added to probe manager" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              type_name: "InstrumentationDelayedTestClass", method_name: "test_method",
              capture_snapshot: false)
          end

          after { remove_top_level_constants(:InstrumentationDelayedTestClass) }

          def run_delayed_installation_test(expected_location_type:, &define_target_class)
            expect(diagnostics_transport).to receive(:send_diagnostics)
            # add_snapshot expectation replaces assertion on send_input
            expect(probe_manager.add_probe(probe)).to be false

            expect(probe_manager.probe_repository.pending_probes).to eq(probe.id => probe)
            expect(probe_manager.probe_repository.installed_probes).to be_empty

            target_class = define_target_class.call

            expect(probe_manager.probe_repository.pending_probes).to be_empty
            expect(probe_manager.probe_repository.installed_probes).to eq(probe.id => probe)

            payload = nil
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
              payload = payload_
            end

            expect(target_class.new.test_method).to eq(43)
            component.probe_notifier_worker.flush

            snapshot = payload.fetch(:debugger).fetch(:snapshot)
            expect(snapshot).to match(
              id: String,
              timestamp: Integer,
              evaluationErrors: [],
              probe: {id: "1234", version: 0, location: {
                method: "test_method", type: expected_location_type,
              }},
              language: "ruby",
              stack: Array,
              captures: {},
            )
          end

          it "installs probe which then is invoked and creates expected snapshot" do
            run_delayed_installation_test(expected_location_type: "InstrumentationDelayedTestClass") do
              class InstrumentationDelayedTestClass # rubocop:disable Lint/ConstantDefinitionInBlock
                def test_method
                  43
                end
              end
              InstrumentationDelayedTestClass
            end
          end

          context "when the probe type name has a root namespace prefix" do
            let(:probe) do
              Datadog::DI::Probe.new(id: "1234", type: :log,
                type_name: type_name, method_name: "test_method",
                capture_snapshot: false)
            end

            context "when the type name starts with ::" do
              let(:type_name) { "::InstrumentationDelayedRootPrefixTestClass" }

              it "installs probe which then is invoked and creates snapshot with the type name as written" do
                run_delayed_installation_test(expected_location_type: "::InstrumentationDelayedRootPrefixTestClass") do
                  class InstrumentationDelayedRootPrefixTestClass # rubocop:disable Lint/ConstantDefinitionInBlock
                    def test_method
                      43
                    end
                  end
                  InstrumentationDelayedRootPrefixTestClass
                end
              end
            end

            context "when the type name starts with Object::" do
              let(:type_name) { "Object::InstrumentationDelayedObjectPrefixTestClass" }

              it "installs probe which then is invoked and creates snapshot with the type name as written" do
                run_delayed_installation_test(expected_location_type: "Object::InstrumentationDelayedObjectPrefixTestClass") do
                  class InstrumentationDelayedObjectPrefixTestClass # rubocop:disable Lint/ConstantDefinitionInBlock
                    def test_method
                      43
                    end
                  end
                  InstrumentationDelayedObjectPrefixTestClass
                end
              end
            end

            context "when the type name starts with ::Object::" do
              let(:type_name) { "::Object::InstrumentationDelayedRootObjectPrefixTestClass" }

              it "installs probe which then is invoked and creates snapshot with the type name as written" do
                run_delayed_installation_test(expected_location_type: "::Object::InstrumentationDelayedRootObjectPrefixTestClass") do
                  class InstrumentationDelayedRootObjectPrefixTestClass # rubocop:disable Lint/ConstantDefinitionInBlock
                    def test_method
                      43
                    end
                  end
                  InstrumentationDelayedRootObjectPrefixTestClass
                end
              end
            end
          end

          context "when the class is a derived class" do
            let(:probe) do
              Datadog::DI::Probe.new(id: "1234", type: :log,
                type_name: "InstrumentationDelayedDerivedTestClass", method_name: "test_method",
                capture_snapshot: false)
            end

            after do
              remove_top_level_constants(:InstrumentationDelayedDerivedTestClass, :InstrumentationDelayedBaseClass)
            end

            it "invokes probe and creates expected snapshot" do
              run_delayed_installation_test(expected_location_type: "InstrumentationDelayedDerivedTestClass") do
                class InstrumentationDelayedBaseClass # rubocop:disable Lint/ConstantDefinitionInBlock
                end

                class InstrumentationDelayedDerivedTestClass < InstrumentationDelayedBaseClass # rubocop:disable Lint/ConstantDefinitionInBlock
                  def test_method
                    43
                  end
                end
                InstrumentationDelayedDerivedTestClass
              end
            end
          end
        end

        context "when class exists without target method and method is defined after probe is added to probe manager" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              type_name: "InstrumentationDelayedPartialTestClass", method_name: "test_method",
              capture_snapshot: false)
          end

          after { remove_top_level_constants(:InstrumentationDelayedPartialTestClass) }

          it "invokes probe and creates expected snapshot" do
            class InstrumentationDelayedPartialTestClass # rubocop:disable Lint/ConstantDefinitionInBlock
              # test_method should not be defined here
            end

            expect(diagnostics_transport).to receive(:send_diagnostics)
            # add_snapshot expectation replaces assertion on send_input
            expect(probe_manager.add_probe(probe)).to be true

            class InstrumentationDelayedPartialTestClass # rubocop:disable Lint/ConstantDefinitionInBlock
              def test_method
                43
              end
            end

            payload = nil
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
              payload = payload_
            end

            expect(InstrumentationDelayedPartialTestClass.new.test_method).to eq(43)
            component.probe_notifier_worker.flush

            snapshot = payload.fetch(:debugger).fetch(:snapshot)
            expect(snapshot).to match(
              id: String,
              timestamp: Integer,
              evaluationErrors: [],
              probe: {id: "1234", version: 0, location: {
                method: "test_method", type: "InstrumentationDelayedPartialTestClass",
              }},
              language: "ruby",
              # TODO the stack trace here does not contain the target method
              # as the first frame - see the comment in Instrumenter.
              stack: Array,
              captures: {},
            )
          end
        end

        context "when class exists and target method is virtual" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              type_name: "InstrumentationVirtualTestClass", method_name: "test_method",
              capture_snapshot: false)
          end

          after { remove_top_level_constants(:InstrumentationVirtualTestClass) }

          it "invokes probe and creates expected snapshot" do
            class InstrumentationVirtualTestClass # rubocop:disable Lint/ConstantDefinitionInBlock
              def method_missing(name) # rubocop:disable Style/MissingRespondToMissing
                name
              end
            end

            expect(diagnostics_transport).to receive(:send_diagnostics)
            # add_snapshot expectation replaces assertion on send_input
            expect(probe_manager.add_probe(probe)).to be true

            payload = nil
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
              payload = payload_
            end

            expect(InstrumentationVirtualTestClass.new.test_method).to eq(:test_method)
            component.probe_notifier_worker.flush

            snapshot = payload.fetch(:debugger).fetch(:snapshot)
            expect(snapshot).to match(
              id: String,
              timestamp: Integer,
              evaluationErrors: [],
              probe: {id: "1234", version: 0, location: {
                method: "test_method", type: "InstrumentationVirtualTestClass",
              }},
              language: "ruby",
              # TODO the stack trace here does not contain the target method
              # as the first frame - see the comment in Instrumenter.
              stack: Array,
              captures: {},
            )
          end
        end
      end

      context "with another log probe on a method that the snapshot send calls" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            type_name: "InstrumentationSpecTestClass", method_name: "test_method",
            capture_snapshot: false)
        end

        let(:send_callee_probe) do
          Datadog::DI::Probe.new(id: "send-callee", type: :log,
            type_name: "InstrumentationSpecTestClass", method_name: "called_while_sending",
            capture_snapshot: false)
        end

        let(:sent_events) { [] }

        before do
          # The transport double calls the probed method while it sends the
          # first batch, in place of the Ruby methods that the real input
          # transport calls during a send.
          allow(input_transport).to receive(:send_input) do |batch, *_args|
            first_batch = sent_events.empty?
            sent_events.concat(batch)
            InstrumentationSpecTestClass.new.called_while_sending if first_batch
          end

          probe_manager.add_probe(send_callee_probe)
          probe_manager.add_probe(probe)
        end

        it "sends the snapshot of the application call only" do
          expect(InstrumentationSpecTestClass.new.test_method).to eq(42)

          Timeout.timeout(5) { component.probe_notifier_worker.flush }

          probe_ids = sent_events.map { |event| event.payload.dig(:debugger, :snapshot, :probe, :id) }
          expect(probe_ids).to eq(["1234"])
        end
      end

      context "enriched probe" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            type_name: "InstrumentationSpecTestClass", method_name: "test_method",
            capture_snapshot: true)
        end

        let(:expected_captures) do
          {
            entry: {arguments: {
              self: {
                type: "InstrumentationSpecTestClass",
                fields: {
                  "@ivar": {type: "String", value: "start value"},
                },
              },
            }},
            return: {arguments: {
              self: {
                type: "InstrumentationSpecTestClass",
                fields: {
                  "@ivar": {type: "String", value: "start value"},
                },
              },
              "@return": {type: "Integer", value: "42"},
            }, throwable: nil},
          }
        end

        it "invokes probe" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          expect(input_transport).to receive(:send_input)
          probe_manager.add_probe(probe)
          expect(component.probe_notifier_worker).to receive(:add_snapshot).once.and_call_original
          expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
          component.probe_notifier_worker.flush
        end

        def run_test
          expect(diagnostics_transport).to receive(:send_diagnostics)
          # add_snapshot expectation replaces assertion on send_input
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          yield

          component.probe_notifier_worker.flush

          expect(payload).to be_a(Hash)
          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures).to eq(expected_captures)
        end

        it "assembles expected notification payload" do
          run_test do
            expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
          end
        end

        context "when argument is mutated by method" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              type_name: "InstrumentationSpecTestClass", method_name: "mutating_method",
              capture_snapshot: true)
          end

          let(:expected_captures) do
            {
              entry: {
                arguments: {
                  arg1: {type: "String", value: "hello world"},
                  self: {
                    type: "InstrumentationSpecTestClass",
                    fields: {
                      "@ivar": {type: "String", value: "start value"},
                    },
                  },
                },
              },
              return: {
                arguments: {
                  self: {
                    type: "InstrumentationSpecTestClass",
                    fields: {
                      "@ivar": {type: "String", value: "start value"},
                    },
                  },
                  "@return": {type: "String", value: "bye world"},
                },
                throwable: nil,
              },
            }
          end

          it "captures original argument value at entry" do
            run_test do
              expect(InstrumentationSpecTestClass.new.mutating_method("hello world")).to eq("bye world")
            end
          end
        end

        context "when method raises an exception" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              type_name: "InstrumentationSpecTestClass", method_name: "exception_method",
              capture_snapshot: true)
          end

          it "populates throwable in captures" do
            expect(diagnostics_transport).to receive(:send_diagnostics)
            probe_manager.add_probe(probe)
            payload = nil
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
              payload = payload_
            end

            expect do
              InstrumentationSpecTestClass.new.exception_method
            end.to raise_error(InstrumentationSpecTestClass::TestException, /Test exception/)

            component.probe_notifier_worker.flush

            expect(payload).to be_a(Hash)
            captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
            throwable = captures.fetch(:return).fetch(:throwable)
            expect(throwable[:type]).to eq("InstrumentationSpecTestClass::TestException")
            expect(throwable[:message]).to eq("Test exception")
            expect(throwable[:stacktrace]).to be_an(Array)
            expect(throwable[:stacktrace]).not_to be_empty
          end
        end

        context "when instance variable is mutated by method" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              type_name: "InstrumentationSpecTestClass", method_name: "ivar_mutating_method",
              capture_snapshot: true)
          end

          let(:expected_captures) do
            {
              entry: {arguments: {
                self: {
                  type: "InstrumentationSpecTestClass",
                  fields: {
                    "@ivar": {type: "String", value: "start value"},
                  },
                },
              }},
              return: {arguments: {
                self: {
                  type: "InstrumentationSpecTestClass",
                  fields: {
                    "@ivar": {type: "String", value: "altered value"},
                  },
                },
                "@return": {type: "String", value: "altered value"},
              }, throwable: nil},
            }
          end

          it "captures original instance variable value at entry" do
            run_test do
              expect(InstrumentationSpecTestClass.new.ivar_mutating_method).to eq("altered value")
            end
          end
        end
      end

      context "with capture expression referencing a positional argument" do
        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "test_method"},
            captureExpressions: [
              {name: "arg1", expr: {dsl: "arg1", json: {ref: "arg1"}}},
            ],
          }
        end

        it "evaluates the expression against arg locals at return time" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          expect(InstrumentationSpecTestClass.new.test_method(7)).to eq(42)
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures.fetch(:return).fetch(:captureExpressions)).to eq(
            "arg1" => {type: "Integer", value: "7"},
          )
          expect(captures).not_to have_key(:entry)
        end
      end

      context "with capture expression and evaluateAt: ENTRY" do
        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "mutating_method"},
            evaluateAt: "ENTRY",
            captureExpressions: [
              {name: "greeting_at_entry", expr: {dsl: "arg1", json: {ref: "arg1"}}},
            ],
          }
        end

        it "evaluates against pre-super scope and emits under captures.entry" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          greeting = +"hello world"
          InstrumentationSpecTestClass.new.mutating_method(greeting)
          expect(greeting).to eq("bye world")
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures.fetch(:entry).fetch(:captureExpressions)).to eq(
            "greeting_at_entry" => {type: "String", value: "hello world"},
          )
          expect(captures).not_to have_key(:return)
        end
      end

      context "with @duration capture expression and evaluateAt: ENTRY" do
        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "mutating_method"},
            evaluateAt: "ENTRY",
            captureExpressions: [
              {name: "duration_at_entry", expr: {dsl: "@duration", json: {ref: "@duration"}}},
            ],
          }
        end

        it "captures @duration as an undefined (nil) value without an evaluation error" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          InstrumentationSpecTestClass.new.mutating_method(+"hello world")
          component.probe_notifier_worker.flush

          snapshot = payload.fetch(:debugger).fetch(:snapshot)
          captures = snapshot.fetch(:captures)
          expect(captures.fetch(:entry).fetch(:captureExpressions)).to eq(
            "duration_at_entry" => {type: "NilClass", isNull: true},
          )
          expect(captures).not_to have_key(:return)
          expect(snapshot.fetch(:evaluationErrors, [])).to be_empty
        end
      end

      context "with capture expression and evaluateAt: EXIT (explicit, same as default)" do
        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "mutating_method"},
            evaluateAt: "EXIT",
            captureExpressions: [
              {name: "greeting_at_exit", expr: {dsl: "arg1", json: {ref: "arg1"}}},
            ],
          }
        end

        it "evaluates against post-super scope (post-mutation values) and emits under captures.return" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          InstrumentationSpecTestClass.new.mutating_method(+"hello world")
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures.fetch(:return).fetch(:captureExpressions)).to eq(
            "greeting_at_exit" => {type: "String", value: "bye world"},
          )
          expect(captures).not_to have_key(:entry)
        end
      end

      context "with both captureSnapshot=true and capture_expressions (mutual exclusion)" do
        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "test_method"},
            captureSnapshot: true,
            captureExpressions: [
              {name: "arg1", expr: {dsl: "arg1", json: {ref: "arg1"}}},
            ],
          }
        end

        it "emits the snapshot captures block and omits captureExpressions" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          expect(InstrumentationSpecTestClass.new.test_method(7)).to eq(42)
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures.fetch(:entry)).to have_key(:arguments)
          expect(captures.fetch(:entry)).not_to have_key(:captureExpressions)
          expect(captures.fetch(:return)).to have_key(:arguments)
          expect(captures.fetch(:return)).not_to have_key(:captureExpressions)
        end
      end

      context "with capture expressions and an exhausted per-fire time budget" do
        before do
          allow(settings.dynamic_instrumentation).to receive(:max_time_to_serialize_ms).and_return(0)
        end

        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "test_method"},
            captureExpressions: [
              {name: "arg1", expr: {dsl: "arg1", json: {ref: "arg1"}}},
            ],
          }
        end

        it "emits notCapturedReason:timeout stubs in the return block" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          expect(InstrumentationSpecTestClass.new.test_method(7)).to eq(42)
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures.fetch(:return).fetch(:captureExpressions)).to eq(
            "arg1" => {notCapturedReason: "timeout"},
          )
          expect(captures).not_to have_key(:entry)
        end
      end

      context "with capture expressions whose evaluation outlasts the per-fire time budget" do
        before do
          allow(settings.dynamic_instrumentation).to receive(:max_time_to_serialize_ms).and_return(5)
        end

        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "test_method"},
            captureExpressions: [
              {name: "count", expr: {dsl: "len(arg1)", json: {len: {ref: "arg1"}}}},
              {name: "filtered", expr: {dsl: "arg1.filter(@it >= 0)",
                                        json: {filter: [{ref: "arg1"}, {ge: [{ref: "@it"}, 0]}]}}},
            ],
          }
        end

        it "captures the expression evaluated within the budget and stops the one evaluating when it runs out" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          expect(InstrumentationSpecTestClass.new.test_method(Array.new(2_000_000) { |i| i })).to eq(42)
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures.fetch(:return).fetch(:captureExpressions)).to eq(
            "count" => {type: "Integer", value: "2000000"},
            "filtered" => {notCapturedReason: "timeout"},
          )
        end
      end

      context "with snapshot capture and an exhausted per-fire time budget" do
        before do
          allow(settings.dynamic_instrumentation).to receive(:max_time_to_serialize_ms).and_return(0)
        end

        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "test_method"},
            captureSnapshot: true,
          }
        end

        it "emits notCapturedReason:timeout stubs for @return and self in the return block" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          expect(InstrumentationSpecTestClass.new.test_method(7)).to eq(42)
          component.probe_notifier_worker.flush

          return_arguments = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures).fetch(:return).fetch(:arguments)
          expect(return_arguments[:@return]).to eq(
            type: "Integer", notCapturedReason: "timeout",
          )
          expect(return_arguments[:self]).to eq(
            type: "InstrumentationSpecTestClass", notCapturedReason: "timeout",
          )
        end
      end

      context "with a capture expression that raises during evaluation" do
        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "test_method"},
            captureExpressions: [
              {name: "bad_len", expr: {dsl: "len(undefined)", json: {len: {ref: "undefined"}}}},
            ],
          }
        end

        it "omits the failed key from captureExpressions and appends to evaluationErrors" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          expect(InstrumentationSpecTestClass.new.test_method(7)).to eq(42)
          component.probe_notifier_worker.flush

          snapshot = payload.fetch(:debugger).fetch(:snapshot)
          captures = snapshot.fetch(:captures)
          expect(captures.fetch(:return).fetch(:captureExpressions)).to eq({})
          expect(captures).not_to have_key(:entry)

          evaluation_errors = snapshot.fetch(:evaluationErrors)
          matching = evaluation_errors.select { |e| e[:expr] == "bad_len" }
          expect(matching).not_to be_empty
          expect(matching.first[:message]).to include("ExpressionEvaluationError")
        end
      end

      context "with snapshot capture and probe-level maxLength override" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            type_name: "InstrumentationSpecTestClass", method_name: "mutating_method",
            capture_snapshot: true,
            max_capture_string_length: 4)
        end

        it "truncates strings in entry args, return value, and self to the probe-level limit" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          expect(InstrumentationSpecTestClass.new.mutating_method("hello world")).to eq("bye world")
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          expect(captures.fetch(:entry).fetch(:arguments).fetch(:arg1)).to include(
            type: "String", value: "hell", truncated: true,
          )
          expect(captures.fetch(:return).fetch(:arguments).fetch(:@return)).to include(
            type: "String", value: "bye ", truncated: true,
          )
          ivar = captures.fetch(:return).fetch(:arguments).fetch(:self).fetch(:fields).fetch(:@ivar)
          expect(ivar).to include(type: "String", value: "star", truncated: true)
        end
      end

      context "with snapshot capture and probe-level maxCollectionSize override" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            type_name: "InstrumentationSpecTestClass", method_name: "collection_method",
            capture_snapshot: true,
            max_capture_collection_size: 2)
        end

        it "truncates arrays in entry args, return value, and self ivar to the probe-level limit" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          probe_manager.add_probe(probe)
          payload = nil
          expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
            payload = payload_
          end

          instance = InstrumentationSpecTestClass.new
          instance.instance_variable_set(:@ivar, [10, 20, 30, 40, 50])
          expect(instance.collection_method([1, 2, 3, 4, 5])).to eq([1, 2, 3, 4, 5])
          component.probe_notifier_worker.flush

          captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
          arg1 = captures.fetch(:entry).fetch(:arguments).fetch(:arg1)
          expect(arg1).to include(type: "Array", notCapturedReason: "collectionSize", size: 5)
          expect(arg1.fetch(:elements).size).to eq(2)
          ret = captures.fetch(:return).fetch(:arguments).fetch(:@return)
          expect(ret).to include(type: "Array", notCapturedReason: "collectionSize", size: 5)
          expect(ret.fetch(:elements).size).to eq(2)
          ivar = captures.fetch(:return).fetch(:arguments).fetch(:self).fetch(:fields).fetch(:@ivar)
          expect(ivar).to include(type: "Array", notCapturedReason: "collectionSize", size: 5)
          expect(ivar.fetch(:elements).size).to eq(2)
        end
      end

      context "when target is invoked" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            type_name: "InstrumentationSpecTestClass", method_name: "test_method")
        end

        it "notifies agent that probe is emitting" do
          expect(component.probe_notifier_worker).to receive(:add_status) do |status|
            expect(status).to match(expected_installed_payload)
          end
          probe_manager.add_probe(probe)
          expect(component.probe_notifier_worker).to receive(:add_status) do |status|
            expect(status).to match(expected_emitting_payload)
          end
          allow(component.probe_notifier_worker).to receive(:add_snapshot)
          expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
          component.probe_notifier_worker.flush
        end

        context "when target is invoked multiple times" do
          it "notifies that probe is emitting only once at first invocation" do
            expect(component.probe_notifier_worker).to receive(:add_status) do |status|
              expect(status).to match(expected_installed_payload)
            end
            probe_manager.add_probe(probe)

            expect(component.probe_notifier_worker).to receive(:add_status) do |status|
              expect(status).to match(expected_emitting_payload)
            end
            expect(component.probe_notifier_worker).to receive(:add_snapshot)
            expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
            component.probe_notifier_worker.flush

            expect(component.probe_notifier_worker).not_to receive(:add_status)
            expect(component.probe_notifier_worker).to receive(:add_snapshot)
            expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
            component.probe_notifier_worker.flush
          end
        end
      end

      context "when message template references special variables" do
        let(:probe) do
          Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
        end

        let(:probe_spec) do
          {
            id: "1234",
            type: "LOG_PROBE",
            where: {typeName: "InstrumentationSpecTestClass", methodName: "test_method"},
            segments: segments,
          }
        end

        context "@duration" do
          let(:segments) do
            [
              {str: "hello "},
              {json: {ref: "@duration"}, dsl: "@duration"},
              {str: " ms"},
            ]
          end

          let(:probe_spec) do
            {
              id: "1234",
              type: "LOG_PROBE",
              where: {typeName: "InstrumentationSpecTestClass", methodName: "long_test_method"},
              segments: segments,
            }
          end

          it "substitutes the expected value" do
            probe_manager.add_probe(probe)

            expect(component.probe_notifier_worker).to receive(:add_status) do |status|
              expect(status).to match(expected_emitting_payload)
            end
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |snapshot|
              expect(snapshot.fetch(:message)).to match(/\Ahello (\d+\.\d+) ms\z/)
              snapshot.fetch(:message) =~ /\Ahello (\d+\.\d+) ms\z/
              value = Float($1)
              # Actual execution time varies greatly in CI.
              # We had a test run where the method was reported to take
              # exactly zero seconds, and also 26 and 40 seconds.
              # The current version calls Process.clock_gettime directly
              # instead of using our helper which could invoke customer code
              # and also be mocked.
              # The reported duration in local test runs is about 0.03 seconds.
              expect(value).to be > 0
              # Set upper bound at 1000 seconds... should be safe given the
              # highest value seen so far was 40 seconds (for a method that
              # compares length of an array with an integer).
              expect(value).to be < 1000
            end
            expect(InstrumentationSpecTestClass.new.long_test_method).to eq(42)
            component.probe_notifier_worker.flush
          end
        end

        context "@return" do
          let(:segments) do
            [
              {str: "hello "},
              {json: {ref: "@return"}, dsl: "@return"},
            ]
          end

          it "substitutes the expected value" do
            probe_manager.add_probe(probe)

            expect(component.probe_notifier_worker).to receive(:add_status) do |status|
              expect(status).to match(expected_emitting_payload)
            end
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |snapshot|
              expect(snapshot.fetch(:message)).to eq "hello 42"
            end
            expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
            component.probe_notifier_worker.flush
          end
        end

        context "@exception" do
          let(:segments) do
            [
              {str: "hello "},
              {json: {ref: "@exception"}, dsl: "@exception"},
            ]
          end

          context "when method does not raise an exception" do
            it "substitutes nil" do
              probe_manager.add_probe(probe)

              expect(component.probe_notifier_worker).to receive(:add_status) do |status|
                expect(status).to match(expected_emitting_payload)
              end
              expect(component.probe_notifier_worker).to receive(:add_snapshot) do |snapshot|
                # TODO should we serialize nil as empty string?
                expect(snapshot.fetch(:message)).to eq "hello nil"
              end
              expect(InstrumentationSpecTestClass.new.test_method).to eq(42)
              component.probe_notifier_worker.flush
            end
          end

          context "when method does raises an exception" do
            let(:probe_spec) do
              {
                id: "1234",
                type: "LOG_PROBE",
                where: {typeName: "InstrumentationSpecTestClass", methodName: "exception_method"},
                segments: segments,
              }
            end

            it "substitutes the expected value" do
              probe_manager.add_probe(probe)

              expect(component.probe_notifier_worker).to receive(:add_status) do |status|
                expect(status).to match(expected_emitting_payload)
              end
              expect(component.probe_notifier_worker).to receive(:add_snapshot) do |snapshot|
                expect(snapshot.fetch(:message)).to eq "hello #<InstrumentationSpecTestClass::TestException>"
              end
              expect do
                InstrumentationSpecTestClass.new.exception_method
                # TODO the exception class name should be in the assertion.
              end.to raise_error(InstrumentationSpecTestClass::TestException, /Test exception/)
              component.probe_notifier_worker.flush
            end
          end
        end
      end

      context "circuit breaker" do
        before do
          # Set very low threshold to trigger circuit breaker
          settings.dynamic_instrumentation.internal.max_processing_time = 1e-8
        end

        let(:probe) do
          Datadog::DI::Probe.new(
            id: "circuit-breaker-test",
            type: :log,
            type_name: "InstrumentationSpecTestClass",
            method_name: "mutating_method",
            capture_snapshot: true,
          )
        end

        let(:expected_disabled_payload) do
          {
            ddsource: "dd_debugger",
            debugger: {
              diagnostics: {
                parentId: nil,
                probeId: "circuit-breaker-test",
                probeVersion: 0,
                runtimeId: String,
                status: "ERROR",
                exception: {
                  type: "Error",
                  message: String,
                },
              },
            },
            message: /Probe circuit-breaker-test was disabled because it consumed .+ seconds of CPU time in DI processing/,
            service: "rspec",
            timestamp: Integer,
          }
        end

        it "disables probe after first execution and sends disabled status notification" do
          # Generate a deeply nested hash (10 keys per level, 5 levels deep)
          deep_hash = generate_deep_hash(10, 5)

          # Track all status notifications
          status_payloads = []
          allow(diagnostics_transport).to receive(:send_diagnostics) do |payloads|
            status_payloads.concat(payloads)
          end

          # Add probe
          probe_manager.add_probe(probe)

          # Expect snapshot on first execution
          expect(component.probe_notifier_worker).to receive(:add_snapshot).once.and_call_original

          # Execute the instrumented method
          InstrumentationSpecTestClass.new.mutating_method(deep_hash.dup.to_s)
          component.probe_notifier_worker.flush

          # Verify probe was disabled
          expect(probe.enabled?).to be false

          # Verify we got INSTALLED, EMITTING, and ERROR (disabled) status notifications
          expect(status_payloads.length).to be >= 3

          installed_payload = status_payloads.find { |p| p.dig(:debugger, :diagnostics, :status) == "INSTALLED" }
          emitting_payload = status_payloads.find { |p| p.dig(:debugger, :diagnostics, :status) == "EMITTING" }
          disabled_payload = status_payloads.find { |p| p.dig(:debugger, :diagnostics, :status) == "ERROR" }

          expect(installed_payload).not_to be_nil
          expect(emitting_payload).not_to be_nil
          expect(disabled_payload).not_to be_nil

          # Verify disabled notification payload
          expect(disabled_payload).to match(expected_disabled_payload)

          # Execute again - should not generate another snapshot or disabled notification
          expect(component.probe_notifier_worker).not_to receive(:add_snapshot)

          initial_payload_count = status_payloads.length
          InstrumentationSpecTestClass.new.mutating_method("hello")
          component.probe_notifier_worker.flush

          # No new status notifications should be sent
          expect(status_payloads.length).to eq(initial_payload_count)
        end
      end
    end

    context "line probe" do
      with_code_tracking

      context "simple log probe" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            file: "instrumentation_integration_test_class.rb", line_no: 40,
            capture_snapshot: false)
        end

        before do
          Object.send(:remove_const, :InstrumentationIntegrationTestClass) rescue nil
          load File.join(File.dirname(__FILE__), "instrumentation_integration_test_class.rb")
        end

        shared_examples "simple log probe" do
          it "invokes probe" do
            expect(diagnostics_transport).to receive(:send_diagnostics)
            # add_snapshot expectation replaces assertion on send_input
            probe_manager.add_probe(probe)
            component.probe_notifier_worker.flush
            expect(probe_manager.probe_repository.installed_probes.length).to eq 1
            expect(component.probe_notifier_worker).to receive(:add_snapshot)
            expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
          end

          describe "payload" do
            let(:payload) do
              probe_manager.add_probe(probe)
              payload = nil
              expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
                payload = payload_
              end
              expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
              component.probe_notifier_worker.flush
              expect(payload).to be_a(Hash)
              payload
            end

            let(:snapshot) do
              payload.fetch(:debugger).fetch(:snapshot)
            end

            it "does not have captures" do
              expect(diagnostics_transport).to receive(:send_diagnostics)
              # add_snapshot expectation replaces assertion on send_input
              expect(snapshot.fetch(:captures)).to eq({})
            end

            let(:stack) do
              snapshot.fetch(:stack)
            end

            let(:top_stack_frame) do
              stack.first
            end

            it "has instrumented location as top stack frame" do
              expect(diagnostics_transport).to receive(:send_diagnostics)
              # add_snapshot expectation replaces assertion on send_input
              expect(File.basename(top_stack_frame.fetch(:fileName))).to eq "instrumentation_integration_test_class.rb"
            end
          end
        end

        include_examples "simple log probe"

        context "with capture expression referencing a local variable" do
          let(:probe) do
            Datadog::DI::ProbeBuilder.build_from_remote_config(JSON.parse(probe_spec.to_json), logger: logger)
          end

          let(:probe_spec) do
            {
              id: "1234",
              type: "LOG_PROBE",
              where: {sourceFile: "instrumentation_integration_test_class.rb", lines: [40]},
              captureExpressions: [
                {name: "a", expr: {dsl: "a", json: {ref: "a"}}},
              ],
            }
          end

          it "emits captureExpressions on the snapshot line block" do
            expect(diagnostics_transport).to receive(:send_diagnostics)
            probe_manager.add_probe(probe)
            payload = nil
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
              payload = payload_
            end

            expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
            component.probe_notifier_worker.flush

            captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
            lines = captures.fetch(:lines)
            expect(lines.keys).to eq([40])
            expect(lines[40].fetch(:captureExpressions)).to eq(
              "a" => {type: "Integer", value: "21"},
            )
          end
        end

        context "target line is the end line of a method" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 42,
              capture_snapshot: false)
          end

          include_examples "simple log probe"
        end

        context "target line is the end line of a block" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 53,
              capture_snapshot: false)
          end

          it "invokes probe" do
            expect(diagnostics_transport).to receive(:send_diagnostics)
            expect(input_transport).to receive(:send_input)
            probe_manager.add_probe(probe)
            component.probe_notifier_worker.flush
            expect(probe_manager.probe_repository.installed_probes.length).to eq 1
            expect(component.probe_notifier_worker).to receive(:add_snapshot).once.and_call_original
            expect(InstrumentationIntegrationTestClass.new.test_method_with_block).to eq([1])
            component.probe_notifier_worker.flush
          end

          describe "payload" do
            let(:payload) do
              probe_manager.add_probe(probe)
              payload = nil
              expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
                payload = payload_
              end
              expect(InstrumentationIntegrationTestClass.new.test_method_with_block).to eq([1])
              component.probe_notifier_worker.flush
              expect(payload).to be_a(Hash)
              payload
            end

            let(:snapshot) do
              payload.fetch(:debugger).fetch(:snapshot)
            end

            it "does not have captures" do
              expect(diagnostics_transport).to receive(:send_diagnostics)
              # add_snapshot expectation replaces assertion on send_input
              expect(snapshot.fetch(:captures)).to eq({})
            end

            let(:stack) do
              snapshot.fetch(:stack)
            end

            let(:top_stack_frame) do
              stack.first
            end

            it "has instrumented location as top stack frame" do
              expect(diagnostics_transport).to receive(:send_diagnostics)
              # add_snapshot expectation replaces assertion on send_input
              expect(File.basename(top_stack_frame.fetch(:fileName))).to eq "instrumentation_integration_test_class.rb"
            end
          end
        end

        shared_examples "installs but does not invoke probe" do
          it "installs but does not invoke probe" do
            expect(diagnostics_transport).to receive(:send_diagnostics)
            expect(input_transport).not_to receive(:send_input)
            probe_manager.add_probe(probe)
            component.probe_notifier_worker.flush
            expect(probe_manager.probe_repository.installed_probes.length).to eq 1
            expect(component.probe_notifier_worker).not_to receive(:add_snapshot)
            call_target
            component.probe_notifier_worker.flush
          end
        end

        context "target line is else of a conditional" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 64,
              capture_snapshot: false)
          end

          let(:call_target) do
            expect(InstrumentationIntegrationTestClass.new.test_method_with_conditional).to eq(1)
          end

          include_examples "installs but does not invoke probe"
        end

        context "target line is end of a conditional" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 66,
              capture_snapshot: false)
          end

          let(:call_target) do
            expect(InstrumentationIntegrationTestClass.new.test_method_with_conditional).to eq(1)
          end

          include_examples "installs but does not invoke probe"
        end

        context "target line contains a comment (no executable code)" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 70,
              capture_snapshot: false)
          end

          # We currently are not told that the line is not executable.
          it "installs probe" do
            expect(probe_manager.add_probe(probe)).to be true
            expect(probe_manager.probe_repository.installed_probes.length).to eq 1
          end
        end

        context "target line is in a loaded file that is not in code tracker" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 53,
              capture_snapshot: false)
          end

          before do
            Object.send(:remove_const, :InstrumentationIntegrationTestClass) rescue nil
            # Files loaded via 'load' do not get added to $LOADED_FEATURES,
            # use 'require'.
            # Note that the other tests use 'load' because they want the
            # code to always be loaded.
            require_relative "instrumentation_integration_test_class"
            expect($LOADED_FEATURES.detect do |path|
              File.basename(path) == "instrumentation_integration_test_class.rb"
            end).to be_truthy
            component.code_tracker.clear

            # We want the probe status to be reported, therefore need to
            # disable exception propagation.
            settings.dynamic_instrumentation.internal.propagate_all_exceptions = false
          end

          it "does not install the probe" do
            expect_lazy_log(probe_manager.logger, :debug, /no surviving iseqs|no per-method iseqs/)
            expect do
              probe_manager.add_probe(probe)
            end.to raise_error(Datadog::DI::Error::DITargetNotInRegistry, /no surviving iseqs|no per-method iseqs/)
            expect(probe_manager.probe_repository.installed_probes.length).to eq 0
          end
        end
      end

      context "enriched probe" do
        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            file: "instrumentation_integration_test_class.rb", line_no: 40,
            capture_snapshot: true)
        end

        let(:expected_captures) do
          {lines: {40 => {
            locals: {
              a: {type: "Integer", value: "21"},
              password: {type: "String", notCapturedReason: "redactedIdent"},
              redacted: {type: "Hash", entries: [
                [{type: "Symbol", value: "b"}, {type: "Integer", value: "33"}],
                [{type: "Symbol", value: "session"}, {type: "String", notCapturedReason: "redactedIdent"}],
              ]},
            },
            arguments: {
              self: {
                type: "InstrumentationIntegrationTestClass",
                fields: {
                  "@ivar": {type: "Integer", value: "51"},
                },
              },
            },
          }}}
        end

        before do
          Object.send(:remove_const, :InstrumentationIntegrationTestClass) rescue nil
          load File.join(File.dirname(__FILE__), "instrumentation_integration_test_class.rb")
        end

        it "invokes probe" do
          expect(diagnostics_transport).to receive(:send_diagnostics)
          expect(input_transport).to receive(:send_input)
          probe_manager.add_probe(probe)
          expect(component.probe_notifier_worker).to receive(:add_snapshot).once.and_call_original
          expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
          component.probe_notifier_worker.flush
        end

        shared_examples "assembles expected notification payload" do
          it "assembles expected notification payload" do
            expect(diagnostics_transport).to receive(:send_diagnostics)
            # add_snapshot expectation replaces assertion on send_input
            probe_manager.add_probe(probe)
            payload = nil
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
              payload = payload_
            end
            expect(InstrumentationIntegrationTestClass.new.public_send(test_method_name)).to eq(42)
            component.probe_notifier_worker.flush

            expect(payload).to be_a(Hash)
            captures = payload.fetch(:debugger).fetch(:snapshot).fetch(:captures)
            expect(captures).to eq(expected_captures)
          end
        end

        let(:test_method_name) { :test_method }

        include_examples "assembles expected notification payload"

        context "when there are instance variables but no local variables" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 27,
              capture_snapshot: true)
          end

          let(:expected_captures) do
            {lines: {27 => {
              # Reports instance variables but no locals
              locals: {},
              arguments: {
                self: {
                  type: "InstrumentationIntegrationTestClass",
                  fields: {
                    "@ivar": {type: "Integer", value: "51"},
                  },
                },
              },
            }}}
          end

          let(:test_method_name) { :method_with_no_locals }

          include_examples "assembles expected notification payload"
        end

        context "with probe-level maxCollectionSize override on line-probe locals" do
          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class.rb", line_no: 40,
              capture_snapshot: true,
              max_capture_collection_size: 1)
          end

          it "truncates the redacted hash local to the probe-level limit" do
            expect(diagnostics_transport).to receive(:send_diagnostics)
            probe_manager.add_probe(probe)
            payload = nil
            expect(component.probe_notifier_worker).to receive(:add_snapshot) do |payload_|
              payload = payload_
            end

            expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
            component.probe_notifier_worker.flush

            redacted_local = payload.fetch(:debugger).fetch(:snapshot)
              .fetch(:captures).fetch(:lines).fetch(40)
              .fetch(:locals).fetch(:redacted)
            expect(redacted_local).to include(
              type: "Hash", notCapturedReason: "collectionSize", size: 2,
            )
            expect(redacted_local.fetch(:entries).size).to eq(1)
          end
        end
      end

      context "when target file is not loaded initially and is loaded later" do
        context "when code tracking is available" do
          with_code_tracking

          let(:probe) do
            Datadog::DI::Probe.new(id: "1234", type: :log,
              file: "instrumentation_integration_test_class_2.rb", line_no: 10)
          end

          it "instruments file when it is loaded" do
            probe_manager.add_probe(probe)

            expect(probe_manager.probe_repository.pending_probes.length).to eq 1
            expect(probe_manager.probe_repository.installed_probes.length).to eq 0

            expect(component.probe_notification_builder).to receive(:build_installed).and_call_original
            expect(diagnostics_transport).to receive(:send_diagnostics)
            expect(input_transport).to receive(:send_input)

            require_relative "instrumentation_integration_test_class_2"

            expect(probe_manager.probe_repository.pending_probes.length).to eq 0
            expect(probe_manager.probe_repository.installed_probes.length).to eq 1

            expect(component.probe_notification_builder).to receive(:build_executed).and_call_original

            InstrumentationIntegrationTestClass2.new.test_method

            component.probe_notifier_worker.flush
          end
        end

        context "when code tracking is not available" do
          without_code_tracking

          context "untargeted trace points enabled" do
            let(:probe) do
              Datadog::DI::Probe.new(id: "1234", type: :log,
                file: "instrumentation_integration_test_class_3.rb", line_no: 10)
            end

            before do
              settings.dynamic_instrumentation.internal.untargeted_trace_points = true
            end

            after do
              settings.dynamic_instrumentation.internal.untargeted_trace_points = false
            end

            it "instruments file immediately" do
              expect(diagnostics_transport).to receive(:send_diagnostics)
              expect(input_transport).to receive(:send_input)

              probe_manager.add_probe(probe)

              expect(probe_manager.probe_repository.pending_probes.length).to eq 0
              expect(probe_manager.probe_repository.installed_probes.length).to eq 1

              # This require does not change instrumentation
              require_relative "instrumentation_integration_test_class_3"

              expect(probe_manager.probe_repository.pending_probes.length).to eq 0
              expect(probe_manager.probe_repository.installed_probes.length).to eq 1

              expect(component.probe_notification_builder).to receive(:build_executed).and_call_original

              InstrumentationIntegrationTestClass3.new.test_method

              component.probe_notifier_worker.flush
            end
          end

          context "untargeted trace points disabled" do
            let(:probe) do
              Datadog::DI::Probe.new(id: "1234", type: :log,
                file: "instrumentation_integration_test_class_4.rb", line_no: 20)
            end

            before do
              settings.dynamic_instrumentation.internal.untargeted_trace_points = false
            end

            it "does not instrument file when it is loaded" do
              probe_manager.add_probe(probe)

              expect(probe_manager.probe_repository.pending_probes.length).to eq 1
              expect(probe_manager.probe_repository.installed_probes.length).to eq 0

              require_relative "instrumentation_integration_test_class_4"

              expect(probe_manager.probe_repository.pending_probes.length).to eq 1
              expect(probe_manager.probe_repository.installed_probes.length).to eq 0

              expect(component.probe_notification_builder).not_to receive(:build_executed).and_call_original

              InstrumentationIntegrationTestClass4.new.test_method

              component.probe_notifier_worker.flush
            end
          end
        end
      end

      context "when target is invoked" do
        before do
          Object.send(:remove_const, :InstrumentationIntegrationTestClass) rescue nil
          load File.join(File.dirname(__FILE__), "instrumentation_integration_test_class.rb")
        end

        let(:probe) do
          Datadog::DI::Probe.new(id: "1234", type: :log,
            file: "instrumentation_integration_test_class.rb", line_no: 40,
            capture_snapshot: false)
        end

        it "notifies agent that probe is emitting" do
          expect(component.probe_notifier_worker).to receive(:add_status) do |status|
            expect(status).to match(expected_installed_payload)
          end
          expect(probe_manager.add_probe(probe)).to be true

          expect(component.probe_notifier_worker).to receive(:add_status) do |status|
            expect(status).to match(expected_emitting_payload)
          end
          allow(component.probe_notifier_worker).to receive(:add_snapshot)
          expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
          component.probe_notifier_worker.flush
        end

        context "when target is invoked multiple times" do
          it "notifies that probe is emitting only once at first invocation" do
            expect(component.probe_notifier_worker).to receive(:add_status) do |status|
              expect(status).to match(expected_installed_payload)
            end
            expect(probe_manager.add_probe(probe)).to be true

            expect(component.probe_notifier_worker).to receive(:add_status) do |status|
              expect(status).to match(expected_emitting_payload)
            end
            expect(component.probe_notifier_worker).to receive(:add_snapshot)
            expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
            component.probe_notifier_worker.flush

            expect(component.probe_notifier_worker).not_to receive(:add_status)
            expect(component.probe_notifier_worker).to receive(:add_snapshot)
            expect(InstrumentationIntegrationTestClass.new.test_method).to eq(42)
            component.probe_notifier_worker.flush
          end
        end
      end

      context "circuit breaker" do
        with_code_tracking

        before do
          # Set very low threshold to trigger circuit breaker
          settings.dynamic_instrumentation.internal.max_processing_time = 1e-8

          Object.send(:remove_const, :InstrumentationIntegrationTestClass) rescue nil
          load File.join(File.dirname(__FILE__), "instrumentation_integration_test_class.rb")
        end

        let(:probe) do
          Datadog::DI::Probe.new(
            id: "circuit-breaker-line-test",
            type: :log,
            file: "instrumentation_integration_test_class.rb",
            line_no: 63,
            capture_snapshot: true,
          )
        end

        let(:expected_disabled_payload) do
          {
            ddsource: "dd_debugger",
            debugger: {
              diagnostics: {
                parentId: nil,
                probeId: "circuit-breaker-line-test",
                probeVersion: 0,
                runtimeId: String,
                status: "ERROR",
                exception: {
                  type: "Error",
                  message: String,
                },
              },
            },
            message: /Probe circuit-breaker-line-test was disabled because it consumed .+ seconds of CPU time in DI processing/,
            service: "rspec",
            timestamp: Integer,
          }
        end

        it "disables probe after first execution and sends disabled status notification" do
          # Generate a deeply nested hash (10 keys per level, 5 levels deep)
          deep_hash = generate_deep_hash(10, 5)

          # Track all status notifications
          status_payloads = []
          allow(diagnostics_transport).to receive(:send_diagnostics) do |payloads|
            status_payloads.concat(payloads)
          end

          # Add probe
          probe_manager.add_probe(probe)

          # Expect snapshot on first execution
          expect(component.probe_notifier_worker).to receive(:add_snapshot).once.and_call_original

          # Execute the instrumented method with deep hash as param
          # Use the param so it's captured in the snapshot
          instance = InstrumentationIntegrationTestClass.new
          instance.instance_variable_set(:@deep_data, deep_hash)
          instance.test_method_with_conditional(false)
          component.probe_notifier_worker.flush

          # Verify probe was disabled
          expect(probe.enabled?).to be false

          # Verify we got INSTALLED, EMITTING, and ERROR (disabled) status notifications
          expect(status_payloads.length).to be >= 3

          installed_payload = status_payloads.find { |p| p.dig(:debugger, :diagnostics, :status) == "INSTALLED" }
          emitting_payload = status_payloads.find { |p| p.dig(:debugger, :diagnostics, :status) == "EMITTING" }
          disabled_payload = status_payloads.find { |p| p.dig(:debugger, :diagnostics, :status) == "ERROR" }

          expect(installed_payload).not_to be_nil
          expect(emitting_payload).not_to be_nil
          expect(disabled_payload).not_to be_nil

          # Verify disabled notification payload
          expect(disabled_payload).to match(expected_disabled_payload)

          # Execute again - should not generate another snapshot or disabled notification
          expect(component.probe_notifier_worker).not_to receive(:add_snapshot)

          initial_payload_count = status_payloads.length
          InstrumentationIntegrationTestClass.new.test_method_with_conditional(false)
          component.probe_notifier_worker.flush

          # No new status notifications should be sent
          expect(status_payloads.length).to eq(initial_payload_count)
        end
      end
    end
  end

  context "binary data in snapshots" do
    context "with binary data in parameters" do
      let(:probe) do
        Datadog::DI::Probe.new(
          id: "binary-test",
          type: :log,
          type_name: "InstrumentationSpecTestClass",
          method_name: "binary_data_param_method",
          capture_snapshot: true,
        )
      end

      let(:binary_string) { "\x80\x81\x82\xFF\xFE".b }

      it "successfully sends snapshot with binary data through transport" do
        expect(diagnostics_transport).to receive(:send_diagnostics)

        # Capture the snapshot that goes through transport
        captured_snapshot = nil
        json_encoded = nil

        allow(component.probe_notifier_worker).to receive(:add_snapshot).and_wrap_original do |m, *args, **kwargs|
          captured_snapshot = args[0]
          m.call(*args, **kwargs)
        end

        allow(input_transport).to receive(:send_input) do |snapshots, tags|
          # This mimics what the transport does - encode to JSON
          json_encoded = JSON.dump(snapshots)
        end

        probe_manager.add_probe(probe)

        # Execute the method with binary data
        result = InstrumentationSpecTestClass.new.binary_data_param_method(binary_string, "hello")
        expect(result).to eq(10) # 5 + 5

        # Wait for flush to complete
        component.probe_notifier_worker.flush

        # Verify the snapshot was captured
        expect(captured_snapshot).not_to be_nil

        # JSON encoding should now succeed with escaped binary data
        expect {
          JSON.dump(captured_snapshot)
        }.not_to raise_error

        # Transport should have successfully encoded it
        expect(json_encoded).to be_a(String)
        expect(json_encoded.encoding).to eq(Encoding::UTF_8)
      end

      it "escapes binary data in parameters" do
        expect(diagnostics_transport).to receive(:send_diagnostics)

        # Capture the snapshot before it gets to transport
        captured_snapshot = nil
        allow(component.probe_notifier_worker).to receive(:add_snapshot) do |snapshot|
          captured_snapshot = snapshot
        end

        probe_manager.add_probe(probe)

        # Execute the method
        InstrumentationSpecTestClass.new.binary_data_param_method(binary_string, "hello")

        # Wait for flush to complete
        component.probe_notifier_worker.flush

        # Verify snapshot was captured with binary data escaped
        expect(captured_snapshot).not_to be_nil
        expect(captured_snapshot.dig(:debugger, :snapshot, :captures)).to have_key(:entry)

        entry_capture = captured_snapshot.dig(:debugger, :snapshot, :captures, :entry)
        expect(entry_capture[:arguments]).to have_key(:arg1)

        # The binary string is escaped to b'...' format
        binary_param_value = entry_capture.dig(:arguments, :arg1, :value)
        expect(binary_param_value).to be_a(String)
        expect(binary_param_value).to eq("b'\\x80\\x81\\x82\\xff\\xfe'")
        expect(binary_param_value.encoding).to eq(Encoding::UTF_8)

        # JSON encoding the snapshot should now succeed
        expect {
          JSON.dump(captured_snapshot)
        }.not_to raise_error
      end
    end

    context "with binary return value" do
      let(:probe) do
        Datadog::DI::Probe.new(
          id: "binary-return-test",
          type: :log,
          type_name: "InstrumentationSpecTestClass",
          method_name: "binary_data_method",
          capture_snapshot: true,
        )
      end

      it "escapes binary return value" do
        expect(diagnostics_transport).to receive(:send_diagnostics)

        # Capture the snapshot before transport
        captured_snapshot = nil
        allow(component.probe_notifier_worker).to receive(:add_snapshot) do |snapshot|
          captured_snapshot = snapshot
        end

        probe_manager.add_probe(probe)

        # Execute the method that returns binary data
        result = InstrumentationSpecTestClass.new.binary_data_method
        expect(result.encoding).to eq(Encoding::BINARY)
        expect(result.length).to eq(300)
        expect(result.bytes.min).to eq(128)
        expect(result.bytes.max).to eq(255)

        # Wait for flush to complete
        component.probe_notifier_worker.flush

        # Verify snapshot captured the return value as escaped string
        expect(captured_snapshot).not_to be_nil
        return_capture = captured_snapshot.dig(:debugger, :snapshot, :captures, :return)
        expect(return_capture[:arguments]).to have_key(:@return)

        return_value = return_capture.dig(:arguments, :@return, :value)
        expect(return_value).to start_with("b'")
        expect(return_value.encoding).to eq(Encoding::UTF_8)
        expect(return_value).to include('\\x80') # First high byte

        # The 300-byte binary string exceeds max_capture_string_length (255)
        # Truncated to first 255 bytes, then escaped to 1023 chars (b' + 255*4 + ')
        expect(return_capture.dig(:arguments, :@return, :truncated)).to be true
        expect(return_capture.dig(:arguments, :@return, :size)).to eq(300) # Original byte count

        # JSON encoding should now succeed
        expect {
          JSON.dump(captured_snapshot)
        }.not_to raise_error
      end
    end
  end

  describe "guardrails emission through the full probe lifecycle" do
    before do
      allow(Datadog::DI).to receive(:current_component).and_return(component)
    end

    context "when the snapshot queue is full" do
      let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component).as_null_object }

      before do
        allow(settings.dynamic_instrumentation.internal).to receive(:snapshot_queue_capacity).and_return(0)
        # Quiesce the worker thread and keep it stopped, so the background
        # drain cannot race the enqueue assertions; the start stub keeps
        # add_snapshot's auto-restart inert.
        component.probe_notifier_worker.stop
        allow(component.probe_notifier_worker).to receive(:start)
      end

      let(:probe) do
        Datadog::DI::Probe.new(
          id: "queue-full-test",
          type: :log,
          type_name: "InstrumentationSpecTestClass",
          method_name: "test_method",
          capture_snapshot: true,
          # The default per-probe rate limit for capturing probes is one
          # snapshot per second; the test fires twice in quick succession.
          rate_limit: 5000,
        )
      end

      it "drops the overflowing snapshot and emits the canonical queueFull drop metric" do
        expect(telemetry).to receive(:inc).with("debugger", "events.dropped", 1,
          tags: {reason: "queueFull", event_type: "snapshot"})
        expect(input_transport).not_to receive(:send_input)

        probe_manager.add_probe(probe)

        InstrumentationSpecTestClass.new.test_method
        InstrumentationSpecTestClass.new.test_method

        # With capacity 0 the first snapshot is enqueued and the second
        # overflows the queue.
        expect(component.probe_notifier_worker.send(:snapshot_queue).length).to eq 1
        expect(probe.enabled?).to be true
      end
    end

    context "when a serialized snapshot exceeds the payload size limit" do
      let(:telemetry) { instance_double(Datadog::Core::Telemetry::Component).as_null_object }

      let(:input_requests) { [] }

      before do
        allow(Datadog::DI::Transport::HTTP).to receive(:input).and_call_original
        stub_const("Datadog::DI::Transport::Input::Transport::MAX_SERIALIZED_SNAPSHOT_SIZE", 2_000)
        settings.dynamic_instrumentation.max_capture_string_length = 10_000
      end

      let(:agent_settings) do
        instance_double(
          Datadog::Core::Configuration::AgentSettings,
          hostname: "localhost", port: http_server_port, timeout_seconds: 1, ssl: false,
        )
      end

      http_server do |http_server|
        http_server.mount_proc("/debugger/v2/input") do |req, res|
          expect(req.content_type).to eq("application/json")
          input_requests << req.body
        end
      end

      let(:probe) do
        Datadog::DI::Probe.new(
          id: "payload-too-large-test",
          type: :log,
          type_name: "InstrumentationSpecTestClass",
          method_name: "test_method",
          capture_snapshot: true,
        )
      end

      shared_examples "drops the snapshot at the transport and emits the payloadTooLarge metrics" do
        it "drops the snapshot, keeps the probe enabled and emits the canonical drop metrics" do
          expect(telemetry).to receive(:inc).with("debugger", "events.dropped", 1,
            tags: {reason: "payloadTooLarge", event_type: "snapshot"})
          expect(telemetry).to receive(:inc).with("debugger", "guardrails.queue.dropped_bytes",
            be > 2_000, tags: {reason: "payloadTooLarge", event_type: "snapshot"})

          probe_manager.add_probe(probe)

          InstrumentationSpecTestClass.new.test_method(captured_value)
          component.probe_notifier_worker.flush

          expect(input_requests).to be_empty
          expect(probe.enabled?).to be true
        end
      end

      context "with a single-byte snapshot over the byte limit" do
        let(:captured_value) { "A" * 3_000 }

        include_examples "drops the snapshot at the transport and emits the payloadTooLarge metrics"
      end

      context "with a multibyte snapshot within the character limit but over the byte limit" do
        let(:captured_value) { "あ" * 700 }

        include_examples "drops the snapshot at the transport and emits the payloadTooLarge metrics"
      end

      context "when pruning the captured argument fits the snapshot within the limit" do
        let(:payload_limit) { 40_000 }

        let(:settings) do
          super().tap do |settings|
            settings.agent.host = "localhost"
            settings.agent.port = http_server_port
            settings.agent.use_ssl = false
            settings.agent.timeout_seconds = 1
          end
        end

        let(:agent_settings) { Datadog::Core::Configuration::AgentSettingsResolver.call(settings, logger: nil) }

        before do
          stub_const("Datadog::DI::Transport::Input::Transport::MAX_SERIALIZED_SNAPSHOT_SIZE", payload_limit)
          settings.dynamic_instrumentation.max_capture_string_length = 50_000
        end

        it "sends the snapshot with the argument pruned and emits the payloadTooLarge capture.incomplete metric" do
          expect(telemetry).to receive(:inc).with("debugger", "capture.incomplete", 1,
            tags: {reason: "payloadTooLarge", event_type: "snapshot"})
          expect(telemetry).not_to receive(:inc).with("debugger", "events.dropped", any_args)

          probe_manager.add_probe(probe)

          InstrumentationSpecTestClass.new.test_method("A" * 50_000)
          component.probe_notifier_worker.flush

          expect(input_requests.size).to eq 1
          snapshots = JSON.parse(input_requests.first)
          expect(snapshots.size).to eq 1
          snapshot = snapshots.first
          expect(snapshot.dig("debugger", "snapshot", "captures", "entry", "arguments", "arg1")).to eq("pruned" => true)
          expect(snapshot.dig("debugger", "snapshot", "probe", "id")).to eq "payload-too-large-test"
          expect(JSON.dump(snapshot).bytesize).to be <= payload_limit
          expect(probe.enabled?).to be true
        end
      end
    end
  end
end

# rubocop:enable Style/RescueModifier

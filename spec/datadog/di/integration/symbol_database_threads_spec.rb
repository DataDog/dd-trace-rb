require "datadog/di/spec_helper"
require "datadog/di"
require "datadog/statsd"
require "datadog/symbol_database/component"
require "datadog/symbol_database/extractor"
require "datadog/symbol_database/logger"
require "datadog/symbol_database/scope"
require "datadog/symbol_database/scope_batcher"
require "datadog/symbol_database/uploader"
require "timeout"

class SymbolDatabaseThreadsSpecTestClass
  def probed_method
    nil
  end
end

RSpec.describe "Log probes on a method that the symbol database threads call" do
  di_test

  before(:all) do
    skip "Symbol database requires Ruby 2.7+" if RubyVersion.is?("< 2.7")
  end

  let(:diagnostics_transport) do
    double(Datadog::DI::Transport::Diagnostics::Transport)
  end

  let(:input_transport) do
    double(Datadog::DI::Transport::Input::Transport)
  end

  let(:sent_probe_ids) { [] }

  before do
    # No agent implements the debugger endpoints in CI, so all transport
    # requests are captured instead of reaching the network.
    allow(Datadog::DI::Transport::HTTP).to receive(:diagnostics).and_return(diagnostics_transport)
    allow(Datadog::DI::Transport::HTTP).to receive(:input).and_return(input_transport)
    allow(diagnostics_transport).to receive(:send_diagnostics)
    allow(input_transport).to receive(:send_input) do |batch, *_args|
      sent_probe_ids.concat(batch.map { |event| event.payload.dig(:debugger, :snapshot, :probe, :id) })
    end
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
      settings.symbol_database.enabled = true
    end
  end

  let(:agent_settings) do
    instance_double_agent_settings
  end

  let(:logger) { logger_allowing_debug }

  let(:symbol_database_logger) do
    Datadog::SymbolDatabase::Logger.new(settings, logger)
  end

  let(:component) do
    Datadog::DI::Component.build(settings, agent_settings, logger,
      telemetry: nil, statsd: instance_double(Datadog::Statsd)).tap do |component|
      if component.nil?
        raise "Component failed to create - unsuitable environment? Check log entries"
      end
      component.start!
    end
  end

  context "when the probed method is SymbolDatabaseThreadsSpecTestClass#probed_method" do
    let(:probe) do
      Datadog::DI::Probe.new(id: "symdb-thread-callee", type: :log,
        type_name: "SymbolDatabaseThreadsSpecTestClass", method_name: "probed_method",
        capture_snapshot: false)
    end

    before do
      component.probe_manager.add_probe(probe)
    end

    context "when the application thread calls the probed method" do
      it "sends a snapshot of the call" do
        SymbolDatabaseThreadsSpecTestClass.new.probed_method

        Timeout.timeout(5) { component.probe_notifier_worker.flush }

        expect(sent_probe_ids).to eq ["symdb-thread-callee"]
      end
    end

    context "when the scope batcher timer thread uploads scopes and the upload calls the probed method" do
      let(:uploader) { instance_double(Datadog::SymbolDatabase::Uploader) }

      let(:uploaded_batches) { Queue.new }

      let(:scope_batcher) do
        Datadog::SymbolDatabase::ScopeBatcher.new(uploader, logger: symbol_database_logger,
          on_upload: ->(scopes) { uploaded_batches << scopes })
      end

      before do
        stub_const("Datadog::SymbolDatabase::ScopeBatcher::INACTIVITY_TIMEOUT", 0)
        allow(uploader).to receive(:upload_scopes) { SymbolDatabaseThreadsSpecTestClass.new.probed_method }
      end

      after do
        scope_batcher.shutdown
      end

      it "sends no snapshot" do
        scope_batcher.add_scope(Datadog::SymbolDatabase::Scope.new(scope_type: "FILE", name: "uploaded_file.rb"))
        Timeout.timeout(5) { uploaded_batches.pop }

        Timeout.timeout(5) { component.probe_notifier_worker.flush }

        expect(sent_probe_ids).to be_empty
      end
    end

    context "when the symbol database scheduler thread extracts symbols and the extraction calls the probed method" do
      let(:extractor) { instance_double(Datadog::SymbolDatabase::Extractor) }

      let(:extractions) { Queue.new }

      let(:symbol_database) do
        Datadog::SymbolDatabase::Component.new(settings, agent_settings, symbol_database_logger)
      end

      before do
        stub_const("Datadog::SymbolDatabase::Component::EXTRACT_DEBOUNCE_INTERVAL", 0)
        allow(Datadog::SymbolDatabase::Extractor).to receive(:new).and_return(extractor)
        allow(Datadog::SymbolDatabase::Uploader).to receive(:new).and_return(instance_double(Datadog::SymbolDatabase::Uploader))
        allow(extractor).to receive(:extract_all) do
          SymbolDatabaseThreadsSpecTestClass.new.probed_method
          extractions << :extracted
        end
      end

      after do
        symbol_database.shutdown!
      end

      it "sends no snapshot" do
        symbol_database.start_upload
        Timeout.timeout(5) { extractions.pop }

        Timeout.timeout(5) { component.probe_notifier_worker.flush }

        expect(sent_probe_ids).to be_empty
      end
    end
  end

  context "when the probed method is Object#respond_to?" do
    let(:probe) do
      Datadog::DI::Probe.new(id: "symdb-thread-respond-to", type: :log,
        type_name: "Object", method_name: "respond_to?",
        capture_snapshot: false)
    end

    # Threads across the process call respond_to?, so the examples record
    # the thread of each snapshot. The probe callback calls add_snapshot
    # on the thread that called the probed method.
    let(:snapshot_thread_queue) { Queue.new }

    let(:snapshot_threads) do
      Array.new(snapshot_thread_queue.size) { snapshot_thread_queue.pop }
    end

    # rspec-mocks calls respond_to? while add_snapshot is being replaced,
    # and a probe callback at that point fails to find add_snapshot. The
    # stub is therefore installed before the probe.
    before do
      allow(component.probe_notifier_worker).to receive(:add_snapshot) { snapshot_thread_queue << Thread.current }
      component.probe_manager.add_probe(probe)
    end

    context "when a thread outside the DI re-entrancy guard calls respond_to?" do
      it "sends a snapshot from the thread" do
        calling_thread = Thread.new { Object.new.respond_to?(:to_s) }
        Timeout.timeout(5) { calling_thread.join }

        expect(snapshot_threads).to include(calling_thread)
      end
    end

    context "when the scope batcher starts its timer thread" do
      let(:uploader) { instance_double(Datadog::SymbolDatabase::Uploader) }

      let(:upload_threads) { Queue.new }

      let(:scope_batcher) do
        Datadog::SymbolDatabase::ScopeBatcher.new(uploader, logger: symbol_database_logger)
      end

      before do
        stub_const("Datadog::SymbolDatabase::ScopeBatcher::INACTIVITY_TIMEOUT", 0)
        allow(uploader).to receive(:upload_scopes) { upload_threads << Thread.current }
      end

      after do
        scope_batcher.shutdown
      end

      it "sends no snapshot from the timer thread" do
        scope_batcher.add_scope(Datadog::SymbolDatabase::Scope.new(scope_type: "FILE", name: "uploaded_file.rb"))
        timer_thread = Timeout.timeout(5) { upload_threads.pop }

        expect(snapshot_threads).not_to include(timer_thread)
      end
    end
  end
end

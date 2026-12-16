require "spec_helper"
require "datadog/profiling/spec_helper"

require "datadog/profiling/tasks/setup"

RSpec.describe Datadog::Profiling::Tasks::Setup do
  subject(:task) { described_class.new }

  describe "#run" do
    subject(:run) { task.run }

    before do
      described_class::ACTIVATE_EXTENSIONS_ONLY_ONCE.send(:reset_ran_once_state_for_tests)
    end

    it "activates the forking extension before setting up the at_fork hooks" do
      expect(Datadog::Core::Utils::AtForkMonkeyPatch).to receive(:apply!).ordered
      expect(Datadog::Core::Utils::AtForkMonkeyPatch).to receive(:at_fork_in_child).with(described_class, :restart_profiler).ordered

      run
    end

    it "only sets up the extensions and hooks once, even across different instances" do
      expect(Datadog::Core::Utils::AtForkMonkeyPatch).to receive(:apply!).once
      expect(Datadog::Core::Utils::AtForkMonkeyPatch).to receive(:at_fork_in_child).once

      task.run
      task.run
      described_class.new.run
      described_class.new.run
    end
  end

  describe ".restart_profiler" do
    it "restarts the profiler" do
      expect(Datadog::Profiling).to receive(:start_if_enabled)

      described_class.send(:restart_profiler)
    end

    context "when there is an issue starting the profiler" do
      before do
        expect(Datadog::Profiling).to receive(:start_if_enabled).and_raise("Dummy exception")
        allow(Datadog.logger).to receive(:warn) # Silence logging during tests
      end

      it "does not raise any error" do
        described_class.send(:restart_profiler)
      end

      it "logs an exception" do
        expect(Datadog.logger).to receive(:warn) do |&message|
          expect(message.call).to include("Dummy exception")
        end

        described_class.send(:restart_profiler)
      end
    end
  end
end

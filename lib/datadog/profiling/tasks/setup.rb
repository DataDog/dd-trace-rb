# frozen_string_literal: true

require_relative "../../core/utils/only_once"
require_relative "../../core/utils/at_fork_monkey_patch"

module Datadog
  module Profiling
    module Tasks
      # Takes care of restarting the profiler when the process forks
      class Setup
        ACTIVATE_EXTENSIONS_ONLY_ONCE = Core::Utils::OnlyOnce.new

        def run
          ACTIVATE_EXTENSIONS_ONLY_ONCE.run do
            Datadog::Core::Utils::AtForkMonkeyPatch.apply!
            Core::Utils::AtForkMonkeyPatch.at_fork_in_child(Setup, :restart_profiler)
          rescue StandardError, ScriptError => e
            Datadog.logger.warn do
              "Profiler extensions unavailable. Cause: #{e.class}: #{e.message} " \
              "Location: #{Array(e.backtrace).first}"
            end
            Datadog::Core::Telemetry::Logger.report(e, description: "Profiler extensions unavailable")
          end
        end

        def self.restart_profiler
          Profiling.start_if_enabled
        rescue => e
          Datadog.logger.warn do
            "Error during post-fork hooks. Cause: #{e.class}: #{e.message} " \
              "Location: #{Array(e.backtrace).first}"
          end
          Datadog::Core::Telemetry::Logger.report(e, description: "Error during post-fork hooks")
        end
        private_class_method :restart_profiler
      end
    end
  end
end

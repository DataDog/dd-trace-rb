# frozen_string_literal: true

# Forces the interleaving behind the flaky example "stops the processor,
# flushes it and releases its thread when remote config disables it".
# The first iteration of the processor worker thread calls #flush after the
# example installs its ordered expectations and before the disable calls
# #stop. The delays apply only while that example runs.

require "datadog/data_streams/processor"
require "datadog/core/configuration/components"

module RemoteConfigFlakeReproducer
  TARGET_EXAMPLE = "stops the processor, flushes it and releases its thread when remote config disables it"

  def self.target_example_running?
    RSpec.current_example&.description == TARGET_EXAMPLE
  end

  # Marks the processors built while the target example runs.
  module ProcessorTargeting
    def initialize(**kwargs)
      @reproducer_target = RemoteConfigFlakeReproducer.target_example_running?
      super
    end

    # rspec-mocks formats the out-of-order error with #inspect on the worker
    # thread. The delay lets the example thread call Polling#stop and
    # Thread#join meanwhile, as in the CI failure.
    def inspect
      sleep 0.5 if @reproducer_target
      super
    end
  end

  # The example thread calls Processor#stop after the delayed first flush.
  module DelayedStop
    def stop_retired_data_streams(processor)
      sleep 0.6 if RemoteConfigFlakeReproducer.target_example_running?
      super
    end
  end
end

Datadog::DataStreams::Processor.prepend(RemoteConfigFlakeReproducer::ProcessorTargeting)
Datadog::Core::Configuration::Components.prepend(RemoteConfigFlakeReproducer::DelayedStop)

Datadog::DataStreams::Processor.class_eval do
  # The worker loop calls Processor#perform through super from a prepended
  # module, so only a redefinition delays it. Same body as the original.
  remove_method :perform

  def perform
    if @reproducer_target && !@reproducer_first_iteration_delayed
      @reproducer_first_iteration_delayed = true
      sleep 0.3
    end
    flush
    true
  end
end

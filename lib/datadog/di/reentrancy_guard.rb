# frozen_string_literal: true

module Datadog
  module DI
    # Runs the block with the DI re-entrancy guard entered on the calling
    # fiber, so that method and line probes call the original method
    # without probe processing for every call that the block makes. Tracer
    # code runs inside the guard so that customer probes on the Ruby
    # methods it calls report only the application's calls.
    #
    # The prior guard state is restored after the block, so a caller that
    # is already inside the guard, such as probe post-processing, is still
    # inside it when the block returns.
    #
    # The libdatadog_api extension defines DI.enter_probe and can fail to
    # load. DI installs no probes without the extension, so the block then
    # runs without the guard. The extension loads after this file on the
    # datadog/core require path, which is why each call checks for it.
    #
    # @return [Object] the block's value
    def self.with_reentrancy_guard
      return yield unless respond_to?(:enter_probe)

      was_in_probe = in_probe?
      enter_probe unless was_in_probe
      begin
        yield
      ensure
        leave_probe unless was_in_probe
      end
    end
  end
end

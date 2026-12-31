# frozen_string_literal: true

module Datadog
  module DI
    class MethodHook < Module
      # A method probe at its position in the sequence of a method hook,
      # linked to the probe that runs inside it.
      #
      # Entries are immutable: a method hook replaces the whole list when
      # a probe is added or removed, so a call that is running keeps the
      # list it started with.
      #
      # @api private
      class Entry
        # @param probe [Probe] the method probe
        # @param responder [Object] the callback target of the probe
        # @param method_location [Array(String, Integer), nil] source location of the probed method, or nil
        #   for virtual and lazily defined methods
        # @param next_entry [Entry, nil] the entry that runs inside this entry, or nil for the last entry
        def initialize(probe, responder, method_location, next_entry)
          @probe = probe
          @responder = responder
          @method_location = method_location
          @next_entry = next_entry
          freeze
        end

        # The method probe of the entry.
        # @return [Probe]
        attr_reader :probe

        # The callback target of the probe.
        # @return [Object]
        attr_reader :responder

        # The source location of the probed method, read when the probe was
        # installed, or nil for virtual and lazily defined methods.
        # @return [Array(String, Integer), nil]
        attr_reader :method_location

        # The entry that runs inside this entry, or nil when this entry
        # runs the original method.
        # @return [Entry, nil]
        attr_reader :next_entry
      end
    end
  end
end

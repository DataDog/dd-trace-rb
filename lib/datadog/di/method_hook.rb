# frozen_string_literal: true

require_relative "../ruby_version"
require_relative "method_hook/entry"
require_relative "method_hook/timing"

module Datadog
  module DI
    # The instrumentation of a probed method: the module that Instrumenter
    # prepends to the method's class, whose wrapper method runs the method
    # probes of the method in sequence.
    #
    # The span probes of the method take the first positions, in
    # installation order, and the other method probes follow in
    # installation order, whatever their type. The probe at the first
    # position runs outermost, and the probe at the last position runs the
    # original method. This is the order of the Python tracer; the Java
    # tracer runs log probes outside metric probes, and the .NET tracer
    # runs the exit processing of the probes in installation order.
    #
    # Instrumenter calls #add and #remove under its lock. The wrapper method
    # reads #first_entry without the lock: entries are immutable, and #add
    # and #remove replace the whole list.
    #
    # @api private
    class MethodHook < Module
      # Path of the file that defines the wrapper method, whose frames are
      # in the stack of every call of a hooked method.
      # @return [String]
      WRAPPER_PATH = __FILE__

      # @param target_class [Module] the class whose method the hook instruments
      # @param method_name [String] the name of the instrumented method
      # @param instrumenter [Instrumenter] the instrumenter that runs the probes of the hook
      def initialize(target_class, method_name, instrumenter)
        super()
        @target_class = target_class
        @method_name = method_name
        @instrumenter = instrumenter
        @first_entry = nil
      end

      # The class whose method the hook instruments.
      # @return [Module]
      attr_reader :target_class

      # The name of the instrumented method.
      # @return [String]
      attr_reader :method_name

      # The instrumenter that runs the probes of the hook.
      # @return [Instrumenter]
      attr_reader :instrumenter

      # The entry at the first position of the sequence, or nil when the
      # hook has no probes.
      # @return [Entry, nil]
      attr_reader :first_entry

      # Returns the method that the wrapper method calls through super: the
      # method that the target class resolves past this hook, or nil when the
      # class does not define the method yet or provides it through
      # method_missing.
      #
      # @return [UnboundMethod, nil]
      def probed_method
        target_method = target_class.instance_method(method_name)
        target_method = target_method.super_method if target_method.owner.equal?(self)
        target_method
      rescue NameError
        nil
      end

      # Adds a probe at its position in the sequence, and defines the wrapper
      # method when the hook had no probes.
      #
      # @param probe [Probe] the method probe
      # @param responder [Object] the callback target of the probe
      # @param method_location [Array(String, Integer), nil] source location of the probed method, or nil
      # @return [Integer] the position of the probe, starting at 1 for the outermost probe
      def add(probe, responder, method_location)
        list = entries
        index = if probe.type == :span
          list.count { |entry| entry.probe.type == :span }
        else
          list.length
        end
        define_wrapper if list.empty?
        list.insert(index, Entry.new(probe, responder, method_location, nil))
        @first_entry = link(list)
        index + 1
      end

      # Removes a probe from the sequence, and removes the wrapper method
      # when no probes remain. The hook stays prepended to the target class,
      # because Ruby cannot remove a prepended module, and the next probe on
      # the method reuses it.
      #
      # @param probe [Probe] the method probe
      # @return [void]
      def remove(probe)
        list = entries
        return unless list.reject! { |entry| entry.probe.equal?(probe) }

        @first_entry = link(list)
        remove_method(method_name) if list.empty?
      end

      # Returns the number of probes in the sequence.
      #
      # @return [Integer]
      def probe_count
        entries.length
      end

      private

      # Returns the entries of the sequence in execution order.
      #
      # @return [Array<Entry>]
      def entries
        list = []
        # @type var entry: Entry?
        entry = first_entry
        while entry
          list << entry
          entry = entry.next_entry
        end
        list
      end

      # Builds the linked list of entries for +list+, in its order.
      #
      # @param list [Array<Entry>] the entries in execution order
      # @return [Entry, nil] the first entry, or nil for an empty list
      def link(list)
        # @type var linked: Entry?
        linked = nil
        list.reverse_each do |entry|
          linked = Entry.new(entry.probe, entry.responder, entry.method_location, linked)
        end
        linked
      end

      # Argument delegation follows docs/Delegation.md: on Ruby 3+
      # positional and keyword arguments are captured and forwarded
      # separately; on Ruby < 3 everything is captured into a single
      # splat that ruby2_keywords flags, which is the only way to forward
      # a trailing hash while preserving its positional-vs-keyword
      # identity. The pre-3 branch is what lets an empty trailing hash
      # (e.g. foo('x', {})) reach the original method intact.
      #
      # Re-entrancy guard: if we are already inside a DI method-probe
      # callback, skip DI processing and call the original method
      # directly. This prevents SystemStackError when a method probe is
      # set on a stdlib method that DI itself calls during method-probe
      # snapshot building (e.g., String#length, Hash#each). Line probes
      # do not enter the guard — they rely on Ruby's TracePoint, which
      # self-disables during its own callback. Nested invocations during
      # DI processing also bypass the rate limiter: they are not
      # user-observable probe firings, just internal calls that happen to
      # land on a probed method. Guard storage is fiber-local;
      # DI.in_probe?/enter_probe/leave_probe are implemented in C and
      # access it directly, bypassing Thread#[]/Thread#[]= method dispatch
      # so user probes on those cannot recurse.
      #
      # Before the guard is entered, the wrapper reads only attributes of
      # the hook and calls only Instrumenter, whose classes method probes
      # cannot target; a call of a core method there would run a customer
      # probe on that method for DI's own call.
      #
      # The original method is invoked via super. That super call lives
      # in a block passed to Instrumenter#run_method_probe_chain and
      # captures its binding from inside this define_method block — the
      # only place super resolves to the prepended-on class's method. The
      # chain invokes it with yield, which does not dispatch Proc#call, so a
      # user probe on Proc#call cannot intercept the trampoline, and no
      # Proc is allocated for the block.
      if RubyVersion.is?(">= 3")
        def define_wrapper
          # @type var hook: MethodHook
          hook = self
          instrumenter = self.instrumenter
          define_method(method_name) do |*args, **kwargs, &target_block|
            # steep:ignore FallbackAny below: Steep cannot narrow the
            # **kwargs parameter inside this define_method block, so it
            # falls back to untyped at the super and run_method_probe_chain sites.
            if DI.in_probe?
              return super(*args, **kwargs, &target_block) # steep:ignore FallbackAny
            end

            first_entry = hook.first_entry
            unless first_entry
              return super(*args, **kwargs, &target_block) # steep:ignore FallbackAny
            end

            instrumenter.run_method_probe_chain(
              first_entry, args, kwargs, target_block, # steep:ignore FallbackAny
              self,
            ) do
              super(*args, **kwargs, &target_block) # steep:ignore FallbackAny
            end
          end
        end
      else
        def define_wrapper
          # @type var hook: MethodHook
          hook = self
          instrumenter = self.instrumenter
          define_method(method_name) do |*args, &target_block|
            if DI.in_probe?
              return super(*args, &target_block)
            end

            first_entry = hook.first_entry
            unless first_entry
              return super(*args, &target_block)
            end

            # The super block replays the original *args (closed over here)
            # so the ruby2_keywords-flagged trailing hash keeps its
            # identity. run_method_probe_chain receives the
            # serialization-split arguments separately; forwarding does not
            # use them.
            pos_args, kwargs = instrumenter.kwargs_from_splat(args)
            instrumenter.run_method_probe_chain(
              first_entry, pos_args, kwargs, target_block,
              self,
            ) do
              super(*args, &target_block)
            end
          end
          ruby2_keywords(method_name) if respond_to?(:ruby2_keywords, true)
        end
      end
    end
  end
end

# frozen_string_literal: true

require_relative "../core/utils/sequence"
require_relative "context"

module Datadog
  module Tracing
    # DefaultContextProvider is a default context provider that retrieves
    # all contexts from the current fiber-local storage. It is suitable for
    # synchronous programming.
    #
    # @see https://ruby-doc.org/core-3.1.2/Thread.html#method-i-5B-5D Thread attributes are fiber-local
    class DefaultContextProvider
      # Initializes the default context provider with a fiber-bound context.
      def initialize(
        otel_thread_context: nil,
        local_context: FiberLocalContext.new(otel_thread_context: otel_thread_context)
      )
        @otel_thread_context = otel_thread_context
        @context = local_context
      end

      # Sets the current context.
      def context=(ctx)
        ctx.otel_thread_context = @otel_thread_context if ctx.respond_to?(:otel_thread_context=)

        if (otel_thread_context = @otel_thread_context)
          if (trace = ctx&.active_trace)
            otel_thread_context.update_from_trace_op(trace)
          else
            otel_thread_context.clear
          end
        end

        @context.local = ctx
      end

      def subscribe_to_trace_events!(events)
        @context.subscribe_to_trace_events!(events)
      end

      # Return the local context.
      def context(key = nil)
        current_context = key.nil? ? @context.local : @context.local(key)

        # Rebuild/reset context after a fork
        #
        # We don't want forked processes to copy and retransmit spans
        # that were generated from the parent process. Reset it such
        # that it acts like a distributed trace.
        current_context.after_fork! do
          # TODO: Only assign to `self.context` when working on the current thread (`key == nil`)
          current_context = self.context = current_context.fork_clone
        end

        current_context
      end
    end

    # FiberLocalContext can be used as a tracer global reference to create
    # a different {Datadog::Tracing::Context} for each fiber. This allows for the tracer
    # to create a serial execution graph regardless of any concurrent execution: each
    # concurrent execution path creates a new trace graph.
    #
    # @see https://ruby-doc.org/core-3.1.2/Thread.html#method-i-5B-5D Thread attributes are fiber-local
    class FiberLocalContext
      # To support multiple tracers simultaneously, each {Datadog::Tracing::FiberLocalContext}
      # instance has its own fiber-local variable.
      def initialize(otel_thread_context: nil)
        @otel_thread_context = otel_thread_context
        @key = :"datadog_context_#{FiberLocalContext.next_instance_id}"

        self.local = new_context
      end

      # Override the fiber-local context with a new context.
      def local=(ctx)
        Thread.current[@key] = ctx
      end

      # Return the fiber-local context.
      def local(storage = Thread.current)
        storage[@key] ||= new_context
      end

      def subscribe_to_trace_events!(_events)
      end

      # Ensure two instances of {FiberLocalContext} do not conflict.
      # We previously used {FiberLocalContext#object_id} to ensure uniqueness
      # but the VM is allowed to reuse `object_id`, allow for the possibility that
      # a new FiberLocalContext would be able to read an old FiberLocalContext's
      # value.
      UNIQUE_INSTANCE_MUTEX = Mutex.new
      UNIQUE_INSTANCE_GENERATOR = Datadog::Core::Utils::Sequence.new

      private_constant :UNIQUE_INSTANCE_MUTEX, :UNIQUE_INSTANCE_GENERATOR

      def self.next_instance_id
        UNIQUE_INSTANCE_MUTEX.synchronize { UNIQUE_INSTANCE_GENERATOR.next }
      end

      private

      def new_context
        Context.new(otel_thread_context: @otel_thread_context)
      end
    end

    # Like {FiberLocalContext}, but a Fiber's new trace continues from the trace that was active in the
    # Fiber that created it (e.g. an `Enumerator` or an `Async` task), as a separate trace chunk.
    # Threads do not inherit the active trace.
    #
    # Each Fiber keeps its current {Position} in Fiber storage, which Ruby copies into new Fibers.
    #
    # Requires `Fiber[]` (Ruby 3.2+).
    #
    # @see https://docs.ruby-lang.org/en/master/Fiber.html#class-Fiber-label-Fiber+Storage
    class FiberInheritedContext < FiberLocalContext
      # Where a Fiber's trace is. Frozen, so the copy a new Fiber gets keeps the position from when it was
      # created; it holds no {Context}, so Fibers do not retain their ancestors' contexts.
      Position = Struct.new(:thread, :trace, :span)

      def initialize(otel_thread_context: nil)
        @record_span_change = proc do |_span_op, trace_op|
          context = Thread.current[@key]
          record_position(context) if context && context.active_trace.equal?(trace_op)
        end

        super
      end

      def local=(ctx)
        Fiber[@key] = ctx && position(ctx)
        super
      end

      def local(storage = Thread.current)
        return storage[@key] ||= Context.new(otel_thread_context: @otel_thread_context) unless storage.equal?(Thread.current)

        super
      end

      def subscribe_to_trace_events!(events)
        events.span_before_start.subscribe(&@record_span_change)
        events.span_finished.subscribe(&@record_span_change)
      end

      # Called by the current Fiber's {Context} when its active trace changes.
      def record_position(context)
        Fiber[@key] = position(context) if Thread.current[@key].equal?(context)
      end

      private

      def new_context
        Context.new(otel_thread_context: @otel_thread_context, inherited_position: inherited_position, fiber_inheritance: self)
      end

      def position(context)
        trace = context.active_trace
        return context.inherited_position unless trace

        Position.new(Thread.current, trace, trace.active_span).freeze
      end

      def inherited_position
        position = Fiber[@key]
        return position if position.nil? || position.thread.equal?(Thread.current)

        # Ruby also copies Fiber storage into new Threads: drop the other Thread's trace instead of retaining it.
        Fiber[@key] = nil
      end
    end
  end
end

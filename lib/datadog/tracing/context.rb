# frozen_string_literal: true

require_relative "../core/utils/forking"

module Datadog
  module Tracing
    # {Datadog::Tracing::Context} is used to keep track of a the active trace for the current
    # execution flow. During each logical execution, the same {Datadog::Tracing::Context} is
    # used to represent a single logical trace, even if the trace is built
    # asynchronously.
    #
    # A single code execution may use multiple {Datadog::Tracing::Context} if part of the execution
    # must not be related to the current tracing. As example, a delayed job may
    # compose a standalone trace instead of being related to the same trace that
    # generates the job itself. On the other hand, if it's part of the same
    # {Datadog::Tracing::Context}, it will be related to the original trace.
    class Context
      include Core::Utils::Forking

      attr_reader \
        :active_trace,
        :inherited_position

      attr_writer \
        :otel_thread_context

      # @param inherited_position where the trace of the Fiber that created this context's Fiber was
      #   when it created it, see {FiberInheritedContext::Position}
      # @param fiber_inheritance the {FiberInheritedContext} to notify when the active trace changes
      def initialize(
        trace: nil,
        otel_thread_context: nil,
        inherited_position: nil,
        fiber_inheritance: nil
      )
        @otel_thread_context = otel_thread_context
        @inherited_position = inherited_position
        @fiber_inheritance = fiber_inheritance
        @active_trace = nil
        activate!(trace)
      end

      # Handles trace activation.
      #
      # Permits nil, allowing traces to be deactivated.
      #
      # If given a block, it will reset to the original
      # trace after the block completes.
      #
      # When restoring the original trace, if it is finished,
      # it will deactivate it. This prevents the context from
      # holding references to completed traces thereby releasing
      # its memory.
      def activate!(trace)
        if block_given?
          begin
            original_trace = @active_trace
            set_active_trace!(trace)
            yield
          ensure
            set_active_trace!(original_trace)
          end
        else
          set_active_trace!(trace)
        end
      end

      # Digest for a new trace in this context to continue from, see {#inherited_position}.
      def inherited_digest
        return unless (position = @inherited_position)

        digest = position.trace.to_digest
        return digest unless (span = position.span)

        digest.merge(
          span_id: span.id,
          span_name: span.name,
          span_resource: span.resource,
          span_service: span.service,
          span_type: span.type,
          span_remote: false,
        )
      end

      # Creates a copy of the context, when forked.
      def fork_clone
        forked_trace = @active_trace&.fork_clone

        self.class.new(
          trace: forked_trace,
          otel_thread_context: @otel_thread_context,
          inherited_position: @inherited_position,
          fiber_inheritance: @fiber_inheritance,
        )
      end

      private

      def set_active_trace!(trace)
        previous_trace = @active_trace

        # Don't retain finished traces
        @active_trace = (trace && !trace.finished?) ? trace : nil

        return @active_trace if previous_trace == @active_trace

        if @active_trace
          @otel_thread_context&.update_from_trace_op(@active_trace)
        elsif previous_trace
          @otel_thread_context&.clear
        end

        @fiber_inheritance&.record_position(self)

        @active_trace
      end
    end
  end
end

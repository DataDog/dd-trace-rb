require "spec_helper"

require "datadog/tracing/context_provider"
require "datadog/tracing/context"
require "datadog/tracing/otel_thread_context"

RSpec.describe Datadog::Tracing::DefaultContextProvider do
  let(:provider) { described_class.new }
  let(:local_context) { instance_double(Datadog::Tracing::FiberLocalContext) }
  let(:trace_context) { Datadog::Tracing::Context.new }

  describe "#context=" do
    subject(:set_context) { provider.context = ctx }

    let(:ctx) { double }

    before { expect(Datadog::Tracing::FiberLocalContext).to receive(:new).and_return(local_context) }

    it do
      expect(local_context).to receive(:local=).with(ctx)
      set_context
    end

    context "with an OTel thread context" do
      let(:provider) { described_class.new(otel_thread_context: otel_thread_context) }
      let(:otel_thread_context) { instance_double(Datadog::Tracing::OTelThreadContext) }

      before do
        allow(local_context).to receive(:local=)
        allow(otel_thread_context).to receive(:clear)
        allow(otel_thread_context).to receive(:update_from_trace_op)
      end

      context "when replacement context has no active trace" do
        let(:ctx) { instance_spy(Datadog::Tracing::Context, active_trace: nil) }

        it "passes the OTel thread context to the replacement context" do
          expect(ctx).to receive(:otel_thread_context=).with(otel_thread_context)

          set_context
        end

        it "clears the thread context record" do
          expect(otel_thread_context).to receive(:clear)

          set_context
        end
      end

      context "when replacement context has an active trace" do
        let(:active_trace) { Datadog::Tracing::TraceOperation.new }
        let(:ctx) { instance_spy(Datadog::Tracing::Context, active_trace: active_trace) }

        it "passes the OTel thread context" do
          expect(ctx).to receive(:otel_thread_context=).with(otel_thread_context)

          set_context
        end

        it "updates the thread context record" do
          expect(otel_thread_context).to receive(:update_from_trace_op).with(active_trace)

          set_context
        end
      end

      context "when replacement context is nil" do
        let(:ctx) { nil }

        it "clears the thread context record" do
          expect(otel_thread_context).to receive(:clear)

          set_context
        end
      end
    end

    context "without an OTel thread context" do
      let(:ctx) { Datadog::Tracing::Context.new(otel_thread_context: stale_otel_thread_context) }
      let(:stale_otel_thread_context) { instance_spy(Datadog::Tracing::OTelThreadContext) }

      it "clears the replacement context's OTel thread context" do
        allow(local_context).to receive(:local=)

        set_context
        ctx.activate!(double("trace", finished?: false))

        expect(stale_otel_thread_context).not_to have_received(:update_from_trace_op)
      end
    end
  end

  describe "#context" do
    subject(:context) { provider.context }

    before { expect(Datadog::Tracing::FiberLocalContext).to receive(:new).and_return(local_context) }

    context "when given no arguments" do
      it do
        expect(local_context)
          .to receive(:local)
          .and_return(trace_context)

        context
      end
    end

    context "when given a key" do
      subject(:context) { provider.context(key) }

      let(:key) { double("key") }

      it do
        expect(local_context)
          .to receive(:local)
          .with(key)
          .and_return(trace_context)

        context
      end
    end
  end

  context "when fork occurs" do
    before { skip "Fork not supported on current platform" unless Process.respond_to?(:fork) }

    it "clones the context and returns the clone" do
      # Initialize a context for the current process
      parent_context = provider.context
      expect(parent_context.forked?).to be false

      # Fork the process, clone context.
      expect_in_fork do
        expect(parent_context).to receive(:fork_clone).and_call_original
        child_context = provider.context

        # Check context changed
        expect(child_context).to_not be parent_context

        # Check context doesn't change again
        expect(provider.context).to be(child_context)
      end
    end
  end

  context "with multiple instances" do
    it "holds independent values for each instance" do
      provider1 = described_class.new
      provider2 = described_class.new

      ctx1 = provider1.context = Datadog::Tracing::Context.new
      expect(provider1.context).to be(ctx1)
      expect(provider2.context).to_not be(ctx1)

      ctx2 = provider2.context = Datadog::Tracing::Context.new
      expect(provider1.context).to be(ctx1)
      expect(provider2.context).to be(ctx2)
    end
  end
end

RSpec.describe Datadog::Tracing::FiberLocalContext do
  subject(:fiber_local_context) { described_class.new }

  describe "#initialize" do
    it "create one fiber-local variable" do
      expect { fiber_local_context }.to change { Thread.current.keys.size }.by(1)
    end
  end

  def fiber_contexts
    Thread.current.keys.select { |k| k.to_s.start_with?("datadog_context_") }
  end

  describe "#local" do
    subject(:local) { fiber_local_context.local }

    context "with a second FiberLocalContext" do
      let(:fiber_local_context2) { described_class.new }

      it "does not interfere with other FiberLocalContext" do
        local_context = fiber_local_context.local
        local_context2 = fiber_local_context2.local

        expect(local_context).to_not eq(local_context2)
        expect(fiber_local_context.local).to eq(local_context)
        expect(fiber_local_context2.local).to eq(local_context2)
      end
    end

    context "in another fiber" do
      it "create one fiber-local variable per fiber" do
        main_fiber_context = fiber_local_context.local
        other_fiber_context = nil

        Fiber.new do
          expect { other_fiber_context = fiber_local_context.local }
            .to change { fiber_contexts.size }.from(0).to(1)
        end.resume

        expect(other_fiber_context).to be_a Datadog::Tracing::Context
        expect(other_fiber_context).to_not eq(main_fiber_context)
      end
    end

    context "in another thread" do
      it "create one fiber-local variable per thread" do
        main_thread_context = fiber_local_context.local
        other_thread_context = nil

        Thread.new do
          expect { other_thread_context = fiber_local_context.local }
            .to change { fiber_contexts.size }.from(0).to(1)
        end.join

        expect(other_thread_context).to be_a Datadog::Tracing::Context
        expect(other_thread_context).to_not eq(main_thread_context)
      end
    end

    context "given a thread" do
      subject(:local) { fiber_local_context.local(thread) }

      let(:thread) { Thread.new {} }

      after { thread.join }

      it "retrieves the context for the provided thread" do
        is_expected.to be_a_kind_of(Datadog::Tracing::Context)
        expect(local).to_not be(fiber_local_context.local)
      end
    end
  end

  describe "#local=" do
    subject(:set_local) { fiber_local_context.local = context }

    let(:context) { double }

    before { fiber_local_context } # Force initialization

    it "overrides fiber-local variable" do
      expect { set_local }.to_not(change { fiber_contexts.size })

      expect(fiber_local_context.local).to eq(context)
    end
  end
end

RSpec.describe Datadog::Tracing::FiberInheritedContext do
  subject(:fiber_inherited_context) { described_class.new }

  before { skip "Requires Fiber storage (Ruby 3.2+)" unless Fiber.respond_to?(:[]) }

  let(:trace) { instance_double(Datadog::Tracing::TraceOperation, "trace", finished?: false, active_span: nil) }
  let(:other_trace) { instance_double(Datadog::Tracing::TraceOperation, "other trace", finished?: false, active_span: nil) }

  def inherited_trace
    Fiber.new { fiber_inherited_context.local.inherited_position&.trace }.resume
  end

  before { fiber_inherited_context.local.activate!(trace) }
  after { fiber_inherited_context.local = nil }

  describe "#local" do
    context "in another fiber" do
      it "creates a context that inherits the creating fiber's position" do
        main_fiber_context = fiber_inherited_context.local

        other_fiber_context = Fiber.new { fiber_inherited_context.local }.resume

        expect(other_fiber_context).to_not be(main_fiber_context)
        expect(other_fiber_context.active_trace).to be nil
        expect(other_fiber_context.inherited_position).to have_attributes(thread: Thread.current, trace: trace, span: nil)
      end

      it "inherits through fibers that never accessed the context" do
        expect(Fiber.new { inherited_trace }.resume).to be trace
      end

      it "keeps the position from when the fiber was created" do
        fiber = Fiber.new { fiber_inherited_context.local.inherited_position.trace }
        fiber_inherited_context.local.activate!(other_trace)

        expect(fiber.resume).to be trace
      end

      it "inherits nothing once the creating fiber's trace is deactivated" do
        fiber_inherited_context.local.activate!(nil)

        expect(inherited_trace).to be nil
      end
    end

    context "with an OTel thread context" do
      subject(:fiber_inherited_context) { described_class.new(otel_thread_context: otel_thread_context) }

      let(:otel_thread_context) { instance_spy(Datadog::Tracing::OTelThreadContext) }

      it "passes it to the context created in another fiber" do
        Fiber.new { fiber_inherited_context.local.activate!(other_trace) }.resume

        expect(otel_thread_context).to have_received(:update_from_trace_op).with(other_trace)
      end
    end

    context "in a fiber created with storage: nil" do
      it "creates a context without inheritance" do
        other_fiber_context = Fiber.new(storage: nil) { fiber_inherited_context.local }.resume

        expect(other_fiber_context.inherited_position).to be nil
      end
    end

    context "in another thread" do
      it "creates a context without inheritance, and drops the copied position" do
        other_thread_context, storage = Thread.new { [fiber_inherited_context.local, Fiber.current.storage] }.value

        expect(other_thread_context.inherited_position).to be nil
        expect(storage.values.grep(described_class::Position).map(&:trace)).to_not include(trace)
      end
    end
  end

  describe "#subscribe_to_trace_events!" do
    let(:events) { Datadog::Tracing::TraceOperation::Events.new }
    let(:span) { instance_double(Datadog::Tracing::SpanOperation) }

    before { fiber_inherited_context.subscribe_to_trace_events!(events) }

    it "records the active span of the fiber's trace when a span starts" do
      allow(trace).to receive(:active_span).and_return(span)
      events.span_before_start.publish(span, trace)

      expect(Fiber.new { fiber_inherited_context.local.inherited_position.span }.resume).to be span
    end

    it "ignores spans of a trace that is not active in the fiber" do
      allow(other_trace).to receive(:active_span).and_return(span)
      events.span_before_start.publish(span, other_trace)

      expect(Fiber.new { fiber_inherited_context.local.inherited_position.span }.resume).to be nil
    end
  end

  describe "#local=" do
    it "is inherited by fibers created afterwards" do
      new_context = Datadog::Tracing::Context.new(trace: other_trace)
      fiber_inherited_context.local = new_context

      expect(fiber_inherited_context.local).to be(new_context)
      expect(inherited_trace).to be other_trace
    end
  end
end

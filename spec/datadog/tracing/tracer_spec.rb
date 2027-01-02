require "spec_helper"

require "time"

require "datadog/core"
require "datadog/core/environment/identity"
require "datadog/core/environment/socket"

require "datadog/tracing"
require "datadog/tracing/context"
require "datadog/tracing/correlation"
require "datadog/tracing/flush"
require "datadog/tracing/sampling/ext"
require "datadog/tracing/span_operation"
require "datadog/tracing/trace_operation"
require "datadog/tracing/tracer"
require "datadog/tracing/transport/trace_formatter"
require "datadog/tracing/utils"
require "datadog/tracing/writer"

RSpec.describe Datadog::Tracing::Tracer do
  let(:writer) { FauxWriter.new }
  let(:tracer_options) { {} }

  subject(:tracer) { described_class.new(writer: writer, **tracer_options) }

  after { tracer.shutdown! }

  shared_context "OTel thread context enabled" do
    let(:otel_thread_context) { Datadog::Tracing::OTelThreadContext.send(:new) }
    let(:tracer_options) { super().merge(otel_thread_context: otel_thread_context) }

    before do
      allow(otel_thread_context).to receive(:set)
      allow(otel_thread_context).to receive(:clear)
    end
  end

  describe "::new" do
    context "given :trace_flush" do
      let(:tracer_options) { super().merge(trace_flush: trace_flush) }
      let(:trace_flush) { instance_double(Datadog::Tracing::Flush::Finished) }
      it { is_expected.to have_attributes(trace_flush: trace_flush) }
    end
  end

  describe "#tags" do
    subject(:tags) { tracer.tags }

    let(:env_tags) { {} }

    before { allow(Datadog.configuration).to receive(:tags).and_return(env_tags) }

    context "by default" do
      it { is_expected.to eq env_tags }
    end

    context "when equivalent String and Symbols are added" do
      shared_examples "equivalent tags" do
        it "retains the tag only as a String" do
          is_expected.to include("host")
          is_expected.to_not include(:host)
        end

        it "retains only the last value" do
          is_expected.to include("host" => "b")
        end
      end

      context "with #set_tags" do
        it_behaves_like "equivalent tags" do
          before do
            tracer.set_tags("host" => "a")
            tracer.set_tags(host: "b")
          end
        end

        it_behaves_like "equivalent tags" do
          before do
            tracer.set_tags(host: "a")
            tracer.set_tags("host" => "b")
          end
        end

        context "with multiple tags" do
          it "sets all tags" do
            tracer.set_tags(host: "h1", custom_tag: "my-tag")

            is_expected.to include("host" => "h1")
            is_expected.to include("custom_tag" => "my-tag")
          end
        end
      end
    end
  end

  describe "#trace" do
    let(:name) { "span.name" }
    let(:options) { {} }

    shared_examples "shared #trace behavior" do
      context "with options to be forwarded to the span" do
        context "service:" do
          let(:options) { {service: service} }
          let(:service) { "my-service" }

          it "sets the span service" do
            expect(span.service).to eq(service)
          end
        end

        context "resource:" do
          let(:options) { {resource: resource} }
          let(:resource) { "my-resource" }

          it "sets the span resource" do
            expect(span.resource).to eq(resource)
          end
        end

        context "span_type:" do
          let(:options) { {type: span_type} }
          let(:span_type) { "my-span_type" }

          it "sets the span resource" do
            expect(span.type).to eq(span_type)
          end
        end

        context "tags:" do
          let(:options) { {tags: tags} }
          let(:tags) { {tag_name => tag_value} }
          let(:tag_name) { "my" }
          let(:tag_value) { "tag" }

          it "sets the span tags" do
            expect(span.get_tag("my")).to eq("tag")
          end

          context "contains version and the span service name" do
            let(:tracer_options) do
              {default_service: "global-service", tags: {Datadog::Core::Environment::Ext::TAG_VERSION => "1.1.0"}}
            end
            let(:options) { {service: service} }

            context "is nil" do
              let(:service) { nil }

              it "sets version" do
                expect(tracer.default_service).to eq("global-service")
                expect(span.service).to eq("global-service")

                expect(tracer.tags).to include("version" => "1.1.0")
                expect(span.tags).to include("version" => "1.1.0")
              end
            end

            context "is equal to the default tracer service" do
              let(:service) { "global-service" }

              it "sets version" do
                expect(tracer.default_service).to eq("global-service")
                expect(span.service).to eq("global-service")

                expect(tracer.tags).to include("version" => "1.1.0")
                expect(span.tags).to include("version" => "1.1.0")
              end
            end

            context "is not equal to the default tracer service" do
              let(:service) { "local-service" }
              it "does not set version" do
                expect(tracer.default_service).to eq("global-service")
                expect(span.service).to eq("local-service")

                expect(tracer.tags).to include("version" => "1.1.0")
                expect(span.tags).not_to include("version" => "1.1.0")
              end
            end
          end

          context "and default tags are set on the tracer" do
            let(:tracer_options) { {tags: default_tags} }

            let(:default_tags) { {default_tag_name => default_tag_value} }
            let(:default_tag_name) { "default_tag" }
            let(:default_tag_value) { "default_value" }

            it "includes both :tags and default tags" do
              expect(span.get_tag(default_tag_name)).to eq(default_tag_value)
              expect(span.get_tag(tag_name)).to eq(tag_value)
            end

            context "which conflicts with :tags" do
              let(:tag_name) { default_tag_name }

              it "uses the tag from :tags" do
                expect(span.get_tag(tag_name)).to eq(tag_value)
              end
            end
          end
        end
      end
    end

    context "given a block" do
      subject(:trace) { tracer.trace(name, **options, &block) }

      let(:block) { proc { result } }
      let(:result) { double("result") }

      it_behaves_like "shared #trace behavior" do
        before { trace }

        context "start_time:" do
          let(:options) { {start_time: start_time} }
          let(:start_time) { Time.utc(2021, 8, 3) }

          it "is ignored" do
            expect(span.start_time).to_not eq(start_time)
          end
        end
      end

      context "when starting a span" do
        context "with OTel thread context enabled" do
          include_context "OTel thread context enabled"

          it "sets the OTel thread context" do
            tracer.trace(name) do |span, trace_op|
              expect(otel_thread_context).to have_received(:set).with(
                trace_id: trace_op.id,
                span_id: span.id,
                local_root_span_id: span.id,
              )
            end
          end

          it "clears the OTel thread context when the trace block finishes" do
            expect(otel_thread_context).to receive(:clear).ordered
            expect(otel_thread_context).to receive(:set).ordered
            expect(otel_thread_context).to receive(:clear).ordered

            tracer.trace(name) {}
          end
        end

        it "yields span provided block" do
          expect { |b| tracer.trace(name, &b) }.to yield_with_args(
            a_kind_of(Datadog::Tracing::SpanOperation),
            a_kind_of(Datadog::Tracing::TraceOperation),
          )
        end

        it "returns block result" do
          expect(trace).to eq(result)
        end

        it "sets the span name from the name argument" do
          trace
          expect(span.name).to eq(name)
        end

        context "with diagnostics debug enabled" do
          include_context "tracer logging"

          before do
            Datadog.configure do |c|
              c.diagnostics.debug = true
            end

            allow(writer).to receive(:write)
            allow(Datadog.logger).to receive(:debug)
          end

          it "records span flushing to logger" do
            trace
            expect(Datadog.logger).to have_lazy_debug_logged("Writing 1 span")
            expect(Datadog.logger).to have_lazy_debug_logged("Name: span.name")
          end
        end

        it "adds a runtime ID to the trace" do
          tracer.trace(name) do
            # Do something
          end

          expect(traces.first.runtime_id).to eq(Datadog::Core::Environment::Identity.id)
        end

        context "when #report_hostname" do
          context "is enabled" do
            before do
              allow(Datadog.configuration.tracing).to receive(:report_hostname).and_return(true)
            end

            it "adds a hostname to the trace" do
              tracer.trace(name) do |_span, trace|
                expect(trace.hostname).to eq(Datadog::Core::Environment::Socket.hostname)
              end
            end

            context "and DD_HOSTNAME is set" do
              before { allow(Datadog.configuration).to receive(:hostname).and_return("custom-host") }

              it "uses DD_HOSTNAME as the trace hostname" do
                tracer.trace(name) do |_span, trace|
                  expect(trace.hostname).to eq("custom-host")
                end
              end
            end
          end

          context "is disabled" do
            before { allow(Datadog.configuration.tracing).to receive(:report_hostname).and_return(false) }

            it "adds a hostname to the trace" do
              tracer.trace(name) do |_span, trace|
                expect(trace.hostname).to be nil
              end
            end
          end
        end

        it "adds profiling_enabled to the trace" do
          expect(Datadog::Profiling).to receive(:enabled?).and_return(true)

          tracer.trace(name) {}

          expect(traces.first.profiling_enabled).to be true
        end

        it "reads profiling_enabled only once, even when profiling is disabled" do
          expect(Datadog::Profiling).to receive(:enabled?).once.and_return(false)

          tracer.trace(name) {}
          tracer.trace(name) {}

          expect(traces.map(&:profiling_enabled)).to eq([false, false])
        end

        it "reads profiling_enabled again after reset_profiling_enabled" do
          allow(Datadog::Profiling).to receive(:enabled?).and_return(true, false)

          tracer.trace(name) {}
          tracer.reset_profiling_enabled
          tracer.trace(name) {}

          expect(traces.map(&:profiling_enabled)).to eq([true, false])
        end

        context "when profiler is not available" do
          before do
            expect(Datadog::Profiling).to receive(:respond_to?).with(:enabled?).and_return(false)
          end

          it "adds profiling_enabled as false to the trace" do
            tracer.trace(name) {}

            expect(traces.first.profiling_enabled).to be false
          end
        end
      end

      context "when nesting spans" do
        context "with OTel thread context enabled" do
          include_context "OTel thread context enabled"

          it "updates the OTel thread context as spans are activated and deactivated" do
            tracer.trace("parent") do |parent, trace_op|
              child = tracer.trace("child")

              expect(otel_thread_context).to have_received(:set).with(
                trace_id: trace_op.id,
                span_id: child.id,
                local_root_span_id: parent.id,
              ).once

              expect(otel_thread_context).to receive(:set).with(
                trace_id: trace_op.id,
                span_id: parent.id,
                local_root_span_id: parent.id,
              ).once

              child.finish
            end
          end
        end

        it "propagates parent span and uses default service name" do
          tracer.trace("parent", service: "service-parent") do
            tracer.trace("child1") { |s| s.set_tag("tag", "tag_1") }
            tracer.trace("child2", service: "service-child2") { |s| s.set_tag("tag", "tag_2") }
          end

          expect(spans).to have(3).items

          child1, child2, parent = spans # Spans are sorted alphabetically by operation name

          expect(parent).to be_root_span
          expect(parent.name).to eq("parent")
          expect(parent.service).to eq("service-parent")

          expect(child1.parent_id).to be(parent.id)
          expect(child1.name).to eq("child1")
          expect(child1.service).to eq(tracer.default_service)
          expect(child1.get_tag("tag")).to eq("tag_1")

          expect(child2.parent_id).to be(parent.id)
          expect(child2.name).to eq("child2")
          expect(child2.service).to eq("service-child2")
          expect(child2.get_tag("tag")).to eq("tag_2")
        end

        it "trace has a runtime ID and PID tags" do
          tracer.trace(name) do
            # Do nothing
          end

          expect(traces.first.runtime_id).to eq(Datadog::Core::Environment::Identity.id)
          expect(traces.first.process_id).to eq(Process.pid)
        end

        context "with spans that finish out of order" do
          context "within a trace" do
            subject!(:trace) do
              tracer.trace("grandparent") do
                child, grandchild = nil

                tracer.trace("parent") do
                  child = tracer.trace("child")
                  grandchild = tracer.trace("grandchild")
                end

                child.finish
                grandchild.finish

                tracer.trace("uncle") do
                  tracer.trace("nephew").finish
                end
              end
            end

            it "has correct relationships" do
              grandparent = spans.find { |s| s.name == "grandparent" }
              parent = spans.find { |s| s.name == "parent" }
              child = spans.find { |s| s.name == "child" }
              grandchild = spans.find { |s| s.name == "grandchild" }
              uncle = spans.find { |s| s.name == "uncle" }
              nephew = spans.find { |s| s.name == "nephew" }

              expect(spans.all? { |s| s.trace_id == grandparent.trace_id }).to be true

              expect(grandparent).to be_root_span
              expect(parent.parent_id).to be grandparent.id
              expect(child.parent_id).to be parent.id
              expect(grandchild.parent_id).to be child.id
              expect(uncle.parent_id).to be grandparent.id
              expect(nephew.parent_id).to be uncle.id
            end
          end

          context "across traces" do
            subject!(:trace) do
              child, grandchild = nil
              tracer.trace("grandparent") do
                tracer.trace("parent") do
                  child = tracer.trace("child")
                  grandchild = tracer.trace("grandchild")
                end
              end

              tracer.trace("great uncle") do
                tracer.trace("second cousin").finish
              end

              child.finish
              grandchild.finish
            end

            it "has correct relationships" do
              grandparent = spans.find { |s| s.name == "grandparent" }
              parent = spans.find { |s| s.name == "parent" }
              child = spans.find { |s| s.name == "child" }
              grandchild = spans.find { |s| s.name == "grandchild" }
              great_uncle = spans.find { |s| s.name == "great uncle" }
              second_cousin = spans.find { |s| s.name == "second cousin" }

              expect(
                [
                  grandparent,
                  parent,
                  child,
                  grandchild,
                ].all? { |s| s.trace_id == grandparent.trace_id },
              ).to be true
              expect(grandparent.parent_id).to eq(0)
              expect(parent.parent_id).to eq(grandparent.id)
              expect(child.parent_id).to eq(parent.id)
              expect(grandchild.parent_id).to eq(child.id)

              expect(
                [
                  great_uncle,
                  second_cousin,
                ].all? { |s| s.trace_id == great_uncle.trace_id },
              ).to be true
              expect(great_uncle.parent_id).to eq(0)
              expect(second_cousin.parent_id).to eq(great_uncle.id)

              # Should be separate traces (can't have two root spans for a trace)
              expect(grandparent.trace_id).to_not eq(great_uncle.trace_id)
            end
          end
        end

        context "with forking" do
          before { skip "Fork not supported on current platform" unless Process.respond_to?(:fork) }

          it "the trace has a runtime ID tag" do
            tracer.trace(name) do |_parent_span, trace|
              parent_process_id = Datadog::Core::Environment::Identity.id
              expect(trace.flush!.runtime_id).to eq(parent_process_id)

              tracer.trace(name) do |_child_span|
                expect_in_fork do
                  fork_process_id = Datadog::Core::Environment::Identity.id
                  expect(fork_process_id).to_not eq(parent_process_id)

                  tracer.trace(name) do |_fork_parent_span, fork_trace|
                    # Tag should be set on the fork's parent span, but not be the same as the parent process runtime ID
                    expect(fork_trace.flush!.runtime_id).to eq(fork_process_id)
                    expect(fork_trace.flush!.runtime_id).to_not eq(parent_process_id)
                  end
                end
              end
            end
          end
        end
      end

      context "when building a span fails" do
        before do
          allow(tracer).to receive(:start_trace).and_raise(error)
        end

        let(:error) { error_class.new }
        let(:error_class) { Class.new(StandardError) }

        it "still yields to the block and does not raise an error" do
          expect do
            expect do |b|
              tracer.trace(name, &b)
            end.to yield_with_args(
              a_kind_of(Datadog::Tracing::SpanOperation),
              a_kind_of(Datadog::Tracing::TraceOperation),
            )
          end.to_not raise_error
        end

        context "with fatal exception" do
          let(:fatal_error) { stub_const("FatalError", Class.new(Exception)) } # rubocop:disable Lint/InheritException

          before do
            # Raise error at first line of begin block
            allow(tracer).to receive(:start_trace).and_raise(fatal_error)
          end

          it "does not yield to block and reraises exception" do
            expect do |b|
              expect do
                tracer.trace(name, &b)
              end.to raise_error(fatal_error)
            end.to_not yield_control
          end
        end
      end

      context "when the block raises an error" do
        let(:block) { proc { raise error } }
        let(:error) { error_class.new("error message") }
        let(:error_class) { stub_const("TestError", Class.new(StandardError)) }

        it "sets span error status and information" do
          expect { trace }.to raise_error(error)

          expect(span).to have_error
          expect(span).to have_error_type("TestError")
          expect(span).to have_error_message("error message")
          expect(span).to have_error_stack(include("tracer_spec.rb"))
        end

        context "that is not a StandardError" do
          let(:error_class) { stub_const("CriticalError", Class.new(Exception)) } # rubocop:disable Lint/InheritException

          it "traces non-StandardError and re-raises it" do
            expect { trace }.to raise_error(error)

            expect(span).to have_error
            expect(span).to have_error_type("CriticalError")
            expect(span).to have_error_message("error message")
            expect(span).to have_error_stack(include("tracer_spec.rb"))
          end
        end

        context "and the on_error option" do
          context "is not provided" do
            it "propagates the error" do
              expect_any_instance_of(Datadog::Tracing::SpanOperation).to receive(:set_error)
                .with(error)
              expect { trace }.to raise_error(error)
            end
          end

          context "is a block" do
            it "yields to the error block and raises the error" do
              expect do
                expect do |b|
                  tracer.trace(name, on_error: b.to_proc, &block)
                end.to yield_with_args(
                  a_kind_of(Datadog::Tracing::SpanOperation),
                  error,
                )
              end.to raise_error(error)

              expect(span).to_not have_error
            end
          end

          context "is a block that raises its own error" do
            let(:error_raising_block) { proc { raise "I also raise an error." } }
            let(:log_spy) { spy(Datadog::Core::Logger) }

            before { allow(Datadog).to receive(:logger).and_return(log_spy) }

            it "fallbacks to default error handler and log a debug message" do
              allow(Datadog.logger).to receive(:debug)

              expect do
                tracer.trace(name, on_error: error_raising_block, &block)
              end.to raise_error(error)

              expect(Datadog.logger).to have_lazy_debug_logged("Custom on_error handler")
              expect(Datadog.logger).to have_lazy_debug_logged("span_operation.rb") # Proc declaration location
            end
          end

          context "is a block that is not a Proc" do
            let(:not_a_proc_block) { "not a proc" }

            it "fallbacks to default error handler and log a debug message" do
              expect do
                tracer.trace(name, on_error: not_a_proc_block, &block)
              end.to raise_error(error)
            end
          end
        end
      end

      context "for span sampling" do
        let(:tracer_options) { super().merge(span_sampler: span_sampler) }
        let(:span_sampler) { instance_double(Datadog::Tracing::Sampling::Span::Sampler) }
        let(:block) do
          proc do |span_op, trace_op|
            @span_op = span_op
            @trace_op = trace_op
          end
        end

        before do
          allow(span_sampler).to receive(:sample!)
        end

        it "invokes the span sampler with the current span and trace operation" do
          trace
          expect(span_sampler).to have_received(:sample!).with(@trace_op, @span_op.finish)
        end
      end
    end

    context "without a block" do
      subject(:trace) { tracer.trace(name, **options) }

      it_behaves_like "shared #trace behavior" do
        let(:span) { trace }

        context "start_time:" do
          let(:options) { {start_time: start_time} }
          let(:start_time) { Time.utc(2021, 8, 3) }

          it "sets the span start_time" do
            expect(span.start_time).to eq(start_time)
          end
        end
      end

      context "with OTel thread context enabled" do
        include_context "OTel thread context enabled"

        it "clears the OTel thread context when the manual span finishes" do
          expect(otel_thread_context).to receive(:clear).ordered
          expect(otel_thread_context).to receive(:set).ordered
          expect(otel_thread_context).to receive(:clear).ordered

          tracer.trace(name).finish
        end
      end

      context "with child finishing after parent" do
        it "allows child span to exceed parent's end time" do
          parent = tracer.trace("parent")
          child = tracer.trace("child")

          parent.finish
          sleep(0.001)
          child.finish

          expect(parent).to be_root_span
          expect(child.send(:parent)).to be(parent)
          expect(child.end_time).to be > parent.end_time
        end
      end

      context "for span sampling" do
        let(:tracer_options) { super().merge(span_sampler: span_sampler) }
        let(:span_sampler) { instance_double(Datadog::Tracing::Sampling::Span::Sampler) }

        before do
          allow(span_sampler).to receive(:sample!)
        end

        it "invokes the span sampler with the current span and trace operation" do
          span_op = trace
          trace_op = tracer.active_trace
          span = span_op.finish

          expect(span_sampler).to have_received(:sample!).with(trace_op, span)
        end
      end
    end
  end

  describe "#start_trace" do
    subject(:trace_op) { tracer.send(:start_trace) }

    let(:trace_events) { trace_op.send(:events) }
    let(:sampler) { double("sampler") }
    let(:tracer_options) { super().merge(sampler: sampler) }

    before do
      allow(sampler).to receive(:resource_sampling?).and_return(false)
    end

    describe "with resource sampling" do
      context "when the sampler does not use resource sampling" do
        it "does not subscribe resource sampling reconsideration callbacks" do
          expect(trace_events.trace_resource_change.subscriptions.length).to eq(0)
        end
      end

      context "when the sampler uses resource sampling" do
        before do
          allow(sampler).to receive(:resource_sampling?).and_return(true)
        end

        it "subscribes resource sampling reconsideration callbacks" do
          expect(trace_events.trace_resource_change.subscriptions.length).to eq(1)
        end
      end
    end
  end

  describe "#call_context" do
    subject(:call_context) { tracer.send(:call_context) }

    let(:context) { instance_double(Datadog::Tracing::Context) }

    context "given no arguments" do
      it "returns the currently active, default context" do
        expect(tracer.provider)
          .to receive(:context)
          .with(nil)
          .and_return(context)

        is_expected.to be context
      end
    end

    context "given a key" do
      subject(:call_context) { tracer.send(:call_context, key) }

      let(:key) { Thread.current }

      it "returns the context associated with the key" do
        expect(tracer.provider)
          .to receive(:context)
          .with(key)
          .and_return(context)

        is_expected.to be context
      end
    end
  end

  describe "#active_trace" do
    let(:trace) { instance_double(Datadog::Tracing::TraceOperation) }
    let(:call_context) { instance_double(Datadog::Tracing::Context, active_trace: trace) }

    before do
      expect(tracer)
        .to receive(:call_context)
        .with(key)
        .and_return(call_context)
    end

    context "given no arguments" do
      subject(:active_trace) { tracer.active_trace }
      let(:key) { nil }

      it "returns the currently active, default active span" do
        is_expected.to be(trace)
      end
    end

    context "given a key" do
      subject(:active_trace) { tracer.active_trace(key) }
      let(:key) { double("key") }

      it "returns the active span associated with the key" do
        is_expected.to be(trace)
      end
    end
  end

  describe "#active_span" do
    let(:span) { instance_double(Datadog::Tracing::SpanOperation) }
    let(:trace) { instance_double(Datadog::Tracing::TraceOperation, active_span: span) }
    let(:call_context) { instance_double(Datadog::Tracing::Context, active_trace: trace) }

    before do
      expect(tracer)
        .to receive(:call_context)
        .with(key)
        .and_return(call_context)
    end

    context "given no arguments" do
      subject(:active_span) { tracer.active_span }
      let(:key) { nil }

      it "returns the currently active, default active span" do
        is_expected.to be(span)
      end
    end

    context "given a key" do
      subject(:active_span) { tracer.active_span(key) }
      let(:key) { double("key") }

      it "returns the active span associated with the key" do
        is_expected.to be(span)
      end
    end
  end

  describe "#active_correlation" do
    subject(:active_correlation) { tracer.active_correlation }

    context "when a trace is active" do
      let(:span) { @span }

      around do |example|
        tracer.trace("test") do |span|
          @span = span
          example.run
        end
      end
      it "produces an Identifier with data" do
        is_expected.to be_a_kind_of(Datadog::Tracing::Correlation::Identifier)
        expect(active_correlation.trace_id)
          .to eq(format_for_correlation(span.trace_id))
        expect(active_correlation.span_id).to eq(span.id.to_s)
      end
    end

    context "when no trace is active" do
      it "produces an empty Identifier" do
        is_expected.to be_a_kind_of(Datadog::Tracing::Correlation::Identifier)
        expect(active_correlation.trace_id).to eq "0"
        expect(active_correlation.span_id).to eq "0"
      end
    end

    context "given a key" do
      subject(:active_correlation) { tracer.active_correlation(key) }

      let(:key) { Thread.current }
      let(:call_context) { instance_double(Datadog::Tracing::Context) }

      it "returns a correlation that matches that context" do
        expect(tracer)
          .to receive(:call_context)
          .with(key)
          .and_call_original

        is_expected.to be_a_kind_of(Datadog::Tracing::Correlation::Identifier)
      end
    end
  end

  describe "#continue_trace!" do
    subject(:continue_trace!) { tracer.continue_trace!(digest) }

    context "with OTel thread context enabled" do
      include_context "OTel thread context enabled"

      context "with a propagated parent" do
        let(:digest) { Datadog::Tracing::TraceDigest.new(trace_id: 1, span_id: 2) }

        it "sets the propagated parent when the trace is activated" do
          tracer.continue_trace!(digest) do
            expect(otel_thread_context).to have_received(:set).with(
              trace_id: digest.trace_id,
              span_id: digest.span_id,
              local_root_span_id: Datadog::Tracing::OTelThreadContext::UNKNOWN_LOCAL_ROOT_SPAN_ID,
            ).once
          end
        end

        it "restores the propagated parent after a local span finishes and clears it when the trace finishes" do
          tracer.continue_trace!(digest) do
            expect(otel_thread_context).to receive(:set).with(
              trace_id: digest.trace_id,
              span_id: digest.span_id,
              local_root_span_id: Datadog::Tracing::OTelThreadContext::UNKNOWN_LOCAL_ROOT_SPAN_ID,
            ).once

            tracer.trace("span") {}
          end

          expect(otel_thread_context).to have_received(:clear).once
        end
      end

      context "with a trace ID but no propagated parent" do
        let(:digest) { Datadog::Tracing::TraceDigest.new(trace_id: 1) }

        it "clears the context when the trace is activated" do
          expect(otel_thread_context).to receive(:clear)
          expect(otel_thread_context).not_to receive(:set)

          tracer.continue_trace!(digest)
        end
      end

      it "clears the context when called with nil" do
        expect(otel_thread_context).to receive(:clear)

        tracer.continue_trace!(nil)
      end
    end

    context "given nil" do
      let(:digest) { nil }

      before { continue_trace! }

      it "starts a new trace" do
        tracer.trace("operation") do |span, trace|
          expect(trace).to have_attributes(
            origin: nil,
            sampling_priority: nil,
          )

          expect(span).to have_attributes(
            parent_id: 0,
            id: a_kind_of(Integer),
            trace_id: a_kind_of(Integer),
          )
        end

        expect(tracer.active_trace).to be nil
      end

      context "and a block" do
        it do
          expect { |b| tracer.continue_trace!(digest, &b) }
            .to yield_control
        end

        it "restores the original active trace afterwards" do
          tracer.continue_trace!(digest)
          original_trace = tracer.active_trace
          expect(original_trace).to be_a_kind_of(Datadog::Tracing::TraceOperation)

          tracer.continue_trace!(digest) do
            expect(tracer.active_trace).to be_a_kind_of(Datadog::Tracing::TraceOperation)
            expect(tracer.active_trace).to_not be original_trace
          end

          expect(tracer.active_trace).to be original_trace
        end

        it "create a root span inside the block" do
          tracer.continue_trace!(digest) do
            tracer.trace("span-1") {}
          end

          expect(span).to be_root_span
        end

        it "create multiple root spans inside the block" do
          tracer.continue_trace!(digest) do
            tracer.trace("span-1") {}
            tracer.trace("span-2") {}
          end

          expect(spans).to have(2).items
          expect(spans).to all(be_root_span)
        end
      end
    end

    context "given empty TraceDigest" do
      let(:digest) { Datadog::Tracing::TraceDigest.new }

      before { continue_trace! }

      it "starts a new trace" do
        tracer.trace("operation") do |span, trace|
          expect(trace).to have_attributes(
            origin: nil,
            sampling_priority: nil,
          )

          expect(span).to have_attributes(
            parent_id: 0,
            id: a_kind_of(Integer),
            trace_id: a_kind_of(Integer),
          )
        end

        expect(tracer.active_trace).to be nil
      end

      context "and a block" do
        it do
          expect { |b| tracer.continue_trace!(digest, &b) }
            .to yield_control
        end

        it "restores the original active trace afterwards" do
          tracer.continue_trace!(digest)
          original_trace = tracer.active_trace
          expect(original_trace).to be_a_kind_of(Datadog::Tracing::TraceOperation)

          tracer.continue_trace!(digest) do
            expect(tracer.active_trace).to be_a_kind_of(Datadog::Tracing::TraceOperation)
            expect(tracer.active_trace).to_not be original_trace
          end

          expect(tracer.active_trace).to be original_trace
        end

        it "create a root span inside the block" do
          tracer.continue_trace!(digest) do
            tracer.trace("span-1") {}
          end

          expect(span).to be_root_span
        end

        it "create two root spans inside the block" do
          tracer.continue_trace!(digest) do
            tracer.trace("span-1") {}
            tracer.trace("span-2") {}
          end

          expect(spans).to have(2).items
          expect(spans).to all(be_root_span)
        end
      end
    end

    context "given a TraceDigest" do
      let(:digest) do
        Datadog::Tracing::TraceDigest.new(
          span_id: Datadog::Tracing::Utils.next_id,
          trace_distributed_tags: {"_dd.p.test" => "value"},
          trace_id: Datadog::Tracing::Utils.next_id,
          trace_origin: "synthetics",
          trace_sampling_priority: Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP,
          trace_state: "my-state",
          trace_state_unknown_fields: "any;field",
        )
      end

      before { continue_trace! }

      it "causes next #trace to continue the trace" do
        tracer.trace("operation") do |span, trace|
          expect(trace).to have_attributes(
            origin: digest.trace_origin,
            sampling_priority: digest.trace_sampling_priority,
            trace_state: an_object_having_attributes(
              unknown_vendors: "my-state",
              datadog: an_object_having_attributes(unknown_fields: "any;field"),
            ),
          )
          expect(digest.span_remote).to be true
          expect(trace.to_digest.span_remote).to be false

          expect(trace.send(:distributed_tags)).to eq("_dd.p.test" => "value")

          expect(span).to have_attributes(
            parent_id: digest.span_id,
            trace_id: digest.trace_id,
          )
        end

        expect(tracer.active_trace).to be nil
      end

      it "is consumed by the next trace and isn't reused" do
        tracer.trace("first") do |span, trace|
          # Should consume the continuation
        end

        expect(tracer.active_trace).to be nil

        tracer.trace("second") do |span, trace|
          expect(trace).to have_attributes(
            origin: nil,
            sampling_priority: nil,
          )

          expect(span.trace_id).to_not eq(digest.trace_id)
          expect(span.parent_id).to eq(0)
        end

        expect(tracer.active_trace).to be nil
      end

      context "and a block" do
        it do
          expect { |b| tracer.continue_trace!(digest, &b) }
            .to yield_control
        end

        it "restores the original active trace afterwards" do
          tracer.continue_trace!(digest)
          original_trace = tracer.active_trace
          expect(original_trace).to be_a_kind_of(Datadog::Tracing::TraceOperation)

          tracer.continue_trace!(digest) do
            expect(tracer.active_trace).to be_a_kind_of(Datadog::Tracing::TraceOperation)
            expect(tracer.active_trace).to_not be original_trace
          end

          expect(tracer.active_trace).to be original_trace
        end

        it "create a child span inside the block" do
          tracer.continue_trace!(digest) do
            tracer.trace("span-1") {}
          end

          expect(span.parent_id).to eq(digest.span_id)
        end

        it "create multiple child spans inside the block" do
          tracer.continue_trace!(digest) do
            tracer.trace("span-1") {}
            tracer.trace("span-2") {}
          end

          expect(spans).to have(2).items
          expect(spans.map(&:parent_id)).to all(eq(digest.span_id))
        end

        it "flushes finished spans and loses unfinished spans" do
          tracer.continue_trace!(digest) do
            tracer.trace("finished-span") {}
            tracer.trace("unfinished-span")
          end

          expect(spans).to have(1).item
          expect(span.name).to eq("finished-span")
        end

        it "flushes finished span when an error occurs in the block" do
          expect do
            tracer.continue_trace!(digest) do
              tracer.trace("finished-span") {}
              raise "test error"
            end
          end.to raise_error("test error")

          expect(spans).to have(1).item
          expect(span.name).to eq("finished-span")
          expect(span.parent_id).to eq(digest.span_id)
        end
      end
    end

    context "given a TraceOperation" do
      let(:digest) { Datadog::Tracing::TraceOperation.new }

      before { continue_trace! }

      context "starts a new trace" do
        context "and a block raising an error handling" do
          it "flushes trace and restore context" do
            original_trace = tracer.active_trace

            expect do
              tracer.continue_trace!(digest) do
                tracer.trace("span-1") {} # This span finishes
                raise StandardError, "test error"
              end
            end.to raise_error(StandardError, "test error")

            expect(spans).to have(1).item
            expect(span.name).to eq("span-1")
            expect(tracer.active_trace).to be original_trace
          end
        end

        context "and a block with flush conditions" do
          it "flushes trace only when finished_span_count > 0" do
            tracer.continue_trace!(digest) do
              tracer.trace("span-1") {} # This completes
            end

            expect(spans).to have(1).item
            expect(span.name).to eq("span-1")
          end

          it "does not flush trace when finished_span_count is 0" do
            tracer.continue_trace!(digest) do
              span_op = tracer.trace("span-1")
              span_op.start
              # Don't finish the span, so finished_span_count remains 0
            end

            # No spans should be flushed
            expect(spans).to be_empty
          end

          it "flushes multiple finished spans" do
            tracer.continue_trace!(digest) do
              tracer.trace("span-1") {}
              tracer.trace("span-2") {}
              span_op = tracer.trace("span-3")
              span_op.start # Start but don't finish this one
            end

            # Only the finished spans should be flushed
            expect(spans).to have(2).items
            expect(spans.map(&:name)).to contain_exactly("span-1", "span-2")
          end
        end
      end
    end
  end

  describe "#trace_completed" do
    subject(:trace_completed) { tracer.trace_completed }
    it { is_expected.to be_a_kind_of(described_class::TraceCompleted) }
  end

  describe "_dd.base_service tag" do
    let(:default_service) { "global-app" }
    let(:tracer_options) { {**super(), default_service: default_service} }

    def finish_span(service:)
      tracer.trace("op", service: service) {}
      spans.last
    end

    context "when span service differs from the default service" do
      it "sets _dd.base_service to the default service" do
        span = finish_span(service: "other-service")
        expect(span.get_tag("_dd.base_service")).to eq(default_service)
      end
    end

    context "when span service equals the default service" do
      it "does not set _dd.base_service" do
        span = finish_span(service: default_service)
        expect(span.get_tag("_dd.base_service")).to be_nil
      end
    end

    context "when span service inherits the default service (nil at trace time)" do
      it "does not set _dd.base_service" do
        tracer.trace("op") {}
        span = spans.last
        expect(span.get_tag("_dd.base_service")).to be_nil
      end
    end
  end

  describe "#default_service" do
    subject(:default_service) { tracer.default_service }

    context "when tracer is initialized with a default_service" do
      let(:tracer_options) { {**super(), default_service: default_service_value} }
      let(:default_service_value) { "test_default_service" }

      it { is_expected.to be default_service_value }
    end

    context "when no default_service is provided" do
      it "sets the default_service based on the current ruby process name" do
        is_expected.to include "rspec"
      end
    end
  end

  describe "#enabled" do
    subject(:enabled) { tracer.enabled }

    it "is enabled by default" do
      is_expected.to be(true)
    end
  end

  describe "#enabled=" do
    subject(:set_enabled) { tracer.enabled = enabled? }

    before { set_enabled }

    context "with the tracer enabled" do
      let(:enabled?) { true }

      it "generates traces" do
        tracer.trace("test") {}

        expect(spans).to have(1).item
      end
    end

    context "with the tracer disabled" do
      let(:enabled?) { false }

      it "does not generate traces" do
        tracer.trace("test") {}

        expect(spans).to be_empty
      end
    end
  end

  describe "#shutdown!" do
    subject(:shutdown!) { tracer.shutdown! }
    let(:writer) { instance_double(Datadog::Tracing::Writer) }

    context "when the tracer is enabled" do
      let(:tracer_options) { {enabled: true} }

      context "when writer is nil" do
        let(:writer) { nil }

        it do
          expect(writer).to_not receive(:stop)
          shutdown!
        end
      end

      context "when writer is not nil" do
        it do
          # Because test cleanup does #shutdown!
          expect(writer).to receive(:stop).at_least(:once)
          shutdown!
        end
      end
    end

    context "when the tracer is disabled" do
      let(:tracer_options) { {enabled: false} }

      it do
        expect(writer).to_not receive(:stop)
        shutdown!
      end

      context "with an OTel thread context" do
        let(:otel_thread_context) { instance_double(Datadog::Tracing::OTelThreadContext) }
        let(:tracer_options) { super().merge(otel_thread_context: otel_thread_context) }

        it "clears the OTel thread context" do
          allow(otel_thread_context).to receive(:clear)

          shutdown!

          expect(otel_thread_context).to have_received(:clear)
        end
      end
    end
  end

  describe "#after_fork" do
    subject(:after_fork) { tracer.after_fork }

    context "with OTel thread context" do
      include_context "OTel thread context enabled"

      it "dispatches after_fork to the OTel thread context" do
        expect(otel_thread_context).to receive(:after_fork).once

        after_fork
      end
    end

    context "without OTel thread context" do
      it { expect { after_fork }.to_not raise_error }
    end
  end

  describe "#baggage_tracing_interactions" do
    before { Datadog.configure {} }

    it "baggage set before active trace creates active trace" do
      Datadog::Tracing.baggage["key"] = "value"
      Datadog::Tracing.trace("operation") do |_span, trace|
        expect(trace.to_digest.baggage).to eq("key" => "value")
      end
    end

    it "baggage set after trace finish creates new traceoperation with baggage value" do
      Datadog::Tracing.trace("operation") do |_span, _trace|
        expect(Datadog::Tracing.baggage).to be_empty
      end
      Datadog::Tracing.baggage["key"] = "value"
      expect(Datadog::Tracing.active_trace.to_digest.baggage).to eq("key" => "value")
    end

    it "baggage value is overridden inside an active trace" do
      Datadog::Tracing.trace("operation") do |_span, trace|
        Datadog::Tracing.baggage["key"] = "value"
        expect(trace.to_digest.baggage).to eq("key" => "value")
      end
    end

    it "incoming headers overrides existing baggage" do
      Datadog::Tracing.baggage["key"] = "value"
      Datadog::Tracing.continue_trace!(Datadog::Tracing::TraceDigest.new(baggage: {"key1" => "value1"}))
      expect(Datadog::Tracing.active_trace.to_digest.baggage).to eq("key1" => "value1")
    end

    it "baggage continued from a digest can be updated" do
      Datadog::Tracing.continue_trace!(Datadog::Tracing::TraceDigest.new(baggage: {"key1" => "value1"}))
      Datadog::Tracing.baggage["key2"] = "value2"

      expect(Datadog::Tracing.active_trace.to_digest.baggage).to eq("key1" => "value1", "key2" => "value2")
    end

    it "sets a trace tag for the respective baggage key" do
      trace_digest = Datadog::Tracing::Contrib::HTTP.extract({"baggage" => "user.id=test-id"})

      Datadog::Tracing.trace("op", continue_from: trace_digest) do |_span, trace|
        expect(trace.get_tag("baggage.user.id")).to eq("test-id")
      end
    end

    it "sets span tags for the respective baggage key after formatting" do
      trace_digest = Datadog::Tracing::Contrib::HTTP.extract(
        {
          "baggage" => "user.id=test-id,session.id=session-123,foo=bar",
        },
      )

      tracer.trace("op", continue_from: trace_digest) do |_span, _trace|
      end

      # Get the completed trace and format it to copy trace tags to root span
      expect(traces).to have(1).item
      trace = traces.first
      formatted_trace = Datadog::Tracing::Transport::TraceFormatter.format!(trace)

      # Check that baggage tags were copied to the root span (span with parent_id=0)
      root_span = formatted_trace.spans.find { |span| span.parent_id == 0 }
      expect(root_span).not_to be_nil

      # user.id and session.id are in default configuration
      expect(root_span.get_tag("baggage.user.id")).to eq("test-id")
      expect(root_span.get_tag("baggage.session.id")).to eq("session-123")
      # don't expect foo to be set as a span tag (not in default config)
      expect(root_span.get_tag("baggage.foo")).to be_nil
    end
  end

  describe "spans created in a new Fiber" do
    let(:spans) { writer.spans }
    let(:parent) { spans.find { |s| s.name == "parent" } }
    let(:child) { spans.find { |s| s.name == "child" } }

    def trace_in_enumerator
      tracer.trace("parent") do
        Enumerator.new do |y|
          tracer.trace("child") {}
          y << 1
        end.next
      end
    end

    context "with the default context provider" do
      it "starts a new trace" do
        trace_in_enumerator

        expect(child.trace_id).to_not eq(parent.trace_id)
        expect(child.parent_id).to eq(0)
      end
    end

    context "with a FiberInheritedContext context provider" do
      let(:tracer_options) do
        {context_provider: Datadog::Tracing::DefaultContextProvider.new(local_context: Datadog::Tracing::FiberInheritedContext.new)}
      end

      before { skip "Requires Fiber storage (Ruby 3.2+)" unless Fiber.respond_to?(:[]) }

      it "continues the trace active in the creating Fiber" do
        trace_in_enumerator

        expect(child.trace_id).to eq(parent.trace_id)
        expect(child.parent_id).to eq(parent.id)
      end

      it "does not change the active span of the creating Fiber" do
        tracer.trace("parent") do
          stream = Enumerator.new do |y|
            tracer.trace("child") do
              y << 1
              y << 2
            end
          end

          stream.next
          tracer.trace("sibling") {}
          stream.next
        end

        sibling = spans.find { |s| s.name == "sibling" }
        expect(sibling.parent_id).to eq(parent.id)
      end

      it "keeps interleaved Fibers in separate traces" do
        fibers = ["a", "b"].map do |name|
          Fiber.new do
            tracer.trace("request_#{name}") do
              Fiber.yield
              tracer.trace("query_#{name}") {}
            end
          end
        end

        fibers.each(&:resume)
        fibers.each(&:resume)

        ["a", "b"].each do |name|
          request = spans.find { |s| s.name == "request_#{name}" }
          query = spans.find { |s| s.name == "query_#{name}" }

          expect(request.parent_id).to eq(0)
          expect(query.parent_id).to eq(request.id)
        end
      end

      it "continues the trace when baggage is used before the first span" do
        allow(Datadog::Tracing).to receive(:tracer).and_return(tracer)

        child_baggage = tracer.trace("parent") do
          Datadog::Tracing.baggage["key"] = "value"

          Enumerator.new do |y|
            Datadog::Tracing.baggage["child_key"] = "child_value"
            y << tracer.trace("child") { |_span, trace| trace.baggage }
          end.next
        end

        expect(child.trace_id).to eq(parent.trace_id)
        expect(child.parent_id).to eq(parent.id)
        expect(child_baggage).to eq("key" => "value", "child_key" => "child_value")
      end

      it "continues the trace that was active when the Fiber was created" do
        fiber = nil
        tracer.trace("request1") { fiber = Fiber.new { tracer.trace("deferred") {} } }
        tracer.trace("request2") { fiber.resume }

        request1 = spans.find { |s| s.name == "request1" }
        deferred = spans.find { |s| s.name == "deferred" }
        expect(deferred.trace_id).to eq(request1.trace_id)
        expect(deferred.parent_id).to eq(request1.id)
      end

      it "does not continue the trace in a new Thread" do
        tracer.trace("parent") do
          Thread.new { tracer.trace("child") {} }.join
        end

        expect(child.trace_id).to_not eq(parent.trace_id)
        expect(child.parent_id).to eq(0)
      end
    end
  end
end

RSpec.describe Datadog::Tracing::Tracer::TraceCompleted do
  subject(:event) { described_class.new }

  describe "#name" do
    subject(:name) { event.name }
    it { is_expected.to be :trace_completed }
  end
end

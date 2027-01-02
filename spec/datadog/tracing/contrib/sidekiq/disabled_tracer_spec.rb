require "datadog/tracing/contrib/support/spec_helper"
require_relative "support/helper"

RSpec.describe "Disabled tracer" do
  include_context "Sidekiq testing"

  subject(:perform_async) { job_class.perform_async }

  let(:job_class) { EmptyWorker }

  before do
    Datadog.configure do |c|
      c.tracing.enabled = false
    end

    Sidekiq.configure_client do |config|
      config.client_middleware.clear
      config.client_middleware do |chain|
        chain.add(Datadog::Tracing::Contrib::Sidekiq::ClientTracer)
      end
    end

    Sidekiq::Testing.server_middleware.clear
    Sidekiq::Testing.server_middleware do |chain|
      chain.add(Datadog::Tracing::Contrib::Sidekiq::ServerTracer)
    end
  end

  it "does not trace" do
    perform_async

    expect(spans).to be_empty
  end

  it "pushes and runs the job without starting a trace" do
    expect(Datadog::Tracing).to_not receive(:trace)

    expect(perform_async).to be_a(String)
  end

  context "with a job that carries an incoming trace context and baggage" do
    subject(:push_job) do
      Sidekiq::Client.push(
        "class" => ContextWorker,
        "args" => [],
        "x-datadog-trace-id" => "12345",
        "x-datadog-parent-id" => "67890",
        "baggage" => "account=42",
      )
    end

    let!(:context_worker) do
      stub_const(
        "ContextWorker",
        Class.new do
          include Sidekiq::Worker

          class << self
            attr_accessor :observed_trace
          end

          def perform
            self.class.observed_trace = Datadog::Tracing.active_trace
          end
        end,
      )
    end

    before do
      Datadog.configure do |c|
        c.tracing.instrument :sidekiq, distributed_tracing: distributed_tracing
      end
    end

    after { Datadog.configuration.tracing[:sidekiq].reset! }

    context "when Sidekiq distributed tracing is enabled" do
      let(:distributed_tracing) { true }

      it "continues the incoming trace while the job runs" do
        push_job

        expect(ContextWorker.observed_trace.id).to eq(12345)
      end

      it "exposes the incoming baggage while the job runs" do
        push_job

        expect(ContextWorker.observed_trace.baggage).to eq("account" => "42")
      end

      it "deactivates the incoming trace when the job ends" do
        push_job

        expect(Datadog::Tracing.active_trace).to be_nil
      end
    end

    context "when Sidekiq distributed tracing is disabled" do
      let(:distributed_tracing) { false }

      it "runs the job without an active trace" do
        push_job

        expect(ContextWorker.observed_trace).to be_nil
      end
    end
  end
end

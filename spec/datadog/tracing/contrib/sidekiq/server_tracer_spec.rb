require "datadog/tracing/contrib/support/spec_helper"
require_relative "support/helper"

RSpec.describe "Server tracer" do
  include_context "Sidekiq testing"

  subject(:perform_async) { job_class.perform_async }

  let(:job_class) { EmptyWorker }
  let(:sidekiq_options) { {} }

  before do
    Sidekiq::Testing.server_middleware.clear
    Sidekiq::Testing.server_middleware do |chain|
      chain.add(Datadog::Tracing::Contrib::Sidekiq::ServerTracer, sidekiq_options)
    end
  end

  it "traces async job run" do
    perform_async

    expect(spans).to have(2).items

    span, _push = spans

    expect(span.service).to eq(tracer.default_service)
    expect(span.resource).to eq("EmptyWorker")
    expect(span.get_tag("sidekiq.job.queue")).to eq("default")
    expect(span.get_tag("sidekiq.job.delay")).to be_positive
    expect(span.status).to eq(0)
    expect(span).to be_root_span
    expect(span.get_tag("sidekiq.job.args")).to be_nil
    expect(span.get_metric("_dd.measured")).to eq(1.0)
    expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT)).to eq("sidekiq")
    expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION)).to eq("job")
    expect(span.get_tag("span.kind")).to eq("consumer")
    expect(span.get_tag("messaging.system")).to eq("sidekiq")
  end

  context "with job run failing" do
    let(:job_class) { ErrorWorker }

    before do
      stub_const(
        "ErrorWorker",
        Class.new do
          include Sidekiq::Worker

          def perform
            raise ZeroDivisionError, "job error"
          end
        end,
      )
    end

    it "traces async job run" do
      expect { perform_async }.to raise_error(ZeroDivisionError)
      expect(spans).to have(2).items

      span, _push = spans
      expect(span.service).to eq(tracer.default_service)
      expect(span.resource).to eq("ErrorWorker")
      expect(span.get_tag("sidekiq.job.queue")).to eq("default")
      expect(span.get_tag("sidekiq.job.delay")).to be_positive
      expect(span.status).to eq(1)
      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::Errors::TAG_MSG)).to eq("job error")
      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::Errors::TAG_TYPE)).to eq("ZeroDivisionError")
      expect(span).to be_root_span
      expect(span.get_tag("sidekiq.job.args")).to be_nil
      expect(span.get_metric("_dd.measured")).to eq(1.0)
      expect(span.get_tag("span.kind")).to eq("consumer")
      expect(span.get_tag("messaging.system")).to eq("sidekiq")
    end
  end

  context "with custom job" do
    before do
      stub_const(
        "CustomWorker",
        Class.new do
          include Sidekiq::Worker

          def perform(id)
          end
        end,
      )
    end

    it "traces async job run" do
      perform_async
      CustomWorker.perform_async("random_id")

      expect(spans).to have(4).items

      custom, empty, _push, _push = spans

      expect(empty.service).to eq(tracer.default_service)
      expect(empty.resource).to eq("EmptyWorker")
      expect(empty.get_tag("sidekiq.job.queue")).to eq("default")
      expect(empty.get_tag("sidekiq.job.delay")).to be_positive
      expect(empty.status).to eq(0)
      expect(empty).to be_root_span
      expect(empty.get_metric("_dd.measured")).to eq(1.0)
      expect(empty.get_tag("span.kind")).to eq("consumer")

      expect(custom.service).to eq(tracer.default_service)
      expect(custom.resource).to eq("CustomWorker")
      expect(custom.get_tag("sidekiq.job.queue")).to eq("default")
      expect(custom.status).to eq(0)
      expect(custom).to be_root_span
      expect(custom.get_tag("sidekiq.job.args")).to eq(["?"].to_s)
      expect(custom.get_metric("_dd.measured")).to eq(1.0)
      expect(custom.get_tag("span.kind")).to eq("consumer")
      expect(custom.get_tag("messaging.system")).to eq("sidekiq")
    end

    context "with default quantization" do
      let(:sidekiq_options) { {service_name: "sidekiq-slow", quantize: {}} }

      it "hides tag values" do
        perform_async
        CustomWorker.perform_async("random_id")

        expect(spans).to have(4).items

        custom, _empty, _push, _push = spans

        expect(custom.get_tag("sidekiq.job.args")).to eq(["?"].to_s)
      end
    end

    context "with quantization showing all" do
      let(:sidekiq_options) { {service_name: "sidekiq-slow", quantize: {args: {show: :all}}} }

      it "records tag values" do
        perform_async
        CustomWorker.perform_async("random_id")

        expect(spans).to have(4).items

        custom, empty, _push, _push = spans

        expect(empty.resource).to eq("EmptyWorker")
        expect(empty.get_tag("sidekiq.job.queue")).to eq("default")
        expect(empty.get_tag("sidekiq.job.delay")).to be_positive
        expect(empty.status).to eq(0)
        expect(empty).to be_root_span
        expect(empty.get_metric("_dd.measured")).to eq(1.0)
        expect(empty.get_tag("span.kind")).to eq("consumer")
        expect(empty.get_tag("messaging.system")).to eq("sidekiq")

        expect(custom.service).to eq("sidekiq-slow")
        expect(custom.resource).to eq("CustomWorker")
        expect(custom.get_tag("sidekiq.job.queue")).to eq("default")
        expect(custom.status).to eq(0)
        expect(custom).to be_root_span
        expect(custom.get_tag("sidekiq.job.args")).to eq(["random_id"].to_s)
        expect(custom.get_metric("_dd.measured")).to eq(1.0)
        expect(custom.get_tag("span.kind")).to eq("consumer")
        expect(custom.get_tag("messaging.system")).to eq("sidekiq")
      end
    end

    context "with a job wrapped by ActiveJob" do
      let(:sidekiq_options) { {quantize: {args: {show: :all}}} }

      let(:wrapper_class) do
        stub_const(
          "ActiveJobStyleWrapper",
          Class.new do
            include Sidekiq::Worker

            def perform(*)
            end
          end,
        )
      end

      def push_wrapped(wrapped, arguments)
        payload = {
          "job_class" => wrapped,
          "job_id" => "18a1bfcc-8597-4715-9892-6b658e44eb07",
          "queue_name" => "default",
          "arguments" => arguments,
          "executions" => 0,
          "locale" => "en",
        }

        Sidekiq::Client.push("class" => wrapper_class, "wrapped" => wrapped, "args" => [payload])
      end

      def job_span
        spans.find { |span| span.get_tag("sidekiq.job.queue") && span.name == "sidekiq.job" }
      end

      it "reports the arguments of the wrapped job" do
        push_wrapped("FooJob", ["a", 1])

        expect(job_span.resource).to eq("FooJob")
        expect(job_span.get_tag("sidekiq.job.args")).to eq(["a", 1].to_s)
      end

      it "does not report a tag when the wrapped job has no arguments" do
        push_wrapped("FooJob", [])

        expect(job_span.get_tag("sidekiq.job.args")).to be_nil
      end

      it "drops the delivery details of an ActionMailer::DeliveryJob" do
        push_wrapped("ActionMailer::DeliveryJob", ["UserMailer", "welcome", "deliver_now", 42])

        expect(job_span.get_tag("sidekiq.job.args")).to eq([42].to_s)
      end

      it "reports the params and arguments of an ActionMailer::MailDeliveryJob" do
        mail = {"params" => {"locale" => "en"}, "args" => [42]}
        push_wrapped("ActionMailer::MailDeliveryJob", ["UserMailer", "welcome", "deliver_now", mail])

        expect(job_span.get_tag("sidekiq.job.args")).to eq([{"locale" => "en"}, [42]].to_s)
      end

      it "reports only the arguments of an ActionMailer::MailDeliveryJob without params" do
        mail = {"args" => [42]}
        push_wrapped("ActionMailer::MailDeliveryJob", ["UserMailer", "welcome", "deliver_now", mail])

        expect(job_span.get_tag("sidekiq.job.args")).to eq([42].to_s)
      end

      it "reports no arguments for an ActionMailer::MailDeliveryJob with an empty argument list" do
        mail = {"args" => []}
        push_wrapped("ActionMailer::MailDeliveryJob", ["UserMailer", "welcome", "deliver_now", mail])

        expect(job_span.get_tag("sidekiq.job.args")).to be_nil
      end

      it "keeps the keyword arguments of an ActionMailer::MailDeliveryJob" do
        mail = {"args" => [], "kwargs" => {"user_id" => 42}}
        push_wrapped("ActionMailer::MailDeliveryJob", ["UserMailer", "welcome", "deliver_now", mail])

        expect(job_span.get_tag("sidekiq.job.args")).to eq([{"user_id" => 42}].to_s)
      end

      it "keeps the params, arguments and keyword arguments of a parameterized ActionMailer::MailDeliveryJob" do
        mail = {"params" => {"locale" => "en"}, "args" => [42], "kwargs" => {"user_id" => 7}}
        push_wrapped("ActionMailer::MailDeliveryJob", ["UserMailer", "welcome", "deliver_now", mail])

        expect(job_span.get_tag("sidekiq.job.args")).to eq([{"locale" => "en"}, [42], {"user_id" => 7}].to_s)
      end

      it "keeps the raw arguments when the payload is not in the ActiveJob format" do
        Sidekiq::Client.push("class" => wrapper_class, "wrapped" => "FooJob", "args" => ["plain"])

        expect(job_span.get_tag("sidekiq.job.args")).to eq(["plain"].to_s)
      end
    end
  end

  context "with delayed extensions",
    skip: (Sidekiq::VERSION >= "7") ? "Delayed extensions were disabled in Sidekiq 5 and removed in Sidekiq 7." : nil do
      subject(:do_work) { DelayableClass.delay.do_work }

      before do
        if RubyVersion.is?(">= 3.1.0")
          pending "Broken in Ruby 3.1.0-preview1, see https://github.com/mperham/sidekiq/issues/5064"
        end

        Sidekiq::Extensions.enable_delay! if Sidekiq::VERSION > "5.0.0"

        stub_const(
          "DelayableClass",
          Class.new do
            def self.do_work
              puts "a"
            end
          end,
        )
      end

      it "traces with correct resource" do
        do_work
        expect(spans.first.resource).to eq("DelayableClass.do_work")
      end
    end
end

# frozen_string_literal: true

require "datadog/di/spec_helper"
require "datadog/di/method_hook"
require "datadog/di/probe"

RSpec.describe Datadog::DI::MethodHook do
  di_test

  let(:target_class) do
    Class.new do
      def probed
        :original
      end
    end
  end

  let(:instrumenter) { instance_double(Datadog::DI::Instrumenter) }

  let(:hook) { described_class.new(target_class, "probed", instrumenter) }

  let(:responder) { Object.new }

  def probe(id, type)
    metric_fields = (type == :metric) ? {metric_kind: :count, metric_name: "probed.count"} : {}
    Datadog::DI::Probe.new(id: id, type: type, type_name: "ProbedClass", method_name: "probed", **metric_fields)
  end

  def probe_ids
    ids = []
    entry = hook.first_entry
    while entry
      ids << entry.probe.id
      entry = entry.next_entry
    end
    ids
  end

  describe "#add" do
    it "places a log probe or a metric probe after every probe of the hook" do
      expect(hook.add(probe("log-1", :log), responder, nil)).to eq 1
      expect(hook.add(probe("metric-2", :metric), responder, nil)).to eq 2
      expect(hook.add(probe("log-3", :log), responder, nil)).to eq 3

      expect(probe_ids).to eq %w[log-1 metric-2 log-3]
    end

    it "places a span probe after the span probes of the hook and before its other probes" do
      hook.add(probe("log-1", :log), responder, nil)
      expect(hook.add(probe("span-2", :span), responder, nil)).to eq 1
      expect(hook.add(probe("span-3", :span), responder, nil)).to eq 2

      expect(probe_ids).to eq %w[span-2 span-3 log-1]
      expect(hook.probe_count).to eq 3
    end

    it "gives the entry the source location of the probed method" do
      hook.add(probe("log-1", :log), responder, ["probed_class.rb", 3])

      expect(hook.first_entry.method_location).to eq ["probed_class.rb", 3]
      expect(hook.first_entry.responder).to be responder
    end

    context "when the hook is prepended to the target class" do
      before { target_class.prepend(hook) }

      it "defines the wrapper method in the hook for the first probe" do
        hook.add(probe("log-1", :log), responder, nil)

        expect(target_class.instance_method(:probed).owner).to be hook
      end
    end
  end

  describe "#remove" do
    before { target_class.prepend(hook) }

    it "keeps the other probes in their order" do
      first = probe("log-1", :log)
      second = probe("log-2", :log)
      hook.add(first, responder, nil)
      hook.add(second, responder, nil)
      hook.add(probe("log-3", :log), responder, nil)

      hook.remove(second)

      expect(probe_ids).to eq %w[log-1 log-3]
      expect(target_class.instance_method(:probed).owner).to be hook
    end

    it "removes the wrapper method with the last probe of the hook" do
      only = probe("log-1", :log)
      hook.add(only, responder, nil)

      hook.remove(only)

      expect(hook.first_entry).to be nil
      expect(target_class.instance_method(:probed).owner).to be target_class
      expect(target_class.new.probed).to eq :original
    end

    it "ignores a probe that the hook does not run" do
      hook.add(probe("log-1", :log), responder, nil)

      hook.remove(probe("log-other", :log))

      expect(probe_ids).to eq %w[log-1]
    end
  end

  describe "#probed_method" do
    context "when the hook defines the wrapper method" do
      before do
        target_class.prepend(hook)
        hook.add(probe("log-1", :log), responder, nil)
      end

      it "returns the method of the target class past the wrapper" do
        expect(hook.probed_method.owner).to be target_class
      end
    end

    context "when the target class does not define the method" do
      let(:hook) { described_class.new(target_class, "undefined_method", instrumenter) }

      it "returns nil" do
        expect(hook.probed_method).to be nil
      end
    end
  end
end

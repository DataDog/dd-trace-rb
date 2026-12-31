# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"

# FFI::Function background native thread
ThreadHelpers.with_leaky_thread_creation(:rdkafka) do
  require "karafka"
end
require "datadog"
require "datadog/tracing/contrib/kafka/distributed/shared_examples"

RSpec.describe Datadog::Tracing::Contrib::Karafka::Distributed::Propagation do
  subject(:propagation) do
    described_class.new(
      propagation_style_inject: Datadog.configuration.tracing.propagation_style_inject,
      propagation_style_extract: Datadog.configuration.tracing.propagation_style_extract,
      propagation_extract_first: Datadog.configuration.tracing.propagation_extract_first,
      propagation_behavior_extract: Datadog.configuration.tracing.propagation_behavior_extract,
    )
  end

  it "contains default inject propagation styles in its propagation styles list" do
    expect(propagation.instance_variable_get(:@propagation_styles).keys)
      .to include(*Datadog.configuration.tracing.propagation_style_inject)
    Datadog.configuration.tracing.propagation_style_inject.each do |style|
      expect(propagation.instance_variable_get(:@propagation_styles)[style]).to_not be_nil
    end
  end

  it "contains default extract propagation styles in its propagation styles list" do
    expect(propagation.instance_variable_get(:@propagation_styles).keys)
      .to include(*Datadog.configuration.tracing.propagation_style_extract)
    Datadog.configuration.tracing.propagation_style_extract.each do |style|
      expect(propagation.instance_variable_get(:@propagation_styles)[style]).to_not be_nil
    end
  end

  it_behaves_like "trace extraction from Kafka message headers"
end

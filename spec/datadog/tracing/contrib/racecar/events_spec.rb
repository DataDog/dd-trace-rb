require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/events_examples"
require "datadog/tracing/contrib/racecar/events"

RSpec.describe Datadog::Tracing::Contrib::Racecar::Events do
  it_behaves_like "a collection of instrumented events"
end

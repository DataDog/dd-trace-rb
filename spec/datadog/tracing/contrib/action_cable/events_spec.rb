require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/events_examples"
require "datadog/tracing/contrib/action_cable/events"

RSpec.describe Datadog::Tracing::Contrib::ActionCable::Events do
  it_behaves_like "a collection of instrumented events"
end

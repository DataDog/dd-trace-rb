require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/events_examples"
require "datadog/tracing/contrib/view_component/events"

RSpec.describe Datadog::Tracing::Contrib::ViewComponent::Events do
  it_behaves_like "a collection of instrumented events"
end

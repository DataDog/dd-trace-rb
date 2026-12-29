require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/events_examples"
require "datadog/tracing/contrib/action_mailer/events"

RSpec.describe Datadog::Tracing::Contrib::ActionMailer::Events do
  it_behaves_like "a collection of instrumented events"
end

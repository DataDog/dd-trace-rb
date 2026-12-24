require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/view_component/events"

RSpec.describe Datadog::Tracing::Contrib::ViewComponent::Events do
  describe ".subscriptions" do
    subject(:subscriptions) { described_class.subscriptions }

    context "when the render event holds a set of subscriptions" do
      let(:first_subscription) { double("first subscription") }
      let(:second_subscription) { double("second subscription") }

      before do
        allow(Datadog::Tracing::Contrib::ViewComponent::Events::Render)
          .to receive(:subscriptions)
          .and_return(Set[first_subscription, second_subscription])
      end

      it "returns the subscriptions of all events in an array" do
        is_expected.to contain_exactly(first_subscription, second_subscription).and be_an(Array)
      end
    end
  end
end

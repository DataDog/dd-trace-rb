RSpec.shared_examples "a collection of instrumented events" do
  describe ".subscriptions" do
    subject(:subscriptions) { described_class.subscriptions }

    context "when every event holds a set of subscriptions" do
      let(:subscriptions_by_event) do
        described_class.all.map { |event| [event, Set[double("subscription", event: event)]] }.to_h
      end

      before do
        subscriptions_by_event.each do |event, event_subscriptions|
          allow(event).to receive(:subscriptions).and_return(event_subscriptions)
        end
      end

      it "returns the subscriptions of all events in an array" do
        expected_subscriptions = subscriptions_by_event.values.flat_map(&:to_a)

        is_expected.to contain_exactly(*expected_subscriptions).and be_an(Array)
      end
    end
  end
end

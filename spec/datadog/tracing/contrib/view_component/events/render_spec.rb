require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/view_component/integration"

require "datadog/tracing/contrib/rails/rails_helper"
require "view_component"

RSpec.describe Datadog::Tracing::Contrib::ViewComponent::Events::Render do
  let(:payload) { {name: "WelcomeComponent", identifier: "/rails/app/components/welcome_component.rb"} }

  before do
    Datadog.configure do |c|
      c.tracing.instrument :view_component
    end
  end

  after { Datadog.configuration.tracing[:view_component].reset! }

  shared_examples "a traced component render" do
    it "creates a render span for the component" do
      ActiveSupport::Notifications.instrument(event_name, payload) {}

      expect(spans).to have(1).item
      expect(span.name).to eq("view_component.render")
      expect(span.resource).to eq("WelcomeComponent")
      expect(span.get_tag("view_component.component_identifier")).to eq("welcome_component.rb")
    end
  end

  context "when ViewComponent emits the render.view_component event" do
    let(:event_name) { "render.view_component" }

    it_behaves_like "a traced component render"
  end

  context "when ViewComponent emits the !render.view_component event" do
    let(:event_name) { "!render.view_component" }

    it_behaves_like "a traced component render"
  end

  context "when an event name contains render.view_component as a substring" do
    let(:event_name) { "prerender.view_component" }

    it "creates no span" do
      ActiveSupport::Notifications.instrument(event_name, payload) {}

      expect(spans).to be_empty
    end
  end
end

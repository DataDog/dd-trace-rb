require "datadog/tracing/contrib/rails/ext"
require "datadog/tracing/contrib/rails/rails_helper"
require "datadog/tracing/contrib/view_component/utils"
require "datadog/tracing/contrib/view_component/integration"

require "view_component"

RSpec.describe "ViewComponent integration tests", execute_in_fork: Rails.version.to_i >= 8 do
  include_context "Rails test application"
  include ViewComponent::TestHelpers

  let(:initialize_block) do
    proc do
      config.view_component.instrumentation_enabled = true
      if Gem.loaded_specs["view_component"].version >= Gem::Version.new("4")
        config.view_component.previews.controller = "TestController"
      else
        config.view_component.use_deprecated_instrumentation_name = false
        config.view_component.test_controller = "TestController"
      end
    end
  end

  # ViewComponent 3.x reads its event name from ViewComponent::Base.config. On Rails 7, the test
  # application holds a deep copy of that config, so each example also applies the event name
  # setting to ViewComponent::Base.config and restores it afterwards.
  around do |example|
    if Gem.loaded_specs["view_component"].version < Gem::Version.new("4")
      base_config = ViewComponent::Base.config
      original_use_deprecated_instrumentation_name = base_config.use_deprecated_instrumentation_name
      base_config.use_deprecated_instrumentation_name = false
      begin
        example.run
      ensure
        base_config.use_deprecated_instrumentation_name = original_use_deprecated_instrumentation_name
      end
    else
      example.run
    end
  end

  let(:component) do
    stub_const("TestComponent", Class.new(ViewComponent::Base) do
      def call
        content_tag(:h1, "Hello")
      end
    end)
  end

  let(:controllers) { [controller] }

  let(:controller) do
    stub_const("TestController", Class.new(ActionController::Base))
  end

  before do
    Datadog.configure do |c|
      c.tracing.instrument :view_component
    end

    app
  end

  after { Datadog.configuration.tracing[:view_component].reset! }

  it "stores instrumentation data when rendering" do
    controller.render(component.new)
    span = spans.find { |s| s.name == "view_component.render" }

    expect(span.name).to eq("view_component.render")
    expect(span.resource).to eq("TestComponent")
    expect(span.type).to eq(Datadog::Tracing::Metadata::Ext::HTTP::TYPE_TEMPLATE)

    expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT)).to eq("view_component")
    expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION)).to eq("render")

    expect(span.get_tag("view_component.component_name")).to eq("TestComponent")
    expect(span.get_tag("view_component.component_identifier")).to eq("integration_test_spec.rb")
    expect(span).to_not have_error
  end

  context "when the component raises an error while rendering" do
    let(:component) do
      stub_const("FailingComponent", Class.new(ViewComponent::Base) do
        def call
          raise ArgumentError, "component failure"
        end
      end)
    end

    it "marks the render span with the raised error" do
      expect { controller.render(component.new) }.to raise_error(ArgumentError, "component failure")
      span = spans.find { |s| s.name == "view_component.render" }

      expect(span.resource).to eq("FailingComponent")
      expect(span).to have_error
      expect(span).to have_error_type("ArgumentError")
      expect(span).to have_error_message("component failure")
    end
  end
end

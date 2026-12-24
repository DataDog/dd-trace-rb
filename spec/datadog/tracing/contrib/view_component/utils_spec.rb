require "datadog/tracing/contrib/support/spec_helper"
require "datadog/tracing/contrib/view_component/integration"

require "datadog/tracing/contrib/rails/rails_helper"
require "view_component"

RSpec.describe Datadog::Tracing::Contrib::ViewComponent::Utils do
  describe "#normalize_component_identifier" do
    subject(:normalize_component_identifier) { described_class.normalize_component_identifier(name) }

    after { Datadog.configuration.tracing[:view_component].reset! }

    context "with component identifer" do
      let(:name) { "/rails/app/components/welcome/my_component.rb" }

      it { is_expected.to eq("welcome/my_component.rb") }
    end

    context "with the `components/` directory repeated in the identifier" do
      let(:name) { "/rails/app/components/admin/components/sidebar_component.rb" }

      it { is_expected.to eq("admin/components/sidebar_component.rb") }
    end

    context "with nil identifer" do
      let(:name) { nil }

      it { is_expected.to be(nil) }
    end

    context "with file name only" do
      let(:name) { "my_component.rb" }

      it { is_expected.to eq("my_component.rb") }
    end

    context "with identifer outside of `components/` directory" do
      let(:name) { "/rails/app/other/welcome/my_component.rb" }

      it { is_expected.to eq("my_component.rb") }
    end

    context "with a custom component base path" do
      before do
        Datadog.configure do |c|
          c.tracing.instrument :view_component, component_base_path: "custom/"
        end
      end

      context "with component outside of `components/` directory" do
        let(:name) { "/rails/app/custom/welcome/my_component.rb" }

        it { is_expected.to eq("welcome/my_component.rb") }
      end
    end
  end
end

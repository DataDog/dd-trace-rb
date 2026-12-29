require "pathname"

require "datadog/tracing/contrib/utils/view_path"

RSpec.describe Datadog::Tracing::Contrib::Utils::ViewPath do
  describe ".normalize" do
    subject(:normalize) { described_class.normalize(path, base_path: base_path) }

    let(:base_path) { "views/" }

    context "outside a Rails application" do
      before { hide_const("Rails") }

      context "with a path below the base directory" do
        let(:path) { "/srv/app/app/views/welcome/index.html.erb" }

        it { is_expected.to eq("welcome/index.html.erb") }
      end

      context "with the base directory repeated in the path" do
        let(:path) { "/srv/app/app/views/admin/views/index.html.erb" }

        it { is_expected.to eq("admin/views/index.html.erb") }
      end

      context "with a directory whose name ends with the base directory name" do
        let(:path) { "/srv/my_views/app/views/welcome/index.html.erb" }

        it { is_expected.to eq("welcome/index.html.erb") }
      end

      context "with a relative path that starts with the base directory" do
        let(:path) { "views/welcome/index.html.erb" }

        it { is_expected.to eq("welcome/index.html.erb") }
      end

      context "with a base path that starts with a slash" do
        let(:base_path) { "/views/" }
        let(:path) { "/srv/app/app/views/welcome/index.html.erb" }

        it { is_expected.to eq("welcome/index.html.erb") }
      end

      context "with a path outside the base directory" do
        let(:path) { "/srv/app/app/other/welcome/index.html.erb" }

        it { is_expected.to eq("index.html.erb") }
      end

      context "with a file name only" do
        let(:path) { "index.html.erb" }

        it { is_expected.to eq("index.html.erb") }
      end
    end

    context "inside a Rails application whose root contains the base directory name" do
      let(:path) { "/srv/views/app/app/views/welcome/index.html.erb" }

      before { stub_const("Rails", double("Rails", root: Pathname.new("/srv/views/app"))) }

      it "matches the base directory below the application root" do
        is_expected.to eq("welcome/index.html.erb")
      end
    end

    context "inside a Rails application, with a path outside the application root" do
      let(:path) { "/gems/devise/app/views/devise/sessions/new.html.erb" }

      before { stub_const("Rails", double("Rails", root: Pathname.new("/srv/app"))) }

      it "matches the base directory in the full path" do
        is_expected.to eq("devise/sessions/new.html.erb")
      end
    end

    context "inside a Rails application that is not initialized" do
      let(:path) { "/srv/views/app/app/views/welcome/index.html.erb" }

      before { stub_const("Rails", double("Rails", root: nil)) }

      it "matches the base directory in the full path" do
        is_expected.to eq("app/app/views/welcome/index.html.erb")
      end
    end
  end
end

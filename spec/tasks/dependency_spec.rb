require "spec_helper"
require "open3"
require "tmpdir"
require "fileutils"

# The task resolves gemfiles/ against the working directory and exits the
# process, so each example runs it in a subprocess rooted at a throwaway tree.
RSpec.describe "the dependency:orphaned_lockfiles task" do
  let(:tree_dir) { Dir.mktmpdir }
  let(:gemfiles_dir) { File.join(tree_dir, "gemfiles") }
  let(:dependency_rakefile) { File.expand_path("../../tasks/dependency.rake", __dir__) }

  before do
    FileUtils.mkdir_p(gemfiles_dir)
    File.write(File.join(gemfiles_dir, "ruby-3.1_contrib.gemfile"), "")
    File.write(File.join(gemfiles_dir, "ruby-3.1_contrib.gemfile.lock"), "")
    File.write(File.join(tree_dir, "Rakefile"), "load #{dependency_rakefile.inspect}\n")
  end

  after { FileUtils.remove_entry(tree_dir) }

  def run_orphaned_lockfiles_task
    Open3.capture2e(
      {"BUNDLE_GEMFILE" => File.expand_path(Bundler.default_gemfile)},
      File.join(File.dirname(Gem.ruby), "bundle"), "exec", "rake", "dependency:orphaned_lockfiles",
      chdir: tree_dir,
    )
  end

  context "when every lockfile in gemfiles/ has a corresponding gemfile" do
    it "exits 0 without reporting any lockfile" do
      out, status = run_orphaned_lockfiles_task

      expect(out).not_to include("has no corresponding")
      expect(status.exitstatus).to eq(0)
    end
  end

  context "when a lockfile in gemfiles/ has no corresponding gemfile" do
    before { File.write(File.join(gemfiles_dir, "ruby-3.2_contrib.gemfile.lock"), "") }

    it "reports the lockfile with its missing gemfile and exits 1" do
      out, status = run_orphaned_lockfiles_task

      expect(out).to include(
        "gemfiles/ruby-3.2_contrib.gemfile.lock has no corresponding " \
        "gemfiles/ruby-3.2_contrib.gemfile; delete the lockfile.\n"
      )
      expect(status.exitstatus).to eq(1)
    end
  end
end

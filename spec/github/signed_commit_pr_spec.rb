# frozen_string_literal: true

require "bundler"
require "fileutils"
require "json"
require "open3"
require "spec_helper"
require "tmpdir"

RSpec.describe "signed-commit-pr create_commit.rb" do
  let(:script) { File.expand_path("../../.github/actions/signed-commit-pr/create_commit.rb", __dir__) }

  # Stands in for `gh api` against the Git database API, backed by a bare
  # repository playing GitHub. Building trees from the request alone, in a
  # repository without the working copy's objects, means content the script
  # fails to send shows up as a missing object or a different tree.
  let(:fake_gh) do
    <<~'RUBY'
      #!/usr/bin/env ruby
      require "json"
      require "open3"

      path = ARGV.find { |arg| arg.start_with?("repos/") }.sub(%r{\Arepos/[^/]+/[^/]+/}, "")
      body = JSON.parse($stdin.read)
      File.open(ENV.fetch("FAKE_GH_LOG"), "a") { |log| log.puts(JSON.generate(path: path, body: body)) }

      if ENV["FAKE_GH_FAIL"] == path
        puts JSON.generate(message: "Server Error")
        warn "gh: Server Error (HTTP 500)"
        exit 1
      end

      ENV["GIT_DIR"] = ENV.fetch("FAKE_GH_REMOTE")
      ENV["GIT_INDEX_FILE"] = File.join(ENV.fetch("GIT_DIR"), "fake-gh-index")

      def git(*args, stdin: "")
        out, err, status = Open3.capture3("git", *args, stdin_data: stdin, binmode: true)
        abort "fake gh: git #{args.join(" ")}: #{err}" unless status.success?
        out.chomp
      end

      def add(entry, sha)
        git("update-index", "--add", "--cacheinfo", "#{entry.fetch("mode")},#{sha},#{entry.fetch("path")}")
      end

      response =
        case path
        when "git/blobs"
          sha = git("hash-object", "-w", "--stdin", stdin: body.fetch("content").unpack1("m0"))
          {sha: ENV.fetch("FAKE_GH_BLOB_SHA", sha)}
        when "git/trees"
          git("read-tree", body.fetch("base_tree"))
          body.fetch("tree").each do |entry|
            if entry.key?("content")
              add(entry, git("hash-object", "-w", "--stdin", stdin: entry.fetch("content")))
            elsif entry.fetch("sha").nil?
              git("update-index", "--index-info", stdin: "0 #{"0" * 40}\t#{entry.fetch("path")}\n")
            else
              add(entry, entry.fetch("sha"))
            end
          end
          {sha: ENV.fetch("FAKE_GH_TREE_SHA", git("write-tree"))}
        when "git/commits"
          parents = body.fetch("parents").flat_map { |parent| ["-p", parent] }
          sha = git("commit-tree", body.fetch("tree"), *parents, "-m", body.fetch("message"))
          verified = !ENV.key?("FAKE_GH_UNSIGNED")
          {sha: sha, verification: {verified: verified, reason: verified ? "valid" : "unsigned"}}
        else
          abort "fake gh: unexpected #{path}"
        end

      puts JSON.generate(response)
    RUBY
  end

  let(:git_env) do
    {
      "GIT_AUTHOR_NAME" => "spec", "GIT_AUTHOR_EMAIL" => "spec@example.com",
      "GIT_COMMITTER_NAME" => "spec", "GIT_COMMITTER_EMAIL" => "spec@example.com",
      # Keeps the user's configuration, such as commit signing, out of the way.
      "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1",
    }
  end

  let(:fake_env) { {} }

  around do |example|
    Dir.mktmpdir("signed-commit-pr") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:work) { File.join(@dir, "work") }
  let(:remote) { File.join(@dir, "remote.git") }
  let(:bin) { File.join(@dir, "bin") }
  let(:log) { File.join(@dir, "calls.log") }

  before do
    FileUtils.mkdir_p(work)
    git("init", "-q", "-b", "main", ".")
    write("kept.txt", "kept\n")
    write("deleted.txt", "deleted\n")
    write("script.sh", "#!/bin/sh\n")
    git("add", "-A")
    git("commit", "-q", "-m", "Initial")
    git("clone", "-q", "--bare", work, remote, chdir: @dir)

    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "gh"), fake_gh)
    File.chmod(0o755, File.join(bin, "gh"))
  end

  def git(*args, chdir: work)
    out, err, status = Open3.capture3(git_env, "git", *args, chdir: chdir)
    raise "git #{args.join(" ")}: #{err}" unless status.success?

    out.chomp
  end

  def remote_git(*args)
    git("--git-dir", remote, *args, chdir: @dir)
  end

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(File.join(work, path)))
    File.binwrite(File.join(work, path), content)
  end

  def run_script
    env = git_env.merge(
      "PATH" => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}",
      "REPO" => "DataDog/dd-trace-rb",
      "COMMIT_MESSAGE" => "[🤖] Commit\n\nBody",
      "FAKE_GH_REMOTE" => remote,
      "FAKE_GH_LOG" => log,
    ).merge(fake_env)
    out, err, status = Bundler.with_unbundled_env { Open3.capture3(env, "ruby", script, chdir: work) }
    [out.chomp, err, status]
  end

  def calls
    File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line) } : []
  end

  context "with deletions, modes, a symlink, binary, and awkward text" do
    before do
      git("rm", "-q", "--cached", "deleted.txt")
      File.chmod(0o755, File.join(work, "script.sh"))
      File.symlink("kept.txt", File.join(work, "link"))
      write("binary.bin", "\xff\xfe\x00binary".b)
      write("crlf.txt", "a\r\nb\r\n")
      write("nul.txt", "nul\0inside\n")
      write("bom.txt", "\xEF\xBB\xBFbom\n")
      write("empty", "")
      write("dir/ünïcødé ☃.txt", "snow ☃\n")
      git("add", "script.sh", "link", "binary.bin", "crlf.txt", "nul.txt", "bom.txt", "empty", "dir")
    end

    it "creates a commit of the index on top of HEAD" do
      sha, err, status = run_script

      expect(status).to be_success, err
      expect(remote_git("rev-parse", "#{sha}^{tree}")).to eq git("write-tree")
      expect(remote_git("rev-parse", "#{sha}^")).to eq git("rev-parse", "HEAD")
      expect(calls.last["body"]["message"]).to eq "[🤖] Commit\n\nBody"
    end

    # A request setting an author or committer is not signed by GitHub.
    it "sends only binary content as blobs, and no author or committer" do
      _, err, status = run_script

      expect(status).to be_success, err
      expect(calls.map { |call| call["path"] }).to eq ["git/blobs", "git/trees", "git/commits"]
      expect(calls.last["body"].keys).to contain_exactly("message", "tree", "parents")
    end
  end

  context "with more text than one tree request carries" do
    before do
      3.times { |i| write("large/#{i}.txt", "#{i}\n" * (512 * 1024)) }
      git("add", "large")
    end

    it "builds the tree over several requests" do
      sha, err, status = run_script

      expect(status).to be_success, err
      expect(calls.count { |call| call["path"] == "git/trees" }).to be > 1
      expect(remote_git("rev-parse", "#{sha}^{tree}")).to eq git("write-tree")
    end
  end

  context "when failing" do
    before do
      write("kept.txt", "changed\n")
      write("binary.bin", "\xff".b)
      git("add", "kept.txt", "binary.bin")
    end

    shared_examples "a closed failure" do |message, last_call|
      it "stops at the failing call without printing a commit" do
        out, err, status = run_script

        expect(status).not_to be_success
        expect(out).to be_empty
        expect(err).to include(message)
        expect(calls.last["path"]).to eq last_call
      end
    end

    context "when GitHub does not sign the commit" do
      let(:fake_env) { {"FAKE_GH_UNSIGNED" => "1"} }

      include_examples "a closed failure", "GitHub did not sign commit", "git/commits"
    end

    context "when the remote tree differs from the index" do
      let(:fake_env) { {"FAKE_GH_TREE_SHA" => "1" * 40} }

      include_examples "a closed failure", "does not match index tree", "git/trees"
    end

    context "when an uploaded blob differs from the index" do
      let(:fake_env) { {"FAKE_GH_BLOB_SHA" => "1" * 40} }

      include_examples "a closed failure", "does not match index blob", "git/blobs"
    end

    context "when the API fails" do
      let(:fake_env) { {"FAKE_GH_FAIL" => "git/trees"} }

      include_examples "a closed failure", "POST git/trees failed: gh: Server Error (HTTP 500)", "git/trees"
    end
  end
end

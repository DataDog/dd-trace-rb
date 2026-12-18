#!/usr/bin/env ruby
# frozen_string_literal: true

# Creates a GitHub-signed commit of the index on top of HEAD through the Git
# database API, and prints its SHA. No ref is created or moved.
#
# GitHub signs the commit only when the request authenticates as a GitHub App
# and sets no author, committer, or signature:
# https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification#signature-verification-for-bots

require "json"
require "open3"

class SignedCommit
  class Error < StandardError; end

  GITLINK = "160000"
  # Bounds the raw inline content bytes per tree request, not the JSON payload
  # or entry count. A larger file still goes alone in one request.
  CHUNK_BYTES = 2 * 1024 * 1024

  def initialize(repo:, message:)
    @repo = repo
    @message = message
  end

  def create
    parent = git("rev-parse", "HEAD")
    tree = build_tree(git("rev-parse", "HEAD^{tree}"))

    # Catches anything the API stored differently from the index, such as
    # text it re-encoded, before a commit can point at it.
    expected = git("write-tree")
    raise Error, "Remote tree #{tree} does not match index tree #{expected}" unless tree == expected

    commit = post("git/commits", message: utf8(@message), tree: tree, parents: [parent])
    verification = commit.fetch("verification")
    unless verification.fetch("verified")
      raise Error, "GitHub did not sign commit #{commit.fetch("sha")}: #{verification.fetch("reason")}"
    end

    commit.fetch("sha")
  end

  private

  def build_tree(base)
    chunks = chunk(entries)
    chunks.each_with_index.reduce(base) do |tree, (batch, index)|
      sha = post("git/trees", base_tree: tree, tree: batch).fetch("sha")
      warn "Created tree #{sha} (#{index + 1} of #{chunks.size})"
      sha
    end
  end

  def entries
    raw = git_raw("diff", "--cached", "--raw", "-z", "--no-renames", "--no-abbrev")
    raw.split("\0").each_slice(2).map do |meta, path|
      old_mode, new_mode, _old_sha, new_sha, status = meta.delete_prefix(":").split(" ")
      entry(utf8(path), status, (status == "D") ? old_mode : new_mode, new_sha)
    end
  end

  def entry(path, status, mode, sha)
    type = (mode == GITLINK) ? "commit" : "blob"
    return {path: path, mode: mode, type: type, sha: nil} if status == "D"
    return {path: path, mode: mode, type: type, sha: sha} if type == "commit"

    content = git_raw("cat-file", "blob", sha)
    text = content.dup.force_encoding(Encoding::UTF_8)
    return {path: path, mode: mode, type: type, content: text} if text.valid_encoding?

    {path: path, mode: mode, type: type, sha: upload(content, sha)}
  end

  # Only for content JSON cannot carry verbatim; a request per blob is what
  # makes committing many files slow.
  def upload(content, sha)
    uploaded = post("git/blobs", content: [content].pack("m0"), encoding: "base64").fetch("sha")
    raise Error, "Uploaded blob #{uploaded} does not match index blob #{sha}" unless uploaded == sha

    uploaded
  end

  def chunk(entries)
    chunks = [[]]
    size = 0
    entries.each do |entry|
      bytes = entry.fetch(:content, "").bytesize
      if size + bytes > CHUNK_BYTES && !chunks.last.empty?
        chunks << []
        size = 0
      end
      chunks.last << entry
      size += bytes
    end
    chunks
  end

  def post(path, body)
    out, err, status = Open3.capture3(
      "gh", "api", "--method", "POST", "repos/#{@repo}/#{path}", "--input", "-",
      stdin_data: JSON.generate(body),
    )
    raise Error, "POST #{path} failed: #{err.strip} #{out.strip}" unless status.success?

    JSON.parse(out)
  end

  def utf8(string)
    string = string.dup.force_encoding(Encoding::UTF_8)
    raise Error, "Not valid UTF-8: #{string.inspect}" unless string.valid_encoding?

    string
  end

  def git(*args)
    git_raw(*args).chomp
  end

  def git_raw(*args)
    out, err, status = Open3.capture3("git", *args, binmode: true)
    raise Error, "git #{args.first} failed: #{err.strip}" unless status.success?

    out
  end
end

begin
  puts SignedCommit.new(repo: ENV.fetch("REPO"), message: ENV.fetch("COMMIT_MESSAGE")).create
rescue SignedCommit::Error => e
  abort e.message
end

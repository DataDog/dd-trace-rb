# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require_relative "../../../tasks/lib/release_prep"

RSpec.describe ReleasePrep::Fragment do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  def write_fragment(name, entry)
    path = File.join(@dir, name)
    File.write(path, entry.to_json)
    path
  end

  def valid_entry(overrides = {})
    {
      "type" => "Fixed",
      "product" => "Tracing",
      "pull_request" => "https://github.com/DataDog/dd-trace-rb/pull/6300",
      "message" => "Fix a bug.",
    }.merge(overrides)
  end

  describe ".read" do
    it "exposes the fragment's fields" do
      path = write_fragment("1.json", valid_entry.merge("author" => "@octocat"))

      fragment = described_class.read(path)

      expect(fragment.path).to eq(path)
      expect(fragment.type).to eq("Fixed")
      expect(fragment.product).to eq("Tracing")
      expect(fragment.pull_request).to eq("https://github.com/DataDog/dd-trace-rb/pull/6300")
      expect(fragment.pr_number).to eq("6300")
      expect(fragment.message).to eq("Fix a bug.")
      expect(fragment.author).to eq("@octocat")
    end

    it "leaves author nil when absent" do
      fragment = described_class.read(write_fragment("1.json", valid_entry))

      expect(fragment.author).to be_nil
    end

    it "raises on invalid JSON, naming the file" do
      path = File.join(@dir, "bad.json")
      File.write(path, "{not json")

      expect { described_class.read(path) }
        .to raise_error(ReleasePrep::ValidationError, /bad\.json/)
    end

    it "reads a fragment with content violations without raising" do
      path = write_fragment("1.json", valid_entry("type" => "Removed"))

      expect { described_class.read(path) }.not_to raise_error
    end
  end

  describe "#errors" do
    it "is empty for a valid fragment" do
      fragment = described_class.read(write_fragment("1.json", valid_entry))

      expect(fragment.errors).to eq([])
    end

    it "reports a missing required field, naming the field and file" do
      path = write_fragment("1.json", valid_entry.reject { |k, _| k == "message" })

      expect(described_class.read(path).errors)
        .to contain_exactly(/1\.json: missing required field "message"/)
    end

    it "reports a type outside the closed enum" do
      path = write_fragment("1.json", valid_entry("type" => "Removed"))

      expect(described_class.read(path).errors).to contain_exactly(/type "Removed" must be one of/)
    end

    it "reports a product outside the closed enum" do
      path = write_fragment("1.json", valid_entry("product" => "Redis"))

      expect(described_class.read(path).errors).to contain_exactly(/product "Redis" must be one of/)
    end

    it "accepts SSI as a product" do
      path = write_fragment("1.json", valid_entry("product" => "SSI"))

      expect(described_class.read(path).errors).to eq([])
    end

    it "collects every violation at once" do
      path = write_fragment("1.json", valid_entry("type" => "Removed", "product" => "Redis"))

      expect(described_class.read(path).errors).to contain_exactly(
        /type "Removed" must be one of/,
        /product "Redis" must be one of/,
      )
    end

    it "reports a pull_request that is not a well-formed dd-trace-rb PR URL" do
      path = write_fragment("1.json", valid_entry("pull_request" => "https://github.com/other/rb/pull/1"))

      expect(described_class.read(path).errors).to contain_exactly(%r{pull_request .*other/rb})
    end

    it "reports a message over the length cap, naming the actual length" do
      path = write_fragment("1.json", valid_entry("message" => "Fix a bug." + "a" * 237))

      expect(described_class.read(path).errors).to contain_exactly(/message is 247 characters, cap is 240/)
    end

    it "accepts a message at the cap" do
      path = write_fragment("1.json", valid_entry("message" => "F" + "a" * 239))

      expect(described_class.read(path).errors).to eq([])
    end

    it "reports a message over the word cap, naming the actual count" do
      path = write_fragment("1.json",
        valid_entry("message" =>
          "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen " \
          "sixteen seventeen eighteen nineteen twenty twenty-one twenty-two twenty-three " \
          "twenty-four twenty-five twenty-six."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message has 26 words, cap is 25/)
    end

    it "accepts a message at the word cap" do
      path = write_fragment("1.json",
        valid_entry("message" =>
          "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen " \
          "sixteen seventeen eighteen nineteen twenty twenty-one twenty-two twenty-three " \
          "twenty-four twenty-five."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "counts each code span as one word, however many words it wraps" do
      path = write_fragment("1.json",
        valid_entry("message" =>
          "Fix paths like `GET /users/*` on HTTP client spans with one two three four five " \
          "six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "counts code spans joined only by punctuation as separate words" do
      path = write_fragment("1.json",
        valid_entry("message" => ("a".."z").map { |letter| "`#{letter}`" }.join("/") + "."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message has 26 words, cap is 25/)
    end

    it "does not count a dash between words as a word" do
      path = write_fragment("1.json",
        valid_entry("message" =>
          "one two three four five six seven eight nine ten eleven twelve \u2014 thirteen fourteen " \
          "fifteen sixteen seventeen eighteen nineteen twenty twenty-one twenty-two twenty-three " \
          "twenty-four twenty-five."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "reports a lowercase product term, naming the canonical casing" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the appsec rules."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message uses "appsec"; write it as "AppSec"/)
    end

    it "reports every lowercase term in one pass" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the appsec and opentelemetry integrations."))

      expect(described_class.read(path).errors).to contain_exactly(
        /message uses "appsec"; write it as "AppSec"/,
        /message uses "opentelemetry"; write it as "OpenTelemetry"/,
      )
    end

    it "accepts the canonical casing" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the AppSec and OpenTelemetry integrations."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "does not match a lowercase term inside a longer word or casing variant" do
      path = write_fragment("1.json", valid_entry("message" => "Fix OTel-instrumented services and appsecrets."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "does not match a lowercase term inside a code span, where the code fixes the casing" do
      path = write_fragment("1.json",
        valid_entry("message" => "Deprecate the `appsec.track_user_events` setting."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "accepts a waived word cap, still enforcing every other cap" do
      path = write_fragment("1.json",
        valid_entry(
          "message" =>
            "Fix the appsec rules and one two three four five six seven eight nine ten " \
            "eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen " \
            "twenty twenty-one twenty-two twenty-three twenty-four twenty-five.",
          "waive_word_cap" => 40,
        ))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message uses "appsec"; write it as "AppSec"/)
    end

    it "reports a waive field that is not a positive integer" do
      path = write_fragment("1.json", valid_entry("waive_word_cap" => true, "waive_sentence_cap" => "lots"))

      expect(described_class.read(path).errors).to contain_exactly(
        /waive_word_cap must be a positive integer/,
        /waive_sentence_cap must be a positive integer/,
      )
    end

    it "reports a message with more than two sentences" do
      path = write_fragment("1.json", valid_entry("message" => "Add X. It also does Y. Users now get Z."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message has 3 sentences, cap is 2/)
    end

    it "accepts a waived sentence cap" do
      path = write_fragment("1.json",
        valid_entry("message" => "Add X. It also does Y. Users now get Z.", "waive_sentence_cap" => 4))

      expect(described_class.read(path).errors).to eq([])
    end

    it "does not count code spans or dotted abbreviations such as e.g. and U.S. as sentence breaks" do
      path = write_fragment("1.json",
        valid_entry("message" =>
          "Fix `raise \"Stop. Retry.\"` crashes in U.S. regions, e.g. `us-east-1`. Upgrade `bar` to 2.6.5."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "accepts a waived character cap" do
      path = write_fragment("1.json",
        valid_entry("message" => "F" + "a" * 250, "waive_char_cap" => 300))

      expect(described_class.read(path).errors).to eq([])
    end

    it "accepts a message without terminal punctuation" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the crash"))

      expect(described_class.read(path).errors).to eq([])
    end

    it "reports an odd number of backticks as unbalanced code spans" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the `wait_timeout setting."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message has 1 backticks; code spans need an even number/)
    end

    it "reports an empty code span" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the `` setting."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message has an empty code span/)
    end

    it "accepts balanced, non-empty code spans" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the `appsec.track_user_events` setting."))

      expect(described_class.read(path).errors).to eq([])
    end

    it "reports an author without the leading @" do
      path = write_fragment("1.json", valid_entry.merge("author" => "octocat"))

      expect(described_class.read(path).errors)
        .to contain_exactly(/author "octocat" must be a GitHub handle like "@octocat"/)
    end

    it "reports an author containing characters a handle cannot carry" do
      path = write_fragment("1.json", valid_entry.merge("author" => "@octo cat"))

      expect(described_class.read(path).errors)
        .to contain_exactly(/author "@octo cat" must be a GitHub handle/)
    end

    it "reports an author ending in a hyphen" do
      path = write_fragment("1.json", valid_entry.merge("author" => "@octocat-"))

      expect(described_class.read(path).errors)
        .to contain_exactly(/author "@octocat-" must be a GitHub handle/)
    end

    it "reports an author with consecutive hyphens" do
      path = write_fragment("1.json", valid_entry.merge("author" => "@oc--cat"))

      expect(described_class.read(path).errors)
        .to contain_exactly(/author "@oc--cat" must be a GitHub handle/)
    end

    it "reports an author longer than a handle can be" do
      path = write_fragment("1.json", valid_entry.merge("author" => "@#{"a" * 40}"))

      expect(described_class.read(path).errors)
        .to contain_exactly(/must be a GitHub handle/)
    end

    it "accepts an author in @handle form" do
      path = write_fragment("1.json", valid_entry.merge("author" => "@octocat"))

      expect(described_class.read(path).errors).to eq([])
    end

    it "accepts the longest handle GitHub allows" do
      path = write_fragment("1.json", valid_entry.merge("author" => "@#{"a" * 39}"))

      expect(described_class.read(path).errors).to eq([])
    end

    it "reports a PR reference inside the message" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the crash reported in #123."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message references "#123"; the PR number is rendered automatically/)
    end

    it "reports a bare PR mention inside the message" do
      path = write_fragment("1.json", valid_entry("message" => "Fix the crash mentioned in the PR description."))

      expect(described_class.read(path).errors)
        .to contain_exactly(/message references "PR"/)
    end

    it "does not flag PR-sounding words that are not PR references" do
      path = write_fragment("1.json", valid_entry("message" => "Fix `profiler` and `Process.waitall` handling."))

      expect(described_class.read(path).errors).to eq([])
    end
  end

  describe "#to_s" do
    it "renders the product, message, and PR number" do
      fragment = described_class.read(write_fragment("1.json", valid_entry))

      expect(fragment.to_s).to eq("* Tracing: Fix a bug. (#6300)")
    end

    it "renders the author credit when present" do
      fragment = described_class.read(write_fragment("1.json", valid_entry.merge("author" => "@octocat")))

      expect(fragment.to_s).to eq("* Tracing: Fix a bug. (#6300) (@octocat)")
    end
  end

  describe "#delete!" do
    it "deletes the fragment's file" do
      path = write_fragment("1.json", valid_entry)
      fragment = described_class.read(path)

      fragment.delete!

      expect(File.exist?(path)).to be(false)
    end
  end
end

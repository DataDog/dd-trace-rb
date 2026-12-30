# frozen_string_literal: true

require "json"

# One changelog fragment file (unreleased/*.json): the unit of changelog-worthy
# change that a pull request commits alongside its code.
module ReleasePrep
  class Fragment
    TYPES = %w[Added Changed Fixed].freeze
    MESSAGE_LENGTH_CAP = 240
    # Customer-facing product areas.
    PRODUCTS = [
      "Core",
      "SSI",
      "Tracing",
      "Profiling",
      "AppSec",
      "AI Guard",
      "Dynamic Instrumentation",
      "Data Streams",
      "Error Tracking",
      "Open Feature",
      "OpenTelemetry",
    ].freeze
    REQUIRED_FIELDS = %w[type product pull_request message].freeze

    # Customer-facing product names whose casing a changelog message must get
    # right; a lowercase form is a misspelling, not a style preference.
    CANONICAL_CASING = {
      "appsec" => "AppSec",
      "opentelemetry" => "OpenTelemetry",
      "otel" => "OTel",
    }.freeze

    # The renderer appends "(#NNNN)" from the pull_request field, so a PR
    # reference inside the message is either a duplicate of that tail or an
    # internal pointer customers have no use for.
    PR_REFERENCES = /#\d+|\b(?:PR|pull request)\b/i.freeze

    CODE_SPAN = /`[^`]*`/.freeze

    # A GitHub handle, stored with the leading @ (e.g. "@octocat") so the credit
    # line in `to_s` is the value verbatim: one to thirty-nine characters of
    # alphanumerics or single hyphens, never starting or ending with a hyphen.
    AUTHOR_HANDLE = /\A@[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}\z/.freeze

    MESSAGE_SENTENCE_CAP = 2
    MESSAGE_WORD_CAP = 25
    # An optional "waive_<unit>_cap": N field raises that one cap to N for
    # this fragment. A person sets it when they chose the wording, an agent
    # never does (see the write-changelog skill).
    WAIVED_CAP_FIELDS = {"waive_char_cap" => :chars, "waive_sentence_cap" => :sentences, "waive_word_cap" => :words}.freeze

    attr_reader :path, :type, :product, :pull_request, :message, :author

    def self.read(path)
      entry = JSON.parse(File.read(path))
      new(path, entry)
    rescue JSON::ParserError => e
      raise ValidationError, "#{path}: invalid JSON (#{e.message})"
    end

    def initialize(path, entry)
      @path = path
      @entry = entry
      @type = entry["type"]
      @product = entry["product"]
      @pull_request = entry["pull_request"]
      @message = entry["message"]
      @author = entry["author"]
    end

    def pr_number
      pull_request.split("/").last
    end

    def to_s
      credit = (author.to_s == "") ? "" : " (#{author})"
      "* #{product}: #{message} (##{pr_number})#{credit}"
    end

    def delete!
      File.delete(path)
    end

    # Every violation this fragment carries, not just the first: callers
    # report the full list in one pass (see ReleasePrep.validate_fragments!).
    def errors
      errors = []
      REQUIRED_FIELDS.each do |field|
        errors << "#{path}: missing required field #{field.inspect}" if @entry[field].to_s == ""
      end
      errors << "#{path}: type #{@type.inspect} must be one of #{TYPES.inspect}" unless TYPES.include?(@type)
      errors << "#{path}: product #{@product.inspect} must be one of #{PRODUCTS.inspect}" unless PRODUCTS.include?(@product)
      unless pull_request.to_s.match?(%r{\Ahttps://github\.com/DataDog/dd-trace-rb/pull/\d+\z})
        errors << "#{path}: pull_request must be a https://github.com/DataDog/dd-trace-rb/pull/NNNN URL " \
          "(got #{@pull_request.inspect})"
      end
      if author.to_s != "" && !author.to_s.match?(AUTHOR_HANDLE)
        errors << "#{path}: author #{@author.inspect} must be a GitHub handle like \"@octocat\""
      end
      WAIVED_CAP_FIELDS.each_key do |field|
        value = @entry[field]
        next if value.nil?
        unless value.is_a?(Integer) && value.positive?
          errors << "#{path}: #{field} must be a positive integer"
        end
      end
      char_cap = waived_cap("waive_char_cap", MESSAGE_LENGTH_CAP)
      if message.to_s.length > char_cap
        errors << "#{path}: message is #{message.length} characters, cap is #{char_cap} " \
          "(a person may set \"waive_char_cap\": N)"
      end
      sentence_cap = waived_cap("waive_sentence_cap", MESSAGE_SENTENCE_CAP)
      sentences = sentence_count(message.to_s)
      if sentences > sentence_cap
        errors << "#{path}: message has #{sentences} sentences, cap is #{sentence_cap} " \
          "(a person may set \"waive_sentence_cap\": N)"
      end
      word_cap = waived_cap("waive_word_cap", MESSAGE_WORD_CAP)
      words = word_count(message.to_s)
      if words > word_cap
        errors << "#{path}: message has #{words} words, cap is #{word_cap} " \
          "(a person may set \"waive_word_cap\": N)"
      end
      prose = without_code_spans(message.to_s)
      CANONICAL_CASING.each do |term, canonical|
        if prose.match?(%r{\b#{Regexp.escape(term)}\b})
          errors << "#{path}: message uses #{term.inspect}; write it as #{canonical.inspect}"
        end
      end
      backticks = message.to_s.count("`")
      if backticks.odd?
        errors << "#{path}: message has #{backticks} backticks; code spans need an even number"
      end
      errors << "#{path}: message has an empty code span" if message.to_s.include?("``")
      if (reference = message.to_s[PR_REFERENCES])
        errors << "#{path}: message references #{reference.inspect}; the PR number is rendered " \
          "automatically from the pull_request field"
      end
      errors
    end

    private

    # A waive field that fails validation never raises the cap: an invalid
    # value falls back to the default rather than crashing the comparison.
    def waived_cap(field, default)
      value = @entry[field]
      (value.is_a?(Integer) && value.positive?) ? value : default
    end

    # Code spans name identifiers whose casing and punctuation the code itself
    # fixes (e.g. `appsec.track_user_events`), so checks about prose never see
    # inside them.
    def without_code_spans(text)
      text.gsub(CODE_SPAN, "")
    end

    # Each code span is one identifier, so it counts as one word however
    # long the setting name or path inside it, and spans joined only by
    # punctuation (`a`/`b`) count separately. Prose tokens without a letter
    # or digit, such as a dash or the comma after a span, are not words.
    def word_count(text)
      text.scan(CODE_SPAN).size +
        without_code_spans(text).split.count { |token| token.match?(/[[:alnum:]]/) }
    end

    # Code spans and dotted abbreviations (e.g., i.e., U.S.) are neutralized
    # first, so neither paths and version numbers inside `code` nor the
    # periods of an abbreviation split a message into extra sentences.
    def sentence_count(text)
      without_code_spans(text).gsub(/\b(?:[[:alpha:]]\.){2,}/, "").scan(/[.!?]+(?=\s|\z)/).size
    end
  end
end

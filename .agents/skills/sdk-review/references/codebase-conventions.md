# Codebase conventions

Repo-specific idioms: configuration, logging, shared helpers, test patterns, and build tooling. [AGENTS.md](../../../../AGENTS.md) also applies.

**When planning:** take the rules below into account when designing the change.

**When reviewing:** report a finding when the diff matches a rule's `Flag:` line and no `Not when:` applies, or when it has a clear problem in this lens's area that no rule covers (mark it `no rule`). Cite the rule ID and name the helper or pattern to use.

## 1. Configuration and environment

### CONV-1.1: Spell out words in env var constant names, but keep the env var string identical to other Datadog SDKs
- Flag: an abbreviated constant name for an env var (`ENV_..._CTX`), or a new `DD_*` env var string that differs from the one other SDKs already use for the same setting, including expanding an abbreviation (`CTX`) or dropping an `EXPERIMENTAL` prefix.
- Not when: no other SDK defines the setting yet; then follow the product's `DD_<PRODUCT>_*` prefix.
- ❌ `ENV_OTEL_CTX_ENABLED = "DD_TRACE_OTEL_CONTEXT_ENABLED"`
- ✅ `ENV_OTEL_CONTEXT_ENABLED = "DD_TRACE_OTEL_CTX_ENABLED"` (the string other SDKs already read)

## 2. Types

The [write-rbs skill](../../write-rbs/SKILL.md) also applies.

## 3. Files, tests, and the test matrix

### CONV-3.1: Match directory and file names to module names
- Flag: a directory or file whose name is not the snake_case form of its constant, for example a name taken from a wire or endpoint name.
- ❌ `lib/datadog/open_feature/flagevaluation/writer.rb` for `FlagEvaluation::Writer`
- ✅ `lib/datadog/open_feature/flag_evaluation/writer.rb`

### CONV-3.2: Use `instance_double(RealClass)` and real SDK types in specs
- Flag: every string-named double (`double("Writer")`), and every `Struct.new`, `OpenStruct`, or ad hoc class defined in a spec to stand in for a type that this gem or a dependency SDK defines. Report each file.
- ❌ `writer = double("Writer")`
- ✅ `writer = instance_double(Datadog::OpenFeature::FlagEvaluation::Writer)`

### CONV-3.3: Turn the `*-latest` `Matrixfile` entry back on when adding support for a new major version
- Flag: a PR adds support for a new major version of an integration. Its `*-latest` entry in `Matrixfile` stays `❌`. That entry has no version limit, and automation keeps it on the newest release. While it is `❌`, CI does not test the new major.
- Not when: the `❌` is on a Ruby version that the new major does not support.

### CONV-3.4: Regenerate gemfile lockfiles when bumping dependency versions
- Flag: a dependency version bump with no matching `gemfiles/*.lock` updates; regenerate them with `bundle exec rake dependency:all`.

### CONV-3.5: Name shared test matrix groups generically
- Flag: a new `Matrixfile` group named with a product prefix (`appsec-active-record`) when other suites could reuse it.

## 4. Linting

### CONV-4.1: Don't disable or re-enable cops without replacement enforcement
- Flag: a cop disabled for convenience (for example, `Layout/LeadingCommentSpace` for Steep annotations) without equivalent enforcement, or a re-enabled cop that `.standard_todo.yml` deliberately disables. Standard can only disable cops, so `.rubocop.yml` enforces the preferred style.

### CONV-4.2: Treat RuboCop as the full linter
- Flag: tooling, editor configuration, or docs that run only `standardrb` or `rake standard` as the linter; RuboCop runs Standard plus the repo's extra cops.

## 5. Changelog and pull requests

The [write-changelog skill](../../write-changelog/SKILL.md) also applies.

### CONV-5.1: Explain why in the PR description, and spell out customer impact for behaviour changes
- Flag: a PR body without a motivation; one that changes customer-visible behaviour (span resources, setting defaults) without describing the impact; or a PR title, body, or code comment that cites an RFC or ticket ID (for example, `RFC-1113`) as the explanation. Ask for a concrete example of the behaviour instead; the ID cannot stay in the PR text as a substitute.

### CONV-5.2: Squash large transient files inside the branch before merging
- Flag: a branch whose commits add and later remove or rewrite large files (fixtures, generated data). The repo merges with merge commits, so squash the branch itself.

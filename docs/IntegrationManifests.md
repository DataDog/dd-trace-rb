# Integration manifests

An integration manifest (`<name>.manifest.yaml`) is declarative, machine-readable
metadata colocated with an integration's source code. It describes what Datadog
instruments so catalog tooling can inspect supported integrations without parsing
tracer code. Manifests have no effect at runtime and are not loaded by the gem.

Example manifest for `redis` (`lib/datadog/tracing/contrib/redis/redis.manifest.yaml`):

```yaml
_v: 1
name: redis
display_name: Redis
description: Instruments Redis and RedisClient commands and pipelines to create client database spans.
packages:
- name: redis
- name: redis-client
category:
- db.client
systems:
- redis
creation_date: '2016-12-06'
```

## Schema and legal values

The [Integration Manifest v1 JSON Schema][schema] defines the shared contract
across Datadog tracing libraries. Tools and agents can fetch the raw JSON Schema
directly from:

```text
https://raw.githubusercontent.com/DataDog/schema/main/integration-manifest/v1/manifest.schema.json
```

See the [schema README][schema-readme] for versioning policy and instructions on
proposing new vocabulary values.

All eight fields below are required. Unknown top-level fields and unknown fields
inside `packages` entries are rejected. Keep fields in this order:

| Field | Meaning and constraints |
| --- | --- |
| `_v` | Schema version. Always integer `1`. |
| `name` | Canonical registered integration name (`register_as` in Ruby). Must match `properties.name.pattern` in the schema. |
| `display_name` | Established spelling and capitalization of the library, framework, or technology (1 to 80 characters), for example `Rack`, `Redis`, or `gRPC`. |
| `description` | One concise sentence (typically starting with "Instruments", roughly 15 to 25 words) summarizing only the behavior Datadog instruments. Describe optional product behavior as optional; avoid listing individual wrapped methods or uninstrumented library features. |
| `packages` | Sorted list of upstream RubyGem bindings (`- name: <gem>`) that activate the integration. Use `[]` when no upstream gem activates it (for example, Ruby standard library integrations). Version constraints are outside v1. |
| `category` | Sorted, non-empty list of distinct admitted category strings from `properties.category.items.enum`. Use `other` on its own only when no listed category applies. |
| `systems` | Sorted list of distinct admitted concrete system identities from `properties.systems.items.enum`. Use `[]` when the backend is selected at runtime (for example, generic HTTP clients and web frameworks). |
| `creation_date` | Quoted `'YYYY-MM-DD'` author date of the first commit that added working Datadog instrumentation, established from Git history. Must not be in the future. |

Always fetch and read the [v1 schema][schema] before choosing `category` or
`systems` values:

- **`category`**: Follow `x-category-applicability` and `x-category-definitions`
  under `properties.category`. Publish distinct customer-facing capabilities
  directly instrumented by the code; transport, serialization, propagation, or
  tagging beneath a more specific operation does not add extra categories.
- **`systems`**: Follow `x-system-applicability` and `x-system-definitions` under
  `properties.systems`. Publish only statically bounded systems, providers,
  services, protocols, or platforms admitted by that vocabulary. Do not infer
  values from span names, tags, or gem names alone.
- **Ordering**: `category` and `systems` are unordered sets. Sort entries
  alphabetically for consistent serialization; array position carries no semantic
  priority.
- **New values**: Never invent an unlisted value. If no existing value fits, open
  a pull request following [Proposing a value][propose-value] in `DataDog/schema`.

## Ruby identity and file placement

Each manifest is named `<name>.manifest.yaml` and lives beside its integration
source under `lib/datadog/<product>/contrib/`. For example, the Rack manifest
lives at `lib/datadog/tracing/contrib/rack/rack.manifest.yaml`.

The unit of a manifest is a registered integration name (`register_as`), rather
than a directory or Ruby constant. When the same name is registered by multiple
products (Tracing, App and API Protection, AI Guard), they share one manifest
placed with the first registration in that product order. Its `description` may
summarize optional product behavior, keeping in mind that supported library
versions and activation conditions can differ across products.

## Authoring and validating a manifest

Whether authoring a manifest by hand or with a coding agent:

1. **Fetch the public schema** ([`manifest.schema.json`][schema-raw]) to check
   the current `category` and `systems` enums, applicability rules, and
   definitions.
2. **Inspect the integration source** in this repository:
   - Check `register_as` declarations across product `contrib/` directories for
     `name` and file placement.
   - Check activation checks (such as `Gem.loaded_specs` lookups) for `packages`.
   - Check patchers, middleware, settings, and specs so `description`, `category`,
     and `systems` reflect only what Datadog actually instruments.
3. **Determine `creation_date` from Git history** (the first commit that added
   working instrumentation, rather than the date the manifest file is written):

   ```bash
   git --no-pager log --follow --diff-filter=A --date=short --format='%H %ad %s' -- lib/datadog/tracing/contrib/<integration>/
   ```

   If the oldest result only moves or renames files, repeat the command with the
   earlier path until you reach the commit that added working instrumentation.
4. **Validate against the public v1 JSON Schema (Draft-07)** using a validator
   already available in your environment or editor (for example, associating
   `*.manifest.yaml` with the [raw schema URL][schema-raw] in your editor's YAML
   or JSON Schema settings), or check the parsed YAML directly against the schema's required
   fields, regex patterns, `additionalProperties: false`, `other`-exclusivity,
   and `items.enum` lists. Confirm manually that `creation_date` is not in the
   future and that every field matches the current integration source.

## Maintaining a manifest

Most changes to an existing integration leave its manifest unchanged. Bug fixes,
refactors, new tags, configuration options, and supported-version bumps do not
require manifest edits. Update the manifest in the same pull request only when:

- Activating gems change (update `packages`).
- The integration starts or stops instrumenting a kind of operation (add or
  remove a `category`).
- The integration adds or drops dedicated support for a concrete backend or
  provider (add or remove a `systems` entry).
- `description` no longer matches what the integration instruments.
- The integration is renamed (update `name` and `display_name`).

Never change `creation_date` on an existing manifest unless correcting an
inaccurate date with Git history evidence. When an integration is removed, delete
its manifest along with the rest of its directory.

[schema]: https://github.com/DataDog/schema/blob/main/integration-manifest/v1/manifest.schema.json
[schema-raw]: https://raw.githubusercontent.com/DataDog/schema/main/integration-manifest/v1/manifest.schema.json
[schema-readme]: https://github.com/DataDog/schema/blob/main/integration-manifest/README.md
[propose-value]: https://github.com/DataDog/schema/blob/main/integration-manifest/README.md#proposing-a-value

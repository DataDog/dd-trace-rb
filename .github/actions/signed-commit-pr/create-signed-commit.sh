#!/bin/sh
# Creates a GitHub-signed commit of the staged changes on the scratch branch
# and writes its hash to $GITHUB_OUTPUT as commit-hash. Reads GH_TOKEN, REPO,
# SCRATCH, SCRATCH_HEAD and COMMIT_MESSAGE from the environment.
#
# Failed attempts are retried because GitHub's API frontends return transient
# 502/504 responses
# (https://github.com/DataDog/dd-trace-rb/actions/runs/43656277577).
# Such a response can arrive after GitHub applied the mutation.
# createCommitOnBranch aborts a mutation that deletes a missing path. A replay
# of an applied mutation with deletions would therefore fail. After each
# failed attempt, the script re-reads the scratch head instead. A moved head
# whose tree matches the staged tree becomes the commit. A moved head whose
# tree cannot be read is checked again after each later backoff. No attempt
# replays onto such a head.

set -eu

max_attempts=3
backoff_seconds=30
read_retry_seconds=10

# Reports the error message $1 and exits with status 1.
fail() {
  echo "$1" >&2
  exit 1
}

# Succeeds when $1 is a full hexadecimal git object SHA.
is_sha() {
  case "$1" in
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "${#1}" -eq 40 ]
}

# Prints the SHA that the jq filter $2 selects from the API response for the
# path $1. A failed request is retried. Its output is discarded because gh
# writes the error body to stdout.
fetch_sha() {
  read_attempt=1
  while [ "$read_attempt" -le "$max_attempts" ]; do
    if response="$(gh api "$1" --jq "$2")"; then
      if is_sha "$response"; then
        echo "$response"
        return 0
      fi
      echo "The response for $1 does not contain a SHA." >&2
      return 1
    fi
    read_attempt=$((read_attempt + 1))
    if [ "$read_attempt" -le "$max_attempts" ]; then
      sleep "$read_retry_seconds"
    fi
  done
  return 1
}

# Prints match, mismatch or unreadable for the tree of the commit $1 compared
# with the staged tree.
tree_verdict() {
  if ! commit_tree="$(fetch_sha "repos/$REPO/git/commits/$1" .tree.sha)"; then
    echo unreadable
  elif [ "$commit_tree" = "$staged_tree" ]; then
    echo match
  else
    echo mismatch
  fi
}

# git quotes a path containing a double quote, a backslash or a control
# character, and the quoted form does not name the file.
reject_quoted_path() {
  case "$1" in
    '"'*) fail "The staged path $1 contains a character that git quotes." ;;
  esac
}

[ -n "$COMMIT_MESSAGE" ] || fail "The commit message is empty."
is_sha "$SCRATCH_HEAD" || fail "The scratch head is not a SHA."

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

staged_tree="$(git write-tree)"
git -c core.quotePath=false diff --cached --no-renames --name-only \
  --diff-filter=d > "$work_dir/added"
git -c core.quotePath=false diff --cached --no-renames --name-only \
  --diff-filter=D > "$work_dir/deleted"

: > "$work_dir/additions.jsonl"
while IFS= read -r path; do
  reject_quoted_path "$path"
  git cat-file blob ":0:$path" > "$work_dir/blob"
  base64 -w0 "$work_dir/blob" > "$work_dir/blob.base64"
  jq -Rsc --arg path "$path" '{path: $path, contents: .}' \
    "$work_dir/blob.base64" >> "$work_dir/additions.jsonl"
done < "$work_dir/added"

: > "$work_dir/deletions.jsonl"
while IFS= read -r path; do
  reject_quoted_path "$path"
  jq -nc --arg path "$path" '{path: $path}' >> "$work_dir/deletions.jsonl"
done < "$work_dir/deleted"

jq -n \
  --arg repo "$REPO" \
  --arg branch "$SCRATCH" \
  --arg message "$COMMIT_MESSAGE" \
  --slurpfile additions "$work_dir/additions.jsonl" \
  --slurpfile deletions "$work_dir/deletions.jsonl" \
  '{
    query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
    variables: {
      input: {
        branch: {repositoryNameWithOwner: $repo, branchName: $branch},
        message: ($message | split("\n") | {headline: .[0], body: (.[1:] | join("\n"))}),
        fileChanges: {additions: $additions, deletions: $deletions}
      }
    }
  }' > "$work_dir/request-template.json"

expected_head="$SCRATCH_HEAD"
unverified_head=""
commit=""
attempt=1
while [ "$attempt" -le "$max_attempts" ]; do
  if [ -z "$unverified_head" ]; then
    jq --arg head "$expected_head" '.variables.input.expectedHeadOid = $head' \
      "$work_dir/request-template.json" > "$work_dir/request.json"
    if response="$(gh api graphql --input "$work_dir/request.json" \
          --jq .data.createCommitOnBranch.commit.oid)"; then
      is_sha "$response" ||
        fail "The createCommitOnBranch response does not contain a commit SHA."
      commit="$response"
      break
    fi
    echo "Attempt $attempt of $max_attempts failed."
  fi

  sleep "$backoff_seconds"
  head="$(fetch_sha "repos/$REPO/git/ref/heads/$SCRATCH" .object.sha)" ||
    fail "Could not read the head of $SCRATCH."
  if [ "$head" != "$expected_head" ] || [ -n "$unverified_head" ]; then
    verdict="$(tree_verdict "$head")"
    case "$verdict" in
      match)
        echo "The scratch head $head contains the staged changes; using it."
        commit="$head"
        break
        ;;
      unreadable)
        echo "Could not read the tree of $head."
        unverified_head="$head"
        ;;
      mismatch)
        echo "The scratch head $head does not contain the staged changes."
        unverified_head=""
        ;;
    esac
    expected_head="$head"
  fi
  attempt=$((attempt + 1))
done

[ -n "$commit" ] || fail "No commit was created after $max_attempts attempts."
echo "commit-hash=$commit" >> "$GITHUB_OUTPUT"

#!/bin/bash
set -euo pipefail

# Guards against pinning .github/workflows/system-tests.yml to a DataDog/system-tests
# commit that hasn't actually been merged to its default branch yet.
#
# This may happen if `uses:`/`ref:` pins in
# system-tests.yml are hand-edited to point to a branch for testing
# a work-in-progress change and are not repointed to master prior to
# merging a PR.

TARGET=".github/workflows/system-tests.yml"
SYSTEM_TESTS_REPO="DataDog/system-tests"
UPDATE_INSTRUCTIONS="update the commit SHAs with the Update System Tests workflow"
token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

if [[ -z "${token}" ]]; then
  echo "Error: neither GH_TOKEN nor GITHUB_TOKEN environment variables are set"
  exit 1
fi

# Prints the first match of an extended regular expression in TARGET, and
# prints nothing when no line matches. Fails when grep reports an error.
first_match() {
  grep -m 1 -oE "$1" "${TARGET}" || [[ $? -eq 1 ]]
}

# Writes the response body of a GitHub API GET request to api_response and
# prints the HTTP status code, which curl reports as 000 when no HTTP response
# arrived.
github_api() {
  curl -fsSL --retry 5 --retry-delay 2 \
    -o "${api_response}" -w '%{http_code}' \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${token}" \
    "$1"
}

report_github_api_failure_and_exit() {
  local request_description="$1"
  local curl_status="$2"
  local http_status="$3"
  if [[ "${curl_status}" -eq 22 ]]; then
    echo "Error: GitHub API request for ${request_description} failed with HTTP status ${http_status}"
  elif [[ "${http_status}" == "000" ]]; then
    echo "Error: GitHub API request for ${request_description} received no HTTP response"
  else
    echo "Error: GitHub API request for ${request_description} failed with curl exit status ${curl_status}"
  fi
  exit 1
}

if [[ ! -f "${TARGET}" ]]; then
  echo "Error: ${TARGET} not found"
  exit 1
fi

uses_reference=$(first_match 'DataDog/system-tests/\.github/workflows/system-tests\.yml@[0-9a-f]{40}')
ref_line=$(first_match '^[[:space:]]*ref:[[:space:]]*[0-9a-f]{40}')
uses_sha="${uses_reference##*@}"
ref_sha="${ref_line: -40}"

if [[ -z "${uses_sha}" ]]; then
  echo "::error file=${TARGET}::No uses: line references the ${SYSTEM_TESTS_REPO} reusable workflow at a commit SHA"
  exit 1
fi

if [[ -z "${ref_sha}" ]]; then
  echo "::error file=${TARGET}::No ref: line contains a commit SHA"
  exit 1
fi

if [[ "${uses_sha}" != "${ref_sha}" ]]; then
  echo "::error file=${TARGET}::The uses: commit SHA ${uses_sha} differs from the ref: commit SHA ${ref_sha}; ${UPDATE_INSTRUCTIONS}"
  exit 1
fi

sha="${uses_sha}"
echo "Checking that ${SYSTEM_TESTS_REPO}@${sha} is merged..."

api_response=$(mktemp)
trap 'rm -f "${api_response}"' EXIT

http_status=$(github_api "https://api.github.com/repos/${SYSTEM_TESTS_REPO}") ||
  report_github_api_failure_and_exit "the ${SYSTEM_TESTS_REPO} repository" "$?" "${http_status}"

default_branch=$(jq -r '.default_branch' "${api_response}")

if [[ -z "${default_branch}" || "${default_branch}" == "null" ]]; then
  echo "Error: could not resolve the default branch for ${SYSTEM_TESTS_REPO}"
  exit 1
fi

http_status=$(github_api "https://api.github.com/repos/${SYSTEM_TESTS_REPO}/compare/${default_branch}...${sha}") || {
  curl_status=$?
  # The preceding request resolved the repository and its default branch, so
  # HTTP 404 from the comparison means that the commit does not exist.
  if [[ "${curl_status}" -eq 22 && "${http_status}" == "404" ]]; then
    echo "::error file=${TARGET}::Commit ${sha} does not exist in ${SYSTEM_TESTS_REPO}; ${UPDATE_INSTRUCTIONS}"
    exit 1
  fi
  report_github_api_failure_and_exit "the comparison of ${default_branch} with ${sha}" "${curl_status}" "${http_status}"
}

status=$(jq -r '.status' "${api_response}")

# "identical" or "behind" both mean the pinned commit is already an ancestor
# of (i.e. merged into) the default branch. "ahead" or "diverged" mean it is
# not: the pin references history that the default branch does not contain.
case "${status}" in
  identical | behind) ;;
  ahead | diverged)
    echo "::error file=${TARGET}::Commit ${sha} is not merged into ${SYSTEM_TESTS_REPO} ${default_branch}; ${UPDATE_INSTRUCTIONS}"
    exit 1
    ;;
  *)
    echo "Error: GitHub compare API returned unrecognized status '${status}'"
    exit 1
    ;;
esac

echo "OK: ${sha} is merged into ${SYSTEM_TESTS_REPO}@${default_branch} (status: ${status})"

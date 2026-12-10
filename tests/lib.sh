#!/usr/bin/env bash
# Shared helpers for the action tests. Source it, define test_* functions, then call run_tests.
#
# Every test gets a fresh TEST_TMP with:
#   bin/curl   a stub answering the registry tag list from registry/<image>.json (see stub_registry)
#   origin.git a bare repository standing in for the GitHub repository
#   work       a clone of it, the checkout the action runs in (the test's working directory)
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
export REPO_ROOT
CURRENT_TEST=""

fail() {
  echo "FAIL ${CURRENT_TEST}: $*" >&2
  exit 1
}

assert_eq() {
  [[ "$1" == "$2" ]] || fail "$3: got '$1', want '$2'"
}

assert_contains() {
  [[ "$1" == *"$2"* ]] || fail "$3: '$1' lacks '$2'"
}

# stub_registry <image> <tag>...: the registry lists these tags for the image.
stub_registry() {
  local image="$1"
  shift
  mkdir -p "${TEST_TMP}/registry"
  printf '%s\n' "$@" | jq -R . | jq -s '{tags: .}' > "${TEST_TMP}/registry/${image}.json"
}

# curl_calls: how many times the registry was asked.
curl_calls() {
  wc -l < "${TEST_TMP}/curl.log" | tr -d ' '
}

# commit_files <branch> <message>: commit the work tree's current content and push it to origin.
commit_files() {
  git add -A >/dev/null
  git commit -q -m "$2"
  git push -q origin "HEAD:refs/heads/$1"
  git rev-parse HEAD
}

# target_file <path>: a file of origin's argocd branch; fails the command if it is absent.
target_file() {
  git --git-dir="${TEST_TMP}/origin.git" show "refs/heads/argocd:$1"
}

# target_paths: every path on origin's argocd branch.
target_paths() {
  git --git-dir="${TEST_TMP}/origin.git" ls-tree -r --name-only refs/heads/argocd 2>/dev/null || true
}

# target_commits: number of commits on origin's argocd branch (0 if it does not exist).
target_commits() {
  git --git-dir="${TEST_TMP}/origin.git" rev-list --count refs/heads/argocd 2>/dev/null || echo 0
}

setup_test() {
  TEST_TMP="$(mktemp -d)"
  export TEST_TMP
  mkdir -p "${TEST_TMP}/bin"
  : > "${TEST_TMP}/curl.log"
  cat > "${TEST_TMP}/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Registry stub: the last argument is the URL .../v2/<repository>/<image>/tags/list
url="${!#}"
echo "${url}" >> "${TEST_TMP}/curl.log"
image="$(basename "$(dirname "$(dirname "${url}")")")"
file="${TEST_TMP}/registry/${image}.json"
[ -f "${file}" ] || exit 22
cat "${file}"
STUB
  chmod +x "${TEST_TMP}/bin/curl"
  export PATH="${TEST_TMP}/bin:${PATH}"

  git init -q --bare -b main "${TEST_TMP}/origin.git"
  git clone -q "${TEST_TMP}/origin.git" "${TEST_TMP}/work" 2>/dev/null
  cd "${TEST_TMP}/work"
  git config user.name test
  git config user.email test@example.com
  git checkout -q -b main

  export GITHUB_OUTPUT="${TEST_TMP}/output"
  : > "${GITHUB_OUTPUT}"
  export GITHUB_REPOSITORY="acme/site"
  export GITHUB_REF_NAME="main"
  unset GITHUB_HEAD_REF
  # The registry stub checks no credentials, so the password stays empty.
  export REGISTRY="registry.example.com" REGISTRY_USERNAME="test-user" REGISTRY_PASSWORD=""
  export INPUT_REPOSITORY=""
}

teardown_test() {
  cd "${REPO_ROOT}"
  rm -rf "${TEST_TMP}"
}

# output <name>: the value the action wrote to GITHUB_OUTPUT (the last one wins).
output() {
  { grep "^$1=" "${GITHUB_OUTPUT}" || true; } | tail -n 1 | cut -d= -f2-
}

# run_tests: run every function named test_* of the calling file, each in a subshell with its own
# TEST_TMP. Optional arguments select tests by name.
run_tests() {
  local tests t rc=0
  if (($#)); then
    tests="$*"
  else
    tests="$(declare -F | awk '{print $3}' | grep '^test_' || true)"
  fi
  local status
  for t in ${tests}; do
    # A plain subshell, not the condition of an `if`: there errexit would be off inside the test,
    # and a failing command in it would go unnoticed.
    set +e
    (
      set -e
      CURRENT_TEST="${t}"
      setup_test
      trap teardown_test EXIT
      "${t}"
    )
    status=$?
    set -e
    if [[ "${status}" == "0" ]]; then
      echo "PASS ${t}"
    else
      echo "FAIL ${t} (exit ${status})" >&2
      rc=1
    fi
  done
  return "${rc}"
}

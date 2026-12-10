#!/usr/bin/env bash
# Helpers for the argocd branch mode tests: sources the script under test and stands in for the
# GitHub API calls it makes (compare, branch creation, commit) with the local bare repository.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=../update-image-tags/argocd-branch.sh
source "${REPO_ROOT}/update-image-tags/argocd-branch.sh"

ORIGIN_GIT() { git --git-dir="${TEST_TMP}/origin.git" "$@"; }

# stub_create_branch: what ensure_target_branch does through the REST API.
stub_create_branch() {
  local d="${TEST_TMP}/create"
  rm -rf "${d}"
  git init -q -b argocd "${d}"
  echo "Written by CI." > "${d}/README.md"
  git -C "${d}" add -A
  git -C "${d}" -c user.name=ci -c user.email=ci@example.com commit -q -m "init"
  git -C "${d}" push -q "${TEST_TMP}/origin.git" argocd
}

# stub_commit <headline> <add-root> <deletions-file> <expected-head>: createCommitOnBranch.
# Exit 3 when the branch head is not <expected-head>, 4 when STUB_REJECT=forbidden.
stub_commit() {
  local head d p
  echo "$1" >> "${TEST_TMP}/commits.log"
  [[ "${STUB_REJECT:-}" != "forbidden" ]] || return 4
  head="$(ORIGIN_GIT rev-parse -q --verify refs/heads/argocd)"
  [[ "${head}" == "$4" ]] || return 3
  d="$(mktemp -d -p "${TEST_TMP}")"
  git clone -q -b argocd "${TEST_TMP}/origin.git" "${d}/c" 2>/dev/null
  cp -a "$2/." "${d}/c/"
  while read -r p; do
    [[ -z "${p}" ]] || rm -f "${d}/c/${p}"
  done < "$3"
  git -C "${d}/c" add -A
  git -C "${d}/c" -c user.name=ci -c user.email=ci@example.com commit -q -m "$1"
  git -C "${d}/c" push -q origin argocd
  git -C "${d}/c" rev-parse HEAD
}

# commit_attempts: how many times the script tried to commit to the argocd branch.
commit_attempts() {
  if [[ -f "${TEST_TMP}/commits.log" ]]; then wc -l < "${TEST_TMP}/commits.log" | tr -d ' '; else echo 0; fi
}

# write_repo <overlay> [argocdBranch]: apps.yaml with one app "web" and its values file.
write_repo() {
  mkdir -p "k8s/$1/values"
  {
    echo "namespace: site"
    [[ -z "${2:-}" ]] || echo "argocdBranch: $2"
    printf 'apps:\n  - name: web\n    chart: frontend\n    valuesFile: values/web.yaml\n'
  } > "k8s/$1/apps.yaml"
  printf 'web:\n  image:\n    repository: registry.example.com/site/web\n    tag: seed-1\nreplicas: 2\n' \
    > "k8s/$1/values/web.yaml"
}

# use_stubs: route the script's API calls to the stubs above, and set the inputs of a plain run.
use_stubs() {
  export PUBLISH_CMD=stub_commit CREATE_BRANCH_CMD=stub_create_branch COMPARE_CMD=stub_compare
  export IMAGE_NAMES="web" VALUES_FILE="values/web.yaml" UPDATE_PRODUCTION="false" RETRY_SLEEP_MAX=0
  COMPARE_STATUS="ahead"
}
stub_compare() {
  echo "$1 $2" > "${TEST_TMP}/compare.args"
  [[ "${COMPARE_STATUS}" != "error" ]] || { echo "gh: Bad Gateway (HTTP 502)" >&2; return 1; }
  [[ "${COMPARE_STATUS}" != "unknown" ]] || { echo "gh: Not Found (HTTP 404)" >&2; return 1; }
  echo "${COMPARE_STATUS}"
}

# push_source <branch> <message>: commit and push the work tree, and make it this run's commit.
push_source() {
  GITHUB_SHA="$(commit_files "$1" "$2")"
  export GITHUB_SHA GITHUB_REF_NAME="$1"
}

# built_tag <prefix>: a registry tag built from this run's commit.
built_tag() {
  echo "$1-20260102T120000-${GITHUB_SHA:0:7}"
}

# seed_target <dir> <sourceCommit> [tag]: an argocd branch holding <dir> with one copied file
# (replicas 2, the given tag or prev-1) and its state. Replaces the branch.
seed_target() {
  local d="${TEST_TMP}/seed"
  rm -rf "${d}"
  git init -q -b argocd "${d}"
  mkdir -p "${d}/$1/values"
  printf 'web:\n  image:\n    repository: registry.example.com/site/web\n    tag: %s\nreplicas: 2\n' "${3:-prev-1}" \
    > "${d}/$1/values/web.yaml"
  printf 'sourceBranch: main\nsourceCommit: %s\ntagPaths:\n  values/web.yaml:\n    - web.image.tag\n' "$2" \
    > "${d}/$1/.argocd-branch.yaml"
  git -C "${d}" add -A
  git -C "${d}" -c user.name=ci -c user.email=ci@example.com commit -q -m seed
  git -C "${d}" push -q -f "${TEST_TMP}/origin.git" argocd
}

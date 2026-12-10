#!/usr/bin/env bash
# The whole branch mode run: create the branch, publish a directory, retry, prune.
source "$(dirname "${BASH_SOURCE[0]}")/lib-branch.sh"

OLD=1111111111111111111111111111111111111111

test_publish_first_run_creates_dir() {
  use_stubs; write_repo staging true; push_source main first
  stub_registry web "$(built_tag main)"
  main >/dev/null
  assert_eq "$(target_file staging/values/web.yaml | yq e '.web.image.tag' -)" "$(built_tag main)" "tag"
  assert_eq "$(target_file staging/.argocd-branch.yaml | yq e '.sourceCommit' -)" "${GITHUB_SHA}" "state"
  target_file README.md >/dev/null || fail "the new branch has no README"
  ! target_paths | grep -q 'apps.yaml' || fail "apps.yaml was copied"
  assert_eq "$(output updated)" "true" "updated"
  assert_eq "$(output commit-sha)" "$(ORIGIN_GIT rev-parse refs/heads/argocd)" "commit-sha"
  # The working branch got no commit from CI.
  assert_eq "$(ORIGIN_GIT rev-parse refs/heads/main)" "${GITHUB_SHA}" "main"
  assert_eq "$(ORIGIN_GIT log -1 --format=%s refs/heads/argocd)" "deploy(staging): main@${GITHUB_SHA:0:7}" "headline"
}

test_publish_no_change_no_commit() {
  use_stubs; write_repo staging true; push_source main first
  stub_registry web "$(built_tag main)"
  main >/dev/null
  local before
  before="$(target_commits)"
  : > "${GITHUB_OUTPUT}"
  main >/dev/null
  assert_eq "$(target_commits)" "${before}" "commits on argocd"
  assert_eq "$(output updated)" "false" "updated"
}

test_publish_deletes_removed_app_file() {
  use_stubs; write_repo staging true
  printf '  - name: api\n    chart: frontend\n    valuesFile: values/api.yaml\n' >> k8s/staging/apps.yaml
  printf 'api: {}\n' > k8s/staging/values/api.yaml
  push_source main "two apps"
  stub_registry web main-20260101T120000-0000000
  main >/dev/null
  target_file staging/values/api.yaml >/dev/null || fail "api.yaml was not published"
  write_repo staging true
  rm k8s/staging/values/api.yaml
  push_source main "one app"
  main >/dev/null
  ! target_file staging/values/api.yaml >/dev/null 2>&1 || fail "api.yaml is still on argocd"
  target_file staging/values/web.yaml >/dev/null || fail "web.yaml is gone"
}

# Another environment commits between this run's fetch and its commit: the first attempt is
# rejected (the head moved), the second succeeds, and both directories are intact.
test_publish_retries_on_moved_head() {
  use_stubs; write_repo staging true; push_source main first
  stub_registry web "$(built_tag main)"
  stub_create_branch
  racing_commit() {
    if [[ ! -f "${TEST_TMP}/raced" ]]; then
      touch "${TEST_TMP}/raced"
      local add="${TEST_TMP}/race-add" del="${TEST_TMP}/race-del"
      mkdir -p "${add}/production/values"
      echo "other: environment" > "${add}/production/values/web.yaml"
      : > "${del}"
      stub_commit "deploy(production): other" "${add}" "${del}" "$(ORIGIN_GIT rev-parse refs/heads/argocd)" >/dev/null
    fi
    stub_commit "$@"
  }
  export PUBLISH_CMD=racing_commit
  main >/dev/null
  assert_eq "$(target_file staging/values/web.yaml | yq e '.web.image.tag' -)" "$(built_tag main)" "staging"
  assert_eq "$(target_file production/values/web.yaml)" "other: environment" "production"
  assert_eq "$(output updated)" "true" "updated"
}

test_publish_gives_up_after_five() {
  use_stubs; write_repo staging true; push_source main first
  stub_registry web "$(built_tag main)"
  always_moved() { echo "$1" >> "${TEST_TMP}/commits.log"; return 3; }
  export PUBLISH_CMD=always_moved
  local msg
  if msg="$(main 2>&1)"; then fail "succeeded although every commit was rejected"; fi
  assert_eq "$(commit_attempts)" "5" "attempts"
  assert_contains "${msg}" "::error::" "error message"
}

test_publish_rejected_explains_token() {
  use_stubs; write_repo staging true; push_source main first
  stub_registry web "$(built_tag main)"
  export STUB_REJECT=forbidden
  local msg
  if msg="$(main 2>&1)"; then fail "succeeded although the push was refused"; fi
  assert_contains "${msg}" "token" "error message names the token input"
  assert_eq "$(commit_attempts)" "1" "attempts (no retry on a refusal)"
}

test_guard_behind_publishes_nothing() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}" newer-2
  stub_registry web "$(built_tag main)"
  COMPARE_STATUS="behind"
  local before
  before="$(target_commits)"
  main >/dev/null
  assert_eq "$(target_commits)" "${before}" "commits on argocd"
  assert_eq "$(target_file staging/values/web.yaml | yq e '.web.image.tag' -)" "newer-2" "the newer copy"
  assert_eq "$(output updated)" "false" "updated"
}

# publish_preview <branch>: a first run for a feature branch.
publish_preview() {
  git checkout -q -B "$1"
  write_repo feature true
  push_source "$1" "work on $1"
  main >/dev/null
}

test_prune_removes_dir_of_deleted_branch() {
  use_stubs
  stub_registry web main-20260101T120000-0000000
  publish_preview feature/gone
  publish_preview feature/alive
  ORIGIN_GIT update-ref -d refs/heads/feature/gone
  main >/dev/null
  ! target_paths | grep -q '^branches/feature-gone/' || fail "the deleted branch's directory is still there"
  target_file branches/feature-alive/values/web.yaml >/dev/null || fail "the live branch's directory is gone"
}

test_prune_keeps_dir_of_live_branch() {
  use_stubs
  stub_registry web main-20260101T120000-0000000
  publish_preview feature/one
  publish_preview feature/two
  main >/dev/null
  target_file branches/feature-one/values/web.yaml >/dev/null || fail "feature/one's directory was pruned"
}

test_prune_failure_is_warning() {
  use_stubs
  stub_registry web main-20260101T120000-0000000
  publish_preview feature/gone
  publish_preview feature/alive
  ORIGIN_GIT update-ref -d refs/heads/feature/gone
  # The directory's own publish finds nothing to change, so the only commit attempted is the prune.
  export STUB_REJECT=forbidden
  local msg
  msg="$(main 2>&1)" || fail "a failed prune failed the run"
  assert_contains "${msg}" "::warning::" "warning"
}

test_unmapped_branch_is_skipped() {
  use_stubs; write_repo staging true; push_source release/1 first
  main >/dev/null
  assert_eq "$(target_commits)" "0" "commits on argocd"
  assert_eq "$(output updated)" "false" "updated"
}

run_tests "$@"

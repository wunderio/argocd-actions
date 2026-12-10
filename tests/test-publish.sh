#!/usr/bin/env bash
# The whole branch mode run: create the branch, publish a directory, retry, prune.
source "$(dirname "${BASH_SOURCE[0]}")/lib-branch.sh"

OLD=1111111111111111111111111111111111111111

test_publish_first_run_creates_dir() {
  use_stubs; write_repo staging true
  mkdir -p k8s/staging/secrets
  echo "kind: Secret" > k8s/staging/secrets/db.sops.yaml
  push_source main first
  stub_registry web "$(built_tag main)"
  main >/dev/null
  assert_eq "$(target_file staging/values/web.yaml | yq e '.web.image.tag' -)" "$(built_tag main)" "tag"
  assert_eq "$(target_file staging/.argocd-branch.yaml | yq e '.sourceCommit' -)" "${GITHUB_SHA}" "state"
  target_file README.md >/dev/null || fail "the new branch has no README"
  ! target_paths | grep -q 'apps.yaml' || fail "apps.yaml was copied"
  ! target_paths | grep -q 'secrets' || fail "secrets were copied"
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
  ! target_paths | grep -q '^branches/feature-gone-14fb2095/' || fail "the deleted branch's directory is still there"
  target_file branches/feature-alive-d72f97f5/values/web.yaml >/dev/null || fail "the live branch's directory is gone"
}

test_prune_keeps_dir_of_live_branch() {
  use_stubs
  stub_registry web main-20260101T120000-0000000
  publish_preview feature/one
  publish_preview feature/two
  main >/dev/null
  target_file branches/feature-one-13348f8d/values/web.yaml >/dev/null || fail "feature/one's directory was pruned"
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

# The same directory changes between this run's fetch and its commit (someone pinned a tag): the
# retry must build from the refreshed branch, so the pinned tag survives a push that builds nothing.
test_retry_rebuilds_from_the_refreshed_branch() {
  use_stubs; write_repo staging true
  yq e -i '.replicas = 3' k8s/staging/values/web.yaml
  push_source main "more replicas"
  seed_target staging "${OLD}" prev-1
  stub_registry web main-20260101T120000-0000000
  pinning_commit() {
    if [[ ! -f "${TEST_TMP}/raced" ]]; then
      touch "${TEST_TMP}/raced"
      seed_target staging "${OLD}" pinned-9
    fi
    stub_commit "$@"
  }
  export PUBLISH_CMD=pinning_commit
  main >/dev/null
  assert_eq "$(target_file staging/values/web.yaml | yq e '.web.image.tag' -)" "pinned-9" "pinned tag"
  assert_eq "$(target_file staging/values/web.yaml | yq e '.replicas' -)" "3" "values"
}

# Two branches whose names differ only in case have directories of their own: deleting one of them
# prunes its directory and leaves the other's.
test_prune_tells_similar_branches_apart() {
  use_stubs
  stub_registry web main-20260101T120000-0000000
  publish_preview feature/a-b
  publish_preview feature/A-b
  publish_preview feature/other
  ORIGIN_GIT update-ref -d refs/heads/feature/A-b
  main >/dev/null
  target_file branches/feature-a-b-10b80f5c/values/web.yaml >/dev/null || fail "the live branch's directory was pruned"
  ! target_paths | grep -q '^branches/feature-a-b-bc41749b/' || fail "the deleted branch's directory is still there"
}

# apps.yaml that lists no apps: the previous files go, as the file of any removed app does, and
# the message says so.
test_overlay_without_apps_removes_its_files() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}" prev-1
  printf 'namespace: site\nargocdBranch: true\napps: []\n' > k8s/staging/apps.yaml
  push_source main "no apps"
  local msg
  msg="$(main 2>&1)"
  assert_contains "${msg}" "are removed" "warning"
  ! target_paths | grep -q '^staging/values/' || fail "values files were left behind"
}

# --- The real commit call, with gh replaced by a stub that records the request.

# stub_gh <exit code> <response>: gh prints <response> and exits with <exit code>.
stub_gh() {
  printf '%s' "$2" > "${TEST_TMP}/gh.response"
  cat > "${TEST_TMP}/bin/gh" <<STUB
#!/usr/bin/env bash
cat > "${TEST_TMP}/gh.request"
echo "\$*" > "${TEST_TMP}/gh.args"
cat "${TEST_TMP}/gh.response"
echo "gh: some notice" >&2
exit $1
STUB
  chmod +x "${TEST_TMP}/bin/gh"
}

# real_commit: call commit_changes without the test seam, adding two files and deleting one.
real_commit() {
  unset PUBLISH_CMD
  TARGET_HEAD="2222222222222222222222222222222222222222"
  ADD="${TEST_TMP}/add"; DEL="${TEST_TMP}/del"
  mkdir -p "${ADD}/staging/values"
  echo "a: 1" > "${ADD}/staging/values/web.yaml"
  head -c 300000 /dev/zero | tr '\0' 'x' > "${ADD}/staging/values/big.yaml"
  echo "staging/values/old.yaml" > "${DEL}"
  commit_changes "deploy(staging): main@abc1234" "${ADD}" "${DEL}"
}

test_real_commit_sends_every_file() {
  use_stubs
  stub_gh 0 '{"data":{"createCommitOnBranch":{"commit":{"oid":"3333333333333333333333333333333333333333"}}}}'
  assert_eq "$(real_commit 2>/dev/null)" "3333333333333333333333333333333333333333" "sha"
  local req="${TEST_TMP}/gh.request"
  assert_eq "$(jq -r '.variables.input.branch.branchName' "${req}")" "argocd" "branch"
  assert_eq "$(jq -r '.variables.input.branch.repositoryNameWithOwner' "${req}")" "acme/site" "repository"
  assert_eq "$(jq -r '.variables.input.expectedHeadOid' "${req}")" "2222222222222222222222222222222222222222" "head"
  assert_eq "$(jq -r '.variables.input.message.headline' "${req}")" "deploy(staging): main@abc1234" "headline"
  assert_eq "$(jq -r '[.variables.input.fileChanges.additions[].path] | join(",")' "${req}")" \
    "staging/values/big.yaml,staging/values/web.yaml" "additions"
  assert_eq "$(jq -r '.variables.input.fileChanges.additions[1].contents' "${req}" | base64 -d)" "a: 1" "contents"
  assert_eq "$(jq -r '.variables.input.fileChanges.additions[0].contents | length' "${req}")" "400000" "large file"
  assert_eq "$(jq -r '[.variables.input.fileChanges.deletions[].path] | join(",")' "${req}")" \
    "staging/values/old.yaml" "deletions"
}

real_commit_status() {
  local rc=0
  real_commit >/dev/null 2>&1 || rc=$?
  echo "${rc}"
}

test_real_commit_stale_head_is_exit_3() {
  use_stubs
  stub_gh 1 '{"data":{"createCommitOnBranch":null},"errors":[{"type":"STALE_DATA","message":"Expected branch to point to \"2222\" but it did not. Pull and try again."}]}'
  assert_eq "$(real_commit_status)" "3" "exit status"
}

test_real_commit_refusal_is_exit_4() {
  use_stubs
  stub_gh 1 '{"data":{"createCommitOnBranch":null},"errors":[{"type":"UNPROCESSABLE","message":"Repository rule violations found\n\nChanges must be made through a pull request."}]}'
  assert_eq "$(real_commit_status)" "4" "exit status"
}

test_real_commit_without_oid_fails() {
  use_stubs
  stub_gh 0 '{"data":{"createCommitOnBranch":null}}'
  assert_eq "$(real_commit_status)" "1" "exit status"
}

run_tests "$@"

#!/usr/bin/env bash
# Reading the argocd branch, and the guard that keeps an older run from overwriting a newer copy.
source "$(dirname "${BASH_SOURCE[0]}")/lib-branch.sh"

OLD=1111111111111111111111111111111111111111

test_fetch_missing_branch() {
  use_stubs; write_repo staging true; push_source main first
  fetch_target
  assert_eq "${TARGET_HEAD}" "" "TARGET_HEAD"
}

test_prev_file_and_state() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}"
  fetch_target
  assert_eq "${TARGET_HEAD}" "$(ORIGIN_GIT rev-parse refs/heads/argocd)" "TARGET_HEAD"
  assert_eq "$(prev_file staging values/web.yaml | yq e '.web.image.tag' -)" "prev-1" "previous copy"
  ! prev_file staging values/nope.yaml >/dev/null 2>&1 || fail "an absent file was found"
  assert_eq "$(prev_state staging '.sourceCommit')" "${OLD}" "state"
  assert_eq "$(prev_state develop '.sourceCommit')" "" "state of a directory that does not exist"
}

# guard_case <compare status>: prints proceed or skip.
guard_case() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}"
  fetch_target
  COMPARE_STATUS="$1"
  if guard_newer_or_equal staging >/dev/null; then echo proceed; else echo skip; fi
}

test_guard_no_state_proceeds() {
  use_stubs; write_repo staging true; push_source main first
  fetch_target
  guard_newer_or_equal staging || fail "skipped without any previous copy"
}
test_guard_compares_recorded_with_checkout() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}"
  fetch_target
  guard_newer_or_equal staging >/dev/null
  assert_eq "$(cat "${TEST_TMP}/compare.args")" "${OLD} $(git rev-parse HEAD)" "compare base and head"
}
test_guard_ahead_proceeds() { assert_eq "$(guard_case ahead)" "proceed" "ahead"; }
test_guard_identical_proceeds() { assert_eq "$(guard_case identical)" "proceed" "identical"; }
test_guard_behind_skips() { assert_eq "$(guard_case behind)" "skip" "behind"; }
test_guard_diverged_proceeds() { assert_eq "$(guard_case diverged)" "proceed" "diverged (rebased branch)"; }
test_guard_lookup_error_proceeds() { assert_eq "$(guard_case error)" "proceed" "failed lookup"; }

run_tests "$@"

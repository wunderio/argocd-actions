#!/usr/bin/env bash
# Branch mode switch, branch -> directory mapping and the branch slug.
source "$(dirname "${BASH_SOURCE[0]}")/lib-branch.sh"

test_slug_vectors() {
  assert_eq "$(branch_slug feature/login-form)" "feature-login-form" "plain"
  assert_eq "$(branch_slug hotfix/ABC-123_fix)" "hotfix-abc-123_fix" "upper case and underscore"
  assert_eq "$(branch_slug epic/v1.2)" "epic-v1.2" "dot"
  assert_eq "$(branch_slug "feature/it's#1@x")" "feature-it-s-1-x" "punctuation"
  assert_eq "$(branch_slug "feature/äö")" "feature---" "one dash per non-ASCII character"
}

test_target_dir() {
  assert_eq "$(target_dir main)" "staging" "main"
  assert_eq "$(target_dir master)" "staging" "master"
  assert_eq "$(target_dir develop)" "develop" "develop"
  assert_eq "$(target_dir production)" "production" "production"
  assert_eq "$(target_dir feature/Login-Form)" "branches/feature-login-form" "feature"
  assert_eq "$(target_dir hotfix/x)" "branches/hotfix-x" "hotfix"
  assert_eq "$(target_dir epic/x)" "branches/epic-x" "epic"
  ! target_dir release/1 >/dev/null || fail "release/1 has a directory"
}

test_overlay_for() {
  assert_eq "$(overlay_for main)" "staging" "main"
  assert_eq "$(overlay_for develop)" "develop" "develop"
  assert_eq "$(overlay_for production)" "production" "production"
  assert_eq "$(overlay_for feature/x)" "feature" "feature"
  ! overlay_for release/1 >/dev/null || fail "release/1 has an overlay"
}

test_branch_mode_enabled() {
  write_repo staging true
  branch_mode_enabled k8s/staging/apps.yaml || fail "true is not enabled"
  write_repo staging false
  ! branch_mode_enabled k8s/staging/apps.yaml || fail "false is enabled"
  write_repo staging '"true"'
  ! branch_mode_enabled k8s/staging/apps.yaml || fail "the string \"true\" is enabled"
  write_repo staging
  ! branch_mode_enabled k8s/staging/apps.yaml || fail "absent is enabled"
  ! branch_mode_enabled k8s/nope/apps.yaml || fail "a missing file is enabled"
}

# A value Helm would read as true but this action would not: refuse it rather than let the
# platform read a branch nobody writes.
test_branch_mode_value_must_be_a_boolean() {
  local v
  for v in '"true"' yes On 1; do
    write_repo staging "${v}"
    ! branch_mode_valid k8s/staging/apps.yaml 2>/dev/null || fail "argocdBranch: ${v} was accepted"
  done
  for v in true false; do
    write_repo staging "${v}"
    branch_mode_valid k8s/staging/apps.yaml || fail "argocdBranch: ${v} was refused"
  done
  write_repo staging
  branch_mode_valid k8s/staging/apps.yaml || fail "an absent key was refused"
  printf 'argocdBranch: true\napps: [unclosed\n' > k8s/staging/apps.yaml
  ! branch_mode_valid k8s/staging/apps.yaml 2>/dev/null || fail "an unreadable apps.yaml was accepted"
  branch_mode_valid k8s/nope/apps.yaml || fail "a missing file was refused"
}

run_tests "$@"

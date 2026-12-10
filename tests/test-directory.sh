#!/usr/bin/env bash
# Branch mode switch, branch -> directory mapping and the branch slug.
source "$(dirname "${BASH_SOURCE[0]}")/lib-branch.sh"

test_slug_vectors() {
  # <cleaned name>-<first 8 hex digits of the SHA-256 of the exact branch name>. The platform's
  # pull request ApplicationSet is tested against these same vectors.
  assert_eq "$(branch_slug feature/login-form)" "feature-login-form-5e6268e3" "plain"
  assert_eq "$(branch_slug hotfix/ABC-123_fix)" "hotfix-abc-123_fix-9d80f902" "upper case and underscore"
  assert_eq "$(branch_slug epic/v1.2)" "epic-v1.2-15814250" "dot"
  assert_eq "$(branch_slug "feature/it's#1@x")" "feature-it-s-1-x-29bbc682" "punctuation"
  assert_eq "$(branch_slug "feature/äö")" "feature----e2ce6db0" "one dash per non-ASCII character"
}

# Names that clean to the same text still get directories of their own.
test_slugs_of_similar_branches_differ() {
  assert_eq "$(branch_slug 'feature/x#1')" "feature-x-1-96b49fe8" "hash sign"
  assert_eq "$(branch_slug 'feature/x$1')" "feature-x-1-c9020b71" "dollar sign"
  assert_eq "$(branch_slug feature/a-b)" "feature-a-b-10b80f5c" "lower case"
  assert_eq "$(branch_slug feature/A-b)" "feature-a-b-bc41749b" "upper case"
}

test_target_dir() {
  assert_eq "$(target_dir main)" "staging" "main"
  assert_eq "$(target_dir master)" "staging" "master"
  assert_eq "$(target_dir develop)" "develop" "develop"
  assert_eq "$(target_dir production)" "production" "production"
  assert_eq "$(target_dir feature/Login-Form)" "branches/feature-login-form-28bb00e7" "feature"
  assert_eq "$(target_dir hotfix/x)" "branches/hotfix-x-2d22a096" "hotfix"
  assert_eq "$(target_dir epic/x)" "branches/epic-x-89cf2b80" "epic"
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

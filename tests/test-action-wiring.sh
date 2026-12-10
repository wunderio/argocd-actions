#!/usr/bin/env bash
# action.yml: the default mode's steps run only outside branch mode, the branch mode step runs the
# script with every input, and the outputs come from whichever ran.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ACTION="${REPO_ROOT}/update-image-tags/action.yml"
step() { yq e ".runs.steps[] | select(.id == \"$1\") | $2" "${ACTION}"; }

test_mode_step_follows_checkout() {
  assert_eq "$(yq e '.runs.steps[0].uses' "${ACTION}")" "actions/checkout@v4" "first step"
  assert_eq "$(yq e '.runs.steps[1].id' "${ACTION}")" "mode" "second step"
}

test_default_steps_are_off_in_branch_mode() {
  local id
  for id in overlay update push; do
    assert_contains "$(step "${id}" .if)" "steps.mode.outputs.branch-mode != 'true'" "${id} condition"
  done
}

test_branch_step_runs_the_script() {
  assert_eq "$(step branch .if)" "steps.mode.outputs.branch-mode == 'true'" "condition"
  assert_contains "$(step branch .run)" 'argocd-branch.sh' "script"
  local name
  for name in IMAGE_NAMES VALUES_FILE UPDATE_PRODUCTION REGISTRY REGISTRY_USERNAME REGISTRY_PASSWORD \
    INPUT_REPOSITORY GH_TOKEN; do
    assert_eq "$(step branch ".env | has(\"${name}\")")" "true" "env ${name}"
  done
}

test_outputs_come_from_either_mode() {
  assert_contains "$(yq e '.outputs.updated.value' "${ACTION}")" "steps.branch.outputs.updated" "updated"
  assert_contains "$(yq e '.outputs.updated.value' "${ACTION}")" "steps.update.outputs.updated" "updated"
  assert_contains "$(yq e '.outputs.commit-sha.value' "${ACTION}")" "steps.branch.outputs.commit-sha" "commit-sha"
  assert_contains "$(yq e '.outputs.commit-sha.value' "${ACTION}")" "steps.push.outputs.sha" "commit-sha"
}

# The mode step's own script, run in a checkout: true only when the overlay opts in.
test_mode_step_detects_the_switch() {
  mode() {
    : > "${GITHUB_OUTPUT}"
    step mode .run > "${TEST_TMP}/mode.sh"
    GITHUB_ACTION_PATH="${REPO_ROOT}/update-image-tags" bash -e "${TEST_TMP}/mode.sh" >/dev/null
    output branch-mode
  }
  mkdir -p k8s/staging
  printf 'argocdBranch: true\napps: []\n' > k8s/staging/apps.yaml
  assert_eq "$(mode)" "true" "opted in"
  printf 'apps: []\n' > k8s/staging/apps.yaml
  assert_eq "$(mode)" "false" "not opted in"
  rm k8s/staging/apps.yaml
  assert_eq "$(mode)" "false" "no apps.yaml"
  export GITHUB_REF_NAME="release/1"
  assert_eq "$(mode)" "false" "unmapped branch"
}

# A switch that is not a plain boolean stops the run before either mode does anything.
test_mode_step_refuses_a_non_boolean_switch() {
  mkdir -p k8s/staging
  printf 'argocdBranch: "true"\napps: []\n' > k8s/staging/apps.yaml
  step mode .run > "${TEST_TMP}/mode.sh"
  : > "${GITHUB_OUTPUT}"
  if GITHUB_ACTION_PATH="${REPO_ROOT}/update-image-tags" bash -e "${TEST_TMP}/mode.sh" >/dev/null; then
    fail "the mode step accepted a quoted true"
  fi
  assert_eq "$(output branch-mode)" "" "no mode was chosen"
}

run_tests "$@"

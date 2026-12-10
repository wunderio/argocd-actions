#!/usr/bin/env bash
# The default mode (no argocdBranch in apps.yaml): tags are written into the values file of the
# working branch, as in v2.0.0. Runs the action's own step scripts, taken from action.yml.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ACTION="${REPO_ROOT}/update-image-tags/action.yml"

# run_step <step id>: run that step's script in the current directory with the current environment.
run_step() {
  yq e ".runs.steps[] | select(.id == \"$1\") | .run" "${ACTION}" > "${TEST_TMP}/$1.sh"
  bash -e "${TEST_TMP}/$1.sh"
}

write_overlay() {
  mkdir -p "k8s/$1/values"
  printf 'web:\n  image:\n    repository: registry.example.com/site/web\n    tag: old\nreplicas: 2\n' \
    > "k8s/$1/values/app.yaml"
}

test_main_takes_newest_branch_tag() {
  write_overlay staging
  stub_registry web main-20260101T120000-abc1234 main-20260102T120000-def5678 develop-20260103T120000-aaa1111
  export IMAGE_NAMES="web" VALUES_FILE="values/app.yaml" UPDATE_PRODUCTION="false"
  run_step overlay >/dev/null
  assert_eq "$(output values_path)" "k8s/staging/values/app.yaml" "values_path"
  VALUES="$(output values_path)" run_step update >/dev/null
  assert_eq "$(yq e '.web.image.tag' k8s/staging/values/app.yaml)" "main-20260102T120000-def5678" "tag"
  assert_eq "$(yq e '.replicas' k8s/staging/values/app.yaml)" "2" "other values untouched"
  assert_eq "$(output updated)" "true" "updated"
}

test_up_to_date_changes_nothing() {
  write_overlay staging
  yq e -i '.web.image.tag = "main-20260102T120000-def5678"' k8s/staging/values/app.yaml
  stub_registry web main-20260102T120000-def5678
  export IMAGE_NAMES="web" VALUES_FILE="values/app.yaml" UPDATE_PRODUCTION="false"
  run_step overlay >/dev/null
  VALUES="$(output values_path)" run_step update >/dev/null
  assert_eq "$(output updated)" "false" "updated"
}

test_production_skipped_without_flag() {
  write_overlay production
  export GITHUB_REF_NAME="production" IMAGE_NAMES="web" VALUES_FILE="values/app.yaml" UPDATE_PRODUCTION="false"
  run_step overlay >/dev/null
  assert_eq "$(output skip)" "true" "skip"
}

test_custom_image_path() {
  mkdir -p k8s/staging/values
  printf 'services:\n  node:\n    image:\n      tag: old\n' > k8s/staging/values/app.yaml
  stub_registry node main-20260102T120000-def5678
  export IMAGE_NAMES="node=services.node.image" VALUES_FILE="values/app.yaml" UPDATE_PRODUCTION="false"
  run_step overlay >/dev/null
  VALUES="$(output values_path)" run_step update >/dev/null
  assert_eq "$(yq e '.services.node.image.tag' k8s/staging/values/app.yaml)" "main-20260102T120000-def5678" "tag"
}

run_tests "$@"

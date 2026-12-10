#!/usr/bin/env bash
# build_dir: the complete new content of an environment's directory on the argocd branch.
source "$(dirname "${BASH_SOURCE[0]}")/lib-branch.sh"

OLD=1111111111111111111111111111111111111111

# build <dir>: fetch the argocd branch and build <dir> into ${OUT}.
build() {
  OUT="${TEST_TMP}/out"
  rm -rf "${OUT}"
  mkdir -p "${OUT}"
  fetch_target
  build_dir "$1" "${OUT}"
}
tag() { yq e '.web.image.tag' "${OUT}/values/web.yaml"; }

test_first_run_seeds_from_source() {
  use_stubs; write_repo staging true; push_source main first
  stub_registry web main-20260101T120000-0000000
  build staging
  assert_eq "$(tag)" "seed-1" "tag"
  assert_eq "$(yq e '.replicas' "${OUT}/values/web.yaml")" "2" "values"
  assert_eq "$(yq e '.sourceCommit' "${OUT}/.argocd-branch.yaml")" "${GITHUB_SHA}" "sourceCommit"
  assert_eq "$(yq e '.sourceBranch' "${OUT}/.argocd-branch.yaml")" "main" "sourceBranch"
  assert_eq "$(yq e '.tagPaths."values/web.yaml"[0]' "${OUT}/.argocd-branch.yaml")" "web.image.tag" "tagPaths"
  assert_eq "$(cd "${OUT}" && find . -type f | sort | tr '\n' ' ')" "./.argocd-branch.yaml ./values/web.yaml " "files"
}

test_built_this_commit_uses_registry_tag() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}"
  stub_registry web main-20260101T120000-0000000 "$(built_tag main)"
  build staging
  assert_eq "$(tag)" "$(built_tag main)" "tag"
}

test_k8s_only_push_keeps_previous_tag() {
  use_stubs; write_repo staging true
  yq e -i '.replicas = 3' k8s/staging/values/web.yaml
  push_source main "more replicas"
  seed_target staging "${OLD}" pinned-9
  stub_registry web main-20260101T120000-0000000
  build staging
  assert_eq "$(tag)" "pinned-9" "tag kept from the previous copy"
  assert_eq "$(yq e '.replicas' "${OUT}/values/web.yaml")" "3" "values taken from the source"
}

test_production_without_flag_never_reads_registry() {
  use_stubs; write_repo production true; push_source production release
  seed_target production "${OLD}" reviewed-4
  stub_registry web "$(built_tag production)"
  build production
  assert_eq "$(tag)" "reviewed-4" "tag"
  assert_eq "$(curl_calls)" "0" "registry calls"
}

test_production_first_run_without_flag_seeds() {
  use_stubs; write_repo production true; push_source production release
  stub_registry web "$(built_tag production)"
  build production
  assert_eq "$(tag)" "seed-1" "tag"
}

test_production_with_flag_uses_registry_tag() {
  use_stubs; write_repo production true; push_source production release
  export UPDATE_PRODUCTION="true"
  seed_target production "${OLD}" reviewed-4
  stub_registry web "$(built_tag production)"
  build production
  assert_eq "$(tag)" "$(built_tag production)" "tag"
}

test_feature_branch_directory_and_prefix() {
  use_stubs; write_repo feature true; push_source feature/login_form work
  stub_registry web "$(built_tag feature-login-form)"
  build "$(target_dir feature/login_form)"
  assert_eq "$(tag)" "$(built_tag feature-login-form)" "tag (prefix has _ replaced)"
  assert_eq "$(yq e '.sourceBranch' "${OUT}/.argocd-branch.yaml")" "feature/login_form" "sourceBranch"
}

test_other_file_keeps_its_ci_tags() {
  use_stubs; write_repo staging true
  printf '  - name: api\n    chart: frontend\n    valuesFile: values/api.yaml\n' >> k8s/staging/apps.yaml
  printf 'api:\n  image:\n    tag: api-seed\nworkers: 5\n' > k8s/staging/values/api.yaml
  push_source main "two apps"
  # Previous copy: api.yaml with a tag CI set earlier, recorded in the state.
  local d="${TEST_TMP}/seed2"
  git init -q -b argocd "${d}"
  mkdir -p "${d}/staging/values"
  printf 'api:\n  image:\n    tag: api-built-7\nworkers: 1\n' > "${d}/staging/values/api.yaml"
  printf 'sourceBranch: main\nsourceCommit: %s\ntagPaths:\n  values/api.yaml:\n    - api.image.tag\n' "${OLD}" \
    > "${d}/staging/.argocd-branch.yaml"
  git -C "${d}" add -A
  git -C "${d}" -c user.name=ci -c user.email=ci@example.com commit -q -m seed
  git -C "${d}" push -q -f "${TEST_TMP}/origin.git" argocd
  stub_registry web "$(built_tag main)"
  build staging
  assert_eq "$(yq e '.api.image.tag' "${OUT}/values/api.yaml")" "api-built-7" "the other file's CI tag"
  assert_eq "$(yq e '.workers' "${OUT}/values/api.yaml")" "5" "the other file's values from the source"
  assert_eq "$(tag)" "$(built_tag main)" "own file's tag"
  assert_eq "$(yq e '.tagPaths | keys | join(",")' "${OUT}/.argocd-branch.yaml")" "values/api.yaml,values/web.yaml" "state"
}

test_removed_app_file_is_deleted() {
  use_stubs; write_repo staging true; push_source main first
  local d="${TEST_TMP}/seed2"
  git init -q -b argocd "${d}"
  mkdir -p "${d}/staging/values"
  printf 'old: true\n' > "${d}/staging/values/old.yaml"
  printf 'sourceBranch: main\nsourceCommit: %s\ntagPaths:\n  values/old.yaml:\n    - old.image.tag\n' "${OLD}" \
    > "${d}/staging/.argocd-branch.yaml"
  git -C "${d}" add -A
  git -C "${d}" -c user.name=ci -c user.email=ci@example.com commit -q -m seed
  git -C "${d}" push -q -f "${TEST_TMP}/origin.git" argocd
  stub_registry web main-20260101T120000-0000000
  build staging
  [[ ! -e "${OUT}/values/old.yaml" ]] || fail "the removed app's file is still built"
  assert_eq "$(yq e '.tagPaths | keys | join(",")' "${OUT}/.argocd-branch.yaml")" "values/web.yaml" "state"
}

test_missing_values_file_fails() {
  use_stubs; write_repo staging true
  printf '  - name: api\n    chart: frontend\n    valuesFile: values/api.yaml\n' >> k8s/staging/apps.yaml
  push_source main "app without a values file"
  OUT="${TEST_TMP}/out"; mkdir -p "${OUT}"
  fetch_target
  local msg
  if msg="$(build_dir staging "${OUT}" 2>&1)"; then fail "built without k8s/staging/values/api.yaml"; fi
  assert_contains "${msg}" "k8s/staging/values/api.yaml" "error message"
}

test_custom_image_path() {
  use_stubs; write_repo staging true
  printf 'services:\n  node:\n    image:\n      tag: seed-1\n' > k8s/staging/values/web.yaml
  push_source main custom
  export IMAGE_NAMES="node=services.node.image"
  stub_registry node "$(built_tag main)"
  build staging
  assert_eq "$(yq e '.services.node.image.tag' "${OUT}/values/web.yaml")" "$(built_tag main)" "tag"
  assert_eq "$(yq e '.tagPaths."values/web.yaml"[0]' "${OUT}/.argocd-branch.yaml")" "services.node.image.tag" "tagPaths"
}

test_tag_value_is_written_as_string() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}" 20261210
  stub_registry web main-20260101T120000-0000000
  build staging
  assert_eq "$(yq e '.web.image.tag | tag' "${OUT}/values/web.yaml")" '!!str' "a numeric-looking tag stays a string"
}

# build_fails <dir> <expected text>: build_dir must fail and say why.
build_fails() {
  local msg
  OUT="${TEST_TMP}/out"; rm -rf "${OUT}"; mkdir -p "${OUT}"
  fetch_target
  if msg="$(build_dir "$1" "${OUT}" 2>&1)"; then fail "built, expected a failure mentioning '$2'"; fi
  assert_contains "${msg}" "$2" "error message"
}

# add_app <valuesFile>: a second app in staging's apps.yaml.
add_app() {
  printf '  - name: api\n    chart: frontend\n    valuesFile: %s\n' "$1" >> k8s/staging/apps.yaml
}

test_values_file_must_stay_in_overlay() {
  use_stubs; write_repo staging true; add_app "../production/values/web.yaml"; push_source main x
  build_fails staging "valuesFile"
}

test_values_file_must_not_be_absolute() {
  use_stubs; write_repo staging true; add_app "/etc/hostname"; push_source main x
  build_fails staging "valuesFile"
}

test_values_file_must_not_be_the_state_file() {
  use_stubs; write_repo staging true; add_app ".argocd-branch.yaml"
  printf 'sourceBranch: main\n' > k8s/staging/.argocd-branch.yaml
  push_source main x
  build_fails staging "valuesFile"
}

test_values_file_must_not_be_a_symlink() {
  use_stubs; write_repo staging true; add_app "values/leak.yaml"
  ln -s /proc/self/environ k8s/staging/values/leak.yaml
  push_source main x
  build_fails staging "symbolic link"
}

test_dot_slash_values_file_is_the_own_file() {
  use_stubs; write_repo staging true
  sed -i 's|valuesFile: values/web.yaml|valuesFile: ./values/web.yaml|' k8s/staging/apps.yaml
  push_source main x
  stub_registry web "$(built_tag main)"
  build staging
  assert_eq "$(tag)" "$(built_tag main)" "tag"
}

test_unreadable_apps_yaml_fails() {
  use_stubs; write_repo staging true
  printf 'apps: [unclosed\n' > k8s/staging/apps.yaml
  push_source main x
  build_fails staging "apps.yaml"
}

test_unparsable_previous_copy_fails() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}" 'x: [unclosed'
  # seed_target wrote the broken text as the tag line; make the whole file invalid YAML.
  local d="${TEST_TMP}/seed"
  printf 'web: [unclosed\n' > "${d}/staging/values/web.yaml"
  git -C "${d}" add -A
  git -C "${d}" -c user.name=ci -c user.email=ci@example.com commit -q -m broken
  git -C "${d}" push -q -f "${TEST_TMP}/origin.git" argocd
  stub_registry web main-20260101T120000-0000000
  build_fails staging "previous copy"
}

test_tag_path_that_cannot_be_set_fails() {
  use_stubs; write_repo staging true
  printf 'web: "a string"\n' > k8s/staging/values/web.yaml
  push_source main x
  stub_registry web "$(built_tag main)"
  build_fails staging "web.image.tag"
}

# A state file someone edited so that a "path" is a yq expression: it must not be evaluated.
test_state_tag_path_is_not_evaluated() {
  use_stubs; write_repo staging true; add_app "values/api.yaml"
  printf 'api:\n  image:\n    tag: api-seed\n' > k8s/staging/values/api.yaml
  push_source main x
  local d="${TEST_TMP}/seed2"
  git init -q -b argocd "${d}"
  mkdir -p "${d}/staging/values"
  printf 'api:\n  image:\n    tag: api-1\n' > "${d}/staging/values/api.yaml"
  cat > "${d}/staging/.argocd-branch.yaml" <<'STATE'
sourceBranch: main
sourceCommit: 1111111111111111111111111111111111111111
tagPaths:
  values/api.yaml:
    - 'leak = env(REGISTRY_USERNAME) | .api.image.tag'
STATE
  git -C "${d}" add -A
  git -C "${d}" -c user.name=ci -c user.email=ci@example.com commit -q -m seed
  git -C "${d}" push -q -f "${TEST_TMP}/origin.git" argocd
  build_fails staging "tagPaths"
  ! grep -rq "test-user" "${OUT}" || fail "an environment value was written into the copy"
}

test_failing_registry_keeps_previous_tag() {
  use_stubs; write_repo staging true; push_source main first
  seed_target staging "${OLD}" pinned-9
  # No stub_registry: the registry stub answers with an error.
  build staging 2>/dev/null
  assert_eq "$(tag)" "pinned-9" "tag"
}

# pull_request event: the checkout is the head branch, GITHUB_SHA the merge commit the build used.
test_pull_request_tag_follows_github_sha() {
  use_stubs; write_repo feature true; push_source feature/x work
  export GITHUB_HEAD_REF="feature/x" GITHUB_REF_NAME="12/merge"
  export GITHUB_SHA="abcdef0123456789abcdef0123456789abcdef01"
  stub_registry web "feature-x-20260102T120000-abcdef0"
  build "$(target_dir feature/x)"
  assert_eq "$(tag)" "feature-x-20260102T120000-abcdef0" "tag"
  assert_eq "$(yq e '.sourceCommit' "${OUT}/.argocd-branch.yaml")" "$(git rev-parse HEAD)" "sourceCommit is the checkout"
}

test_overlay_directory_must_not_be_a_symlink() {
  use_stubs; write_repo staging true
  mv k8s/staging k8s/real
  ln -s real k8s/staging
  push_source main x
  build_fails staging "symbolic link"
}

test_no_tag_anywhere_fails() {
  use_stubs; write_repo staging true
  printf 'web:\n  replicas: 1\n' > k8s/staging/values/web.yaml
  push_source main x
  build_fails staging "No tag for web"
}

test_overlay_without_values_files_warns() {
  use_stubs; write_repo staging true
  printf 'namespace: site\nargocdBranch: true\napps: []\n' > k8s/staging/apps.yaml
  push_source main x
  OUT="${TEST_TMP}/out"; mkdir -p "${OUT}"
  fetch_target
  assert_contains "$(build_dir staging "${OUT}" 2>&1)" "::warning::" "warning"
}

run_tests "$@"

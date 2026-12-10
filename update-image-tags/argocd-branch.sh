#!/usr/bin/env bash
# Branch mode of update-image-tags.
#
# When k8s/<overlay>/apps.yaml sets `argocdBranch: true`, the action commits nothing to the working
# branch. It copies the values file of every app of the overlay to the repository's `argocd`
# branch, sets the image tags in the copy, and Argo CD deploys from there:
#
#   staging/<valuesFile>              main, master
#   develop/<valuesFile>              develop
#   production/<valuesFile>           production
#   branches/<slug>/<valuesFile>      feature/*, hotfix/*, epic/*
#
# Each directory also holds .argocd-branch.yaml, the state: the source branch and commit of the
# copy, and per values file the paths whose value CI owns (the image tags). On the next copy those
# paths keep the value of the previous copy instead of the source's. That keeps a tag across pushes
# that build nothing, and keeps a tag someone pinned by pull request against `argocd`.
#
# The file is sourced by action.yml (for the mode switch) and by the tests; it runs main only when
# executed. Needs bash, git, jq, yq v4 and gh.
#
# Environment (set by action.yml):
#   IMAGE_NAMES VALUES_FILE UPDATE_PRODUCTION REGISTRY REGISTRY_USERNAME REGISTRY_PASSWORD
#   INPUT_REPOSITORY GH_TOKEN, plus GitHub's GITHUB_REPOSITORY GITHUB_REF_NAME GITHUB_HEAD_REF
#   GITHUB_SHA GITHUB_OUTPUT.
# Test seams: COMPARE_CMD, CREATE_BRANCH_CMD and PUBLISH_CMD replace the GitHub API calls.

TARGET_BRANCH="argocd"
TARGET_REF="refs/argocd-branch/head"
STATE_FILE=".argocd-branch.yaml"
MAX_ATTEMPTS=5
TARGET_HEAD=""

# --- Mode, directory, slug

# branch_mode_enabled <apps.yaml>: true only for the boolean `argocdBranch: true`.
branch_mode_enabled() {
  [[ -f "$1" ]] || return 1
  [[ "$(yq e '.argocdBranch == true and (.argocdBranch | tag) == "!!bool"' "$1" 2>/dev/null)" == "true" ]]
}

# branch_slug <branch>: lower case, every character outside [a-z0-9._-] replaced by "-", not
# truncated. Per character, not per byte, so the platform computes the same slug.
branch_slug() {
  printf '%s' "$1" | LC_ALL=C.UTF-8 tr '[:upper:]' '[:lower:]' | LC_ALL=C.UTF-8 sed 's/[^a-z0-9._-]/-/g'
}

# overlay_for <branch>: the k8s/ overlay of the branch.
overlay_for() {
  case "$1" in
    main | master) echo "staging" ;;
    develop) echo "develop" ;;
    production) echo "production" ;;
    feature/* | hotfix/* | epic/*) echo "feature" ;;
    *) return 1 ;;
  esac
}

# target_dir <branch>: the branch's directory on the argocd branch.
target_dir() {
  case "$1" in
    main | master) echo "staging" ;;
    develop) echo "develop" ;;
    production) echo "production" ;;
    feature/* | hotfix/* | epic/*) echo "branches/$(branch_slug "$1")" ;;
    *) return 1 ;;
  esac
}

current_branch() {
  echo "${GITHUB_HEAD_REF:-${GITHUB_REF_NAME}}"
}

# source_commit: the commit whose files are copied. The checkout is the branch's tip, which can be
# newer than GITHUB_SHA when the branch moved after the run started.
source_commit() {
  git rev-parse HEAD
}

set_output() {
  echo "$1=$2" >> "${GITHUB_OUTPUT}"
}

# --- Reading the argocd branch

# fetch_target: fetch the argocd branch and set TARGET_HEAD (empty when it does not exist).
fetch_target() {
  local rc=0
  TARGET_HEAD=""
  git ls-remote --exit-code --heads origin "refs/heads/${TARGET_BRANCH}" >/dev/null 2>&1 || rc=$?
  if [[ "${rc}" == "2" ]]; then
    return 0
  elif [[ "${rc}" != "0" ]]; then
    echo "::error::Could not list the branches of origin."
    return 1
  fi
  git fetch --quiet --depth=1 origin "+refs/heads/${TARGET_BRANCH}:${TARGET_REF}"
  TARGET_HEAD="$(git rev-parse "${TARGET_REF}")"
}

# prev_file <dir> <path>: the previous copy of <dir>/<path>; fails when there is none.
prev_file() {
  [[ -n "${TARGET_HEAD}" ]] || return 1
  git show "${TARGET_REF}:$1/$2" 2>/dev/null
}

# prev_files <dir>: the paths (relative to <dir>) of the previous copy.
prev_files() {
  [[ -n "${TARGET_HEAD}" ]] || return 0
  git ls-tree -r --name-only "${TARGET_REF}" -- "$1/" | sed "s|^$1/||"
}

# prev_state <dir> <yq expression>: evaluated on the directory's state; nothing without a state.
prev_state() {
  local state
  state="$(prev_file "$1" "${STATE_FILE}")" || return 0
  yq e "$2" - <<<"${state}"
}

# compare_commits <base> <head>: GitHub's compare status of head against base
# (ahead, behind, identical, diverged).
compare_commits() {
  if [[ -n "${COMPARE_CMD:-}" ]]; then
    "${COMPARE_CMD}" "$@"
    return
  fi
  gh api "repos/${GITHUB_REPOSITORY}/compare/$1...$2" --jq .status
}

# guard_newer_or_equal <dir>: fails (skip the run) only when the commit being copied is behind the
# one the directory was last copied from, so a slow old run cannot overwrite a newer copy. A
# rebased branch (diverged), a commit GitHub no longer knows, and a failed lookup all proceed.
guard_newer_or_equal() {
  local recorded head status
  recorded="$(prev_state "$1" '.sourceCommit // ""')"
  head="$(source_commit)"
  [[ -n "${recorded}" && "${recorded}" != "${head}" ]] || return 0
  status="$(compare_commits "${recorded}" "${head}" 2>/dev/null)" || return 0
  if [[ "${status}" == "behind" ]]; then
    echo "::notice::$1 on ${TARGET_BRANCH} was copied from a newer commit (${recorded:0:7}). Skipping."
    return 1
  fi
}

# --- Building a directory

# latest_registry_tag <image>: the newest <branch>-<timestamp>-<sha> tag of the image; nothing when
# there is none or the registry cannot be asked.
latest_registry_tag() {
  local repo safe tags
  repo="${INPUT_REPOSITORY:-${GITHUB_REPOSITORY##*/}}"
  safe="$(current_branch | tr '/' '-' | tr '_' '-' | cut -c1-40)"
  tags="$(curl -sf -u "${REGISTRY_USERNAME}:${REGISTRY_PASSWORD}" \
    "https://${REGISTRY}/v2/${repo}/$1/tags/list" 2>/dev/null)" || {
    echo "::warning::Failed to list tags for ${repo}/$1." >&2
    return 0
  }
  jq -r --arg prefix "${safe}-" \
    '.tags // [] | map(select(startswith($prefix) and test($prefix + "[0-9]{8}T[0-9]{6}-[a-f0-9]{7}"))) | sort | last // empty' \
    <<<"${tags}"
}

# value_at <file> <path>: the scalar at the yq path; nothing when it is absent.
value_at() {
  yq e ".$2 // \"\"" "$1"
}

# set_string <file> <path> <value>
set_string() {
  V="$3" yq e -i ".$2 = strenv(V)" "$1"
}

# build_dir <dir> <out>: write the complete new content of <dir> into the empty directory <out>:
# the values file of every app of the overlay's apps.yaml, and the state file.
build_dir() {
  local dir="$1" out="$2" branch overlay apps files f src prev path value entry image yq_path latest
  local state="$2/${STATE_FILE}" own_listed="false"
  branch="$(current_branch)"
  overlay="$(overlay_for "${branch}")"
  apps="k8s/${overlay}/apps.yaml"
  files="$(yq e '.apps[].valuesFile // ""' "${apps}" | grep -v '^$' | sort -u || true)"

  {
    echo "# Written by CI (update-image-tags). Do not edit."
    SB="${branch}" SC="$(source_commit)" \
      yq e -n '.sourceBranch = strenv(SB) | .sourceCommit = strenv(SC) | .tagPaths = {}'
  } > "${state}"

  prev="$(mktemp)"
  while read -r f; do
    [[ -n "${f}" ]] || continue
    if [[ "${f}" == /* || "${f}" == *..* ]]; then
      echo "::error::valuesFile '${f}' in ${apps} must stay inside k8s/${overlay}/."
      return 1
    fi
    src="k8s/${overlay}/${f}"
    if [[ ! -f "${src}" ]]; then
      echo "::error::${apps} names ${src}, which does not exist."
      return 1
    fi
    mkdir -p "$(dirname "${out}/${f}")"
    cp "${src}" "${out}/${f}"

    if [[ "${f}" == "${VALUES_FILE}" ]]; then
      own_listed="true"
      continue
    fi
    # Another app's file: the tags CI set there earlier stay as they are in the previous copy.
    prev_file "${dir}" "${f}" > "${prev}" 2>/dev/null || continue
    while read -r path; do
      [[ -n "${path}" ]] || continue
      value="$(value_at "${prev}" "${path}")"
      [[ -n "${value}" ]] || continue
      set_string "${out}/${f}" "${path}" "${value}"
      F="${f}" P="${path}" yq e -i '.tagPaths[strenv(F)] += [strenv(P)]' "${state}"
    done < <(F="${f}" prev_state "${dir}" '(.tagPaths[strenv(F)] // [])[]')
  done <<<"${files}"

  if [[ "${own_listed}" != "true" ]]; then
    echo "::warning::${apps} has no app with valuesFile '${VALUES_FILE}': no image tags set."
    rm -f "${prev}"
    return 0
  fi

  # This invocation's own file: one tag per image.
  f="${VALUES_FILE}"
  prev_file "${dir}" "${f}" > "${prev}" 2>/dev/null || : > "${prev}"
  set -f
  # shellcheck disable=SC2086  # IMAGE_NAMES is a space-separated list
  for entry in ${IMAGE_NAMES}; do
    image="${entry%%=*}"
    if [[ "${entry}" == *"="* ]]; then yq_path="${entry#*=}"; else yq_path="${image}.image"; fi
    path="${yq_path}.tag"

    # Default: the previous copy's tag; on the first copy, the source file's (the seed).
    value=""
    [[ ! -s "${prev}" ]] || value="$(value_at "${prev}" "${path}")"
    [[ -n "${value}" ]] || value="$(value_at "${out}/${f}" "${path}")"

    # The registry's newest tag replaces it only when it was built from this run's commit, so a
    # push that builds nothing does not undo a pinned tag. Production tags move only with
    # `production: true`.
    if [[ "${dir}" != "production" || "${UPDATE_PRODUCTION:-false}" == "true" ]]; then
      latest="$(latest_registry_tag "${image}")"
      if [[ -n "${latest}" && "${latest}" == *"-${GITHUB_SHA:0:7}" ]]; then
        value="${latest}"
      fi
    fi

    if [[ -n "${value}" ]]; then
      set_string "${out}/${f}" "${path}" "${value}"
    else
      echo "::warning::No tag for ${image} (${path}) in the registry, the previous copy or ${f}."
    fi
    F="${f}" P="${path}" yq e -i '.tagPaths[strenv(F)] += [strenv(P)]' "${state}"
  done
  set +f
  rm -f "${prev}"
}

# --- Publishing

# commit_changes <headline> <add-root> <deletions-file>: one commit on the argocd branch on top of
# TARGET_HEAD, adding every file under <add-root> (paths relative to it) and deleting the listed
# paths. Prints the commit's sha. Exit 3: the branch moved since it was fetched. Exit 4: the token
# may not push there. The commit goes through the GraphQL API, so GitHub signs it and attributes
# it to the token's owner.
commit_changes() {
  local headline="$1" add="$2" del="$3" work payload response
  if [[ -n "${PUBLISH_CMD:-}" ]]; then
    "${PUBLISH_CMD}" "${headline}" "${add}" "${del}" "${TARGET_HEAD}"
    return
  fi
  work="$(mktemp -d)"
  (cd "${add}" && find . -type f | sed 's|^\./||' | sort | while read -r f; do
    jq -n --arg path "${f}" --arg contents "$(base64 -w0 "${f}")" '{path: $path, contents: $contents}'
  done) | jq -s . > "${work}/additions.json"
  jq -R 'select(length > 0) | {path: .}' "${del}" | jq -s . > "${work}/deletions.json"
  payload="$(jq -n \
    --arg repo "${GITHUB_REPOSITORY}" --arg branch "${TARGET_BRANCH}" --arg head "${TARGET_HEAD}" \
    --arg headline "${headline}" \
    --slurpfile additions "${work}/additions.json" --slurpfile deletions "${work}/deletions.json" \
    '{
      query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
      variables: { input: {
        branch: { repositoryNameWithOwner: $repo, branchName: $branch },
        expectedHeadOid: $head,
        message: { headline: $headline },
        fileChanges: { additions: $additions[0], deletions: $deletions[0] }
      } }
    }')"
  rm -rf "${work}"
  if response="$(gh api graphql --input - <<<"${payload}" 2>&1)"; then
    jq -r '.data.createCommitOnBranch.commit.oid' <<<"${response}"
    return 0
  fi
  if grep -qiE 'expected branch to point to|STALE_DATA|was modified' <<<"${response}"; then
    return 3
  fi
  if grep -qiE 'rule violations|protected branch|not accessible|FORBIDDEN|permission' <<<"${response}"; then
    echo "${response}" >&2
    return 4
  fi
  echo "${response}" >&2
  return 1
}

# ensure_target_branch: create the argocd branch as an orphan (no shared history, no workflows)
# when it does not exist yet.
ensure_target_branch() {
  local repo blob tree commit readme
  [[ -z "${TARGET_HEAD}" ]] || return 0
  if [[ -n "${CREATE_BRANCH_CMD:-}" ]]; then
    "${CREATE_BRANCH_CMD}"
  else
    repo="repos/${GITHUB_REPOSITORY}"
    readme="Written by CI (update-image-tags) and deployed by Argo CD. Change k8s/ on the working branch instead."
    blob="$(gh api "${repo}/git/blobs" -f content="${readme}" -f encoding=utf-8 --jq .sha)"
    tree="$(jq -n --arg sha "${blob}" '{tree: [{path: "README.md", mode: "100644", type: "blob", sha: $sha}]}' |
      gh api "${repo}/git/trees" --input - --jq .sha)"
    commit="$(jq -n --arg tree "${tree}" '{message: "Start the argocd branch", tree: $tree, parents: []}' |
      gh api "${repo}/git/commits" --input - --jq .sha)"
    # Another run may have created the branch in the meantime: that is fine.
    gh api "${repo}/git/refs" -f ref="refs/heads/${TARGET_BRANCH}" -f sha="${commit}" >/dev/null 2>&1 || true
  fi
  fetch_target
  if [[ -z "${TARGET_HEAD}" ]]; then
    echo "::error::Could not create the ${TARGET_BRANCH} branch. The 'token' input must be a token that may create it."
    return 1
  fi
}

# publish_dir <dir>: build the directory and commit it, unless nothing changed. When the branch
# moved in the meantime (another environment's run), fetch it and build again.
publish_dir() {
  local dir="$1" attempt out add del f rc sha changed headline
  for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
    out="$(mktemp -d)"
    add="$(mktemp -d)"
    del="$(mktemp)"
    build_dir "${dir}" "${out}" || return 1

    changed="false"
    while read -r f; do
      [[ -n "${f}" ]] || continue
      if [[ ! -f "${out}/${f}" ]]; then
        echo "${dir}/${f}" >> "${del}"
        changed="true"
      fi
    done < <(prev_files "${dir}")
    while read -r f; do
      prev_file "${dir}" "${f}" 2>/dev/null | cmp -s - "${out}/${f}" || changed="true"
    done < <(cd "${out}" && find . -type f | sed 's|^\./||' | sort)

    if [[ "${changed}" != "true" ]]; then
      echo "${dir} on ${TARGET_BRANCH} is up to date."
      rm -rf "${out}" "${add}" "${del}"
      set_output updated false
      return 0
    fi

    mkdir -p "${add}/${dir}"
    cp -a "${out}/." "${add}/${dir}/"
    headline="deploy(${dir}): $(current_branch)@$(source_commit | cut -c1-7)"
    rc=0
    sha="$(commit_changes "${headline}" "${add}" "${del}")" || rc=$?
    rm -rf "${out}" "${add}" "${del}"
    case "${rc}" in
      0)
        echo "Published ${dir} to ${TARGET_BRANCH}: ${sha}"
        set_output updated true
        set_output commit-sha "${sha}"
        return 0
        ;;
      3)
        echo "${TARGET_BRANCH} moved (attempt ${attempt} of ${MAX_ATTEMPTS}); fetching it again."
        fetch_target || return 1
        if ! guard_newer_or_equal "${dir}"; then
          set_output updated false
          return 0
        fi
        ;;
      4)
        echo "::error::Pushing to ${TARGET_BRANCH} was refused. The 'token' input must be a token that may push there, for example a GitHub App on the bypass list of the branch's ruleset."
        return 1
        ;;
      *)
        echo "::error::Committing to ${TARGET_BRANCH} failed."
        return 1
        ;;
    esac
  done
  echo "::error::${TARGET_BRANCH} kept moving: gave up after ${MAX_ATTEMPTS} attempts."
  return 1
}

# prune_branch_dirs <current dir>: delete the branches/<slug>/ directories whose source branch no
# longer exists. Best effort: a failure is a warning, the next run tries again.
prune_branch_dirs() {
  local current="$1" state_path dir branch heads add del pruned=() rc
  [[ -n "${TARGET_HEAD}" ]] || return 0
  del="$(mktemp)"
  while read -r state_path; do
    [[ -n "${state_path}" ]] || continue
    dir="${state_path%/"${STATE_FILE}"}"
    [[ "${dir}" != "${current}" ]] || continue
    branch="$(git show "${TARGET_REF}:${state_path}" | yq e '.sourceBranch // ""' -)"
    [[ -n "${branch}" ]] || continue
    if ! heads="$(git ls-remote --heads origin "refs/heads/${branch}" 2>/dev/null)"; then
      echo "::warning::Could not check whether ${branch} still exists; nothing pruned."
      rm -f "${del}"
      return 0
    fi
    if [[ -z "${heads}" ]]; then
      git ls-tree -r --name-only "${TARGET_REF}" -- "${dir}/" >> "${del}"
      pruned+=("${dir}")
    fi
  done < <(git ls-tree -r --name-only "${TARGET_REF}" -- branches/ | grep "/${STATE_FILE}\$" || true)

  if ((${#pruned[@]})); then
    add="$(mktemp -d)"
    rc=0
    commit_changes "prune: ${pruned[*]}" "${add}" "${del}" >/dev/null 2>&1 || rc=$?
    if [[ "${rc}" == "0" ]]; then
      echo "Pruned ${pruned[*]} from ${TARGET_BRANCH}."
    else
      echo "::warning::Could not prune ${pruned[*]} from ${TARGET_BRANCH}; the next run tries again."
    fi
    rm -rf "${add}"
  fi
  rm -f "${del}"
}

main() {
  local branch dir
  branch="$(current_branch)"
  if ! dir="$(target_dir "${branch}")"; then
    echo "::warning::Branch '${branch}' does not match any known overlay. Skipping."
    set_output updated false
    return 0
  fi
  # Explicit returns: a caller that tests main's status switches off `set -e` inside it.
  fetch_target || return 1
  ensure_target_branch || return 1
  if ! guard_newer_or_equal "${dir}"; then
    set_output updated false
    return 0
  fi
  publish_dir "${dir}" || return 1
  # Pruning is best effort and never fails the run.
  fetch_target || return 0
  prune_branch_dirs "${dir}" || true
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  main "$@"
fi

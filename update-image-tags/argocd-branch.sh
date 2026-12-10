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
# Optional: RETRY_SLEEP_MAX, the longest wait in seconds before a retry (default 5).
# Test seams: COMPARE_CMD, CREATE_BRANCH_CMD and PUBLISH_CMD replace the GitHub API calls.
#
# Functions report failure with an explicit `return 1`: most are called where `set -e` is off.

TARGET_BRANCH="argocd"
TARGET_REF="refs/argocd-branch/head"
STATE_FILE=".argocd-branch.yaml"
MAX_ATTEMPTS=5
# A path CI may set: keys of letters, digits, "_" and "-", optional [n] indexes, joined by dots.
# Anything else would be read by yq as an expression.
TAG_PATH_PATTERN='^[A-Za-z0-9_-]+(\[[0-9]+\])*(\.[A-Za-z0-9_-]+(\[[0-9]+\])*)*$'
VALUES_FILE_PATTERN='^[A-Za-z0-9._/-]+$'
TARGET_HEAD=""

# --- Mode, directory, slug

# branch_mode_enabled <apps.yaml>: true only for the boolean `argocdBranch: true`.
branch_mode_enabled() {
  [[ -f "$1" ]] || return 1
  [[ "$(yq e '.argocdBranch == true and (.argocdBranch | tag) == "!!bool"' "$1" 2>/dev/null)" == "true" ]]
}

# branch_mode_valid <apps.yaml>: fails when `argocdBranch` is set to something other than the
# booleans true and false (a quoted "true", yes, 1). Helm would read some of those as true while
# this action reads them as false, and the platform would then deploy from a branch nobody writes.
branch_mode_valid() {
  local tag
  [[ -f "$1" ]] || return 0
  # A file yq cannot read may well opt in: stop, rather than fall back to committing to the
  # working branch.
  if ! tag="$(yq e '.argocdBranch | tag' "$1" 2>/dev/null)"; then
    echo "::error::Could not read $1."
    return 1
  fi
  if [[ "${tag}" != "!!bool" && "${tag}" != "!!null" ]]; then
    echo "::error::argocdBranch in $1 must be true or false, unquoted."
    return 1
  fi
}

# branch_slug <branch>: the branch name in lower case with every character outside [a-z0-9._-]
# replaced by "-" (per character, not per byte; not truncated), then "-" and the first 8 hex digits
# of the SHA-256 of the exact name. The hash keeps names apart that clean to the same text
# (feature/a_b and feature/a-b do not, feature/x#1 and feature/x$1 do). The platform computes the
# same slug.
branch_slug() {
  local clean hash
  clean="$(printf '%s' "$1" | LC_ALL=C.UTF-8 tr '[:upper:]' '[:lower:]' | LC_ALL=C.UTF-8 sed 's/[^a-z0-9._-]/-/g')"
  hash="$(printf '%s' "$1" | sha256sum | cut -c1-8)"
  [[ "${hash}" =~ ^[0-9a-f]{8}$ ]] || return 1
  printf '%s-%s\n' "${clean}" "${hash}"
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
    feature/* | hotfix/* | epic/*)
      local slug
      slug="$(branch_slug "$1")" || return 1
      echo "branches/${slug}"
      ;;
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
  git -c core.quotePath=false ls-tree -r --name-only "${TARGET_REF}" -- "$1/" | sed "s|^$1/||"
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

# guard_newer_or_equal <dir>: decides whether this run may write the directory, so a slow old run
# cannot overwrite a newer copy. Returns 0 to proceed: no previous copy, the same commit, a newer
# one, a rebased branch (diverged), or a recorded commit GitHub no longer knows. Returns 1 to skip:
# the commit being copied is behind the recorded one. Returns 2 when the comparison failed for any
# other reason: that proves nothing, and the run must not publish on it.
guard_newer_or_equal() {
  local recorded head status errors
  recorded="$(prev_state "$1" '.sourceCommit // ""')"
  head="$(source_commit)"
  [[ -n "${recorded}" && "${recorded}" != "${head}" ]] || return 0
  errors="$(mktemp)"
  if ! status="$(compare_commits "${recorded}" "${head}" 2> "${errors}")"; then
    if grep -qiE 'HTTP 404|not found|no common ancestor' "${errors}"; then
      rm -f "${errors}"
      return 0
    fi
    cat "${errors}"
    rm -f "${errors}"
    echo "::error::Could not compare this run's commit with the one $1 on ${TARGET_BRANCH} was copied from" \
      "(${recorded:0:7}). Nothing published; run the workflow again."
    return 2
  fi
  rm -f "${errors}"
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

# set_string <file> <path> <value>: fails also when the value did not land. yq changes nothing,
# without an error, when a key on the way holds a scalar.
set_string() {
  V="$3" yq e -i ".$2 = strenv(V)" "$1" || return 1
  [[ "$(yq e ".$2" "$1")" == "$3" ]]
}

valid_tag_path() {
  [[ "$1" =~ ${TAG_PATH_PATTERN} ]]
}

# clean_values_file <path>: the path without a leading "./". Fails unless it is a plain relative
# path that stays inside its directory and is not the state file.
clean_values_file() {
  local f="$1"
  while [[ "${f}" == ./* ]]; do f="${f#./}"; done
  [[ "${f}" =~ ${VALUES_FILE_PATTERN} ]] || return 1
  [[ "${f}" != /* && "${f}" != */ && "${f}" != *//* && "${f}" != "${STATE_FILE}" ]] || return 1
  case "/${f}/" in */../* | */./*) return 1 ;; esac
  printf '%s\n' "${f}"
}

# has_symlink <root> <relative path>: true when the file or a directory on the way below <root> is
# a symbolic link. A link could copy a file from outside the overlay (or outside the repository) to the branch.
has_symlink() {
  local p="$1" seg rest="$2"
  while [[ -n "${rest}" ]]; do
    seg="${rest%%/*}"
    p="${p}/${seg}"
    [[ ! -L "${p}" ]] || return 0
    [[ "${rest}" == */* ]] || break
    rest="${rest#*/}"
  done
  return 1
}

# valid_yaml <file>
valid_yaml() {
  yq e '.' "$1" >/dev/null 2>&1
}

# build_dir <dir> <out>: write the complete new content of <dir> into the empty directory <out>:
# the values file of every app of the overlay's apps.yaml, and the state file. Fails rather than
# write a copy that differs from what the source and the previous copy say.
build_dir() {
  local -  # `set -f` below ends with the function
  local dir="$1" out="$2" branch overlay apps raw files f clean src prev paths path value entry image
  local yq_path latest own state="$2/${STATE_FILE}" own_listed="false" has_prev
  branch="$(current_branch)"
  overlay="$(overlay_for "${branch}")" || return 1
  apps="k8s/${overlay}/apps.yaml"

  if has_symlink "." "${apps}"; then
    echo "::error::${apps} is, or is inside, a symbolic link. Only regular files are read."
    return 1
  fi
  if ! own="$(clean_values_file "${VALUES_FILE}")"; then
    echo "::error::The values-file input '${VALUES_FILE}' must be a plain path inside k8s/${overlay}/."
    return 1
  fi
  if ! raw="$(yq e '.apps[].valuesFile // ""' "${apps}" 2>/dev/null)"; then
    echo "::error::Could not read the apps of ${apps}."
    return 1
  fi
  files=""
  while read -r f; do
    [[ -n "${f}" ]] || continue
    if ! clean="$(clean_values_file "${f}")"; then
      echo "::error::valuesFile '${f}' in ${apps} must be a plain path inside k8s/${overlay}/" \
        "(letters, digits, '.', '_', '-' and '/'; no '..'; not ${STATE_FILE})."
      return 1
    fi
    files+="${clean}"$'\n'
  done <<<"${raw}"
  files="$(sort -u <<<"${files}")"

  echo "# Written by CI (update-image-tags). Do not edit." > "${state}" || return 1
  SB="${branch}" SC="$(source_commit)" \
    yq e -n '.sourceBranch = strenv(SB) | .sourceCommit = strenv(SC) | .tagPaths = {}' >> "${state}" || return 1

  prev="$(mktemp)"
  if prev_file "${dir}" "${STATE_FILE}" > "${prev}" && ! valid_yaml "${prev}"; then
    echo "::error::${dir}/${STATE_FILE} on ${TARGET_BRANCH}, the state of the previous copy, is not valid YAML." \
      "Repair it with a pull request against ${TARGET_BRANCH}."
    rm -f "${prev}"
    return 1
  fi

  while read -r f; do
    [[ -n "${f}" ]] || continue
    src="k8s/${overlay}/${f}"
    if has_symlink "." "${src}"; then
      echo "::error::valuesFile ${src} is, or is inside, a symbolic link. Only regular files are copied."
      rm -f "${prev}"
      return 1
    fi
    if [[ ! -f "${src}" ]]; then
      echo "::error::${apps} names ${src}, which does not exist."
      rm -f "${prev}"
      return 1
    fi
    if ! { mkdir -p "$(dirname "${out}/${f}")" && cp "${src}" "${out}/${f}"; }; then
      echo "::error::Could not copy ${src}."
      rm -f "${prev}"
      return 1
    fi

    if [[ "${f}" == "${own}" ]]; then
      own_listed="true"
      continue
    fi
    # Another app's file: the tags CI set there earlier stay as they are in the previous copy.
    prev_file "${dir}" "${f}" > "${prev}" 2>/dev/null || continue
    if ! valid_yaml "${prev}"; then
      echo "::error::The previous copy of ${f} (${dir}/${f} on ${TARGET_BRANCH}) is not valid YAML." \
        "Repair it with a pull request against ${TARGET_BRANCH}."
      rm -f "${prev}"
      return 1
    fi
    if ! paths="$(F="${f}" prev_state "${dir}" '(.tagPaths[strenv(F)] // [])[]' 2>/dev/null)"; then
      echo "::error::Could not read tagPaths in ${dir}/${STATE_FILE} on ${TARGET_BRANCH}."
      rm -f "${prev}"
      return 1
    fi
    while read -r path; do
      [[ -n "${path}" ]] || continue
      if ! valid_tag_path "${path}"; then
        echo "::error::tagPaths in ${dir}/${STATE_FILE} on ${TARGET_BRANCH} has an entry that is not a plain path."
        rm -f "${prev}"
        return 1
      fi
      if ! value="$(value_at "${prev}" "${path}" 2>/dev/null)"; then
        echo "::error::Could not read ${path} in the previous copy of ${f}."
        rm -f "${prev}"
        return 1
      fi
      [[ -n "${value}" ]] || continue
      if ! set_string "${out}/${f}" "${path}" "${value}" 2>/dev/null ||
        ! F="${f}" P="${path}" yq e -i '.tagPaths[strenv(F)] += [strenv(P)]' "${state}"; then
        echo "::error::Could not set ${path} in the copy of ${src}."
        rm -f "${prev}"
        return 1
      fi
    done <<<"${paths}"
  done <<<"${files}"

  if [[ -z "${files}" ]]; then
    echo "::warning::${apps} lists no values files: the files of ${dir} on ${TARGET_BRANCH} are removed."
    rm -f "${prev}"
    return 0
  fi
  if [[ "${own_listed}" != "true" ]]; then
    echo "::warning::${apps} has no app with valuesFile '${VALUES_FILE}': no image tags set."
    rm -f "${prev}"
    return 0
  fi

  # This invocation's own file: one tag per image.
  f="${own}"
  has_prev="false"
  if prev_file "${dir}" "${f}" > "${prev}" 2>/dev/null; then
    has_prev="true"
    if ! valid_yaml "${prev}"; then
      echo "::error::The previous copy of ${f} (${dir}/${f} on ${TARGET_BRANCH}) is not valid YAML." \
        "Repair it with a pull request against ${TARGET_BRANCH}."
      rm -f "${prev}"
      return 1
    fi
  fi
  set -f
  # shellcheck disable=SC2086  # IMAGE_NAMES is a space-separated list
  for entry in ${IMAGE_NAMES}; do
    image="${entry%%=*}"
    if [[ "${entry}" == *"="* ]]; then yq_path="${entry#*=}"; else yq_path="${image}.image"; fi
    path="${yq_path}.tag"
    if ! valid_tag_path "${path}"; then
      echo "::error::image-names entry '${entry}': '${yq_path}' must be a plain path" \
        "(keys of letters, digits, '_' and '-', joined by dots)."
      rm -f "${prev}"
      return 1
    fi

    # Default: the previous copy's tag; on the first copy, the source file's (the seed).
    value=""
    if [[ "${has_prev}" == "true" ]] && ! value="$(value_at "${prev}" "${path}" 2>/dev/null)"; then
      echo "::error::Could not read ${path} in the previous copy of ${f}."
      rm -f "${prev}"
      return 1
    fi
    if [[ -z "${value}" ]] && ! value="$(value_at "${out}/${f}" "${path}" 2>/dev/null)"; then
      echo "::error::Could not read ${path} in k8s/${overlay}/${f}."
      rm -f "${prev}"
      return 1
    fi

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
      if ! set_string "${out}/${f}" "${path}" "${value}" 2>/dev/null; then
        echo "::error::Could not set ${path} in the copy of k8s/${overlay}/${f}."
        rm -f "${prev}"
        return 1
      fi
    else
      # Publishing without it would deploy whatever image the chart defaults to.
      echo "::error::No tag for ${image} (${path}): none built from this commit in the registry, none in" \
        "the previous copy, none in k8s/${overlay}/${f}. Set one there as the seed."
      rm -f "${prev}"
      return 1
    fi
    if ! F="${f}" P="${path}" yq e -i '.tagPaths[strenv(F)] += [strenv(P)]' "${state}"; then
      rm -f "${prev}"
      return 1
    fi
  done
  rm -f "${prev}"
}

# --- Publishing

# commit_changes <headline> <add-root> <deletions-file>: one commit on the argocd branch on top of
# TARGET_HEAD, adding every file under <add-root> (paths relative to it) and deleting the listed
# paths. Prints the commit's sha. Exit 3: the branch moved since it was fetched. Exit 4: the token
# may not push there. The commit goes through the GraphQL API, so GitHub signs it and attributes
# it to the token's owner.
commit_changes() {
  local headline="$1" add="$2" del="$3" work list f response errors oid all
  if [[ -n "${PUBLISH_CMD:-}" ]]; then
    "${PUBLISH_CMD}" "${headline}" "${add}" "${del}" "${TARGET_HEAD}"
    return
  fi
  work="$(mktemp -d)"
  : > "${work}/additions.ndjson"
  if ! list="$(cd "${add}" && find . -type f | sed 's|^\./||' | sort)"; then
    rm -rf "${work}"
    return 1
  fi
  while read -r f; do
    [[ -n "${f}" ]] || continue
    # Contents go through a file: as an argument a large file would exceed the system's limit.
    if ! base64 -w0 "${add}/${f}" > "${work}/contents" ||
      ! jq -n --arg path "${f}" --rawfile contents "${work}/contents" \
        '{path: $path, contents: $contents}' >> "${work}/additions.ndjson"; then
      echo "::error::Could not read ${f} for the commit." >&2
      rm -rf "${work}"
      return 1
    fi
  done <<<"${list}"
  if ! jq -s . "${work}/additions.ndjson" > "${work}/additions.json" ||
    ! jq -R 'select(length > 0) | {path: .}' "${del}" > "${work}/deletions.ndjson" ||
    ! jq -s . "${work}/deletions.ndjson" > "${work}/deletions.json" ||
    ! jq -n \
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
      }' > "${work}/payload.json"; then
    echo "::error::Could not build the commit request." >&2
    rm -rf "${work}"
    return 1
  fi
  # gh's own messages stay out of the response, which must be JSON.
  response="$(gh api graphql --input - < "${work}/payload.json" 2> "${work}/stderr")" || true
  errors="$(cat "${work}/stderr")"
  rm -rf "${work}"
  oid="$(jq -r '.data.createCommitOnBranch.commit.oid // empty' <<<"${response}" 2>/dev/null)" || oid=""
  if [[ "${oid}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "${oid}"
    return 0
  fi
  all="${response}"$'\n'"${errors}"
  if grep -qiE 'expected branch to point to|but expected|STALE_DATA|was modified' <<<"${all}"; then
    return 3
  fi
  echo "${all}" >&2
  if grep -qiE 'rule violations|protected branch|not accessible|FORBIDDEN|permission' <<<"${all}"; then
    return 4
  fi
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
        # Runs for several environments that finish together would otherwise collide again.
        if ((${RETRY_SLEEP_MAX:-5} > 0)); then
          sleep "$((RANDOM % (${RETRY_SLEEP_MAX:-5} + 1)))"
        fi
        fetch_target || return 1
        rc=0
        guard_newer_or_equal "${dir}" || rc=$?
        if [[ "${rc}" == "1" ]]; then
          set_output updated false
          return 0
        elif [[ "${rc}" != "0" ]]; then
          return 1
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

# prune_branch_dirs <current dir>: delete the branches/<slug>/ directories that no existing branch
# maps to. Best effort: a failure is a warning, the next run tries again.
prune_branch_dirs() {
  local current="$1" heads ref dir state_path live=$'\n' add del pruned=() rc errors
  [[ -n "${TARGET_HEAD}" ]] || return 0
  if ! heads="$(git ls-remote --heads origin 2>/dev/null)" || [[ -z "${heads}" ]]; then
    echo "::warning::Could not list the branches of origin; nothing pruned."
    return 0
  fi
  while read -r _ ref; do
    dir="$(target_dir "${ref#refs/heads/}")" || continue
    live+="${dir}"$'\n'
  done <<<"${heads}"

  del="$(mktemp)"
  while read -r state_path; do
    [[ -n "${state_path}" ]] || continue
    dir="${state_path%/"${STATE_FILE}"}"
    [[ "${dir}" != "${current}" && "${live}" != *$'\n'"${dir}"$'\n'* ]] || continue
    git -c core.quotePath=false ls-tree -r --name-only "${TARGET_REF}" -- "${dir}/" >> "${del}"
    pruned+=("${dir}")
  done < <(git -c core.quotePath=false ls-tree -r --name-only "${TARGET_REF}" -- branches/ |
    grep -E "^branches/[^/]+/${STATE_FILE//./\\.}\$" || true)

  if ((${#pruned[@]})); then
    add="$(mktemp -d)"
    rc=0
    errors="$(commit_changes "prune: ${pruned[*]}" "${add}" "${del}" 2>&1 >/dev/null)" || rc=$?
    if [[ "${rc}" == "0" ]]; then
      echo "Pruned ${pruned[*]} from ${TARGET_BRANCH}."
    else
      [[ -z "${errors}" ]] || echo "${errors}"
      echo "::warning::Could not prune ${pruned[*]} from ${TARGET_BRANCH}; the next run tries again."
    fi
    rm -rf "${add}"
  fi
  rm -f "${del}"
}

main() {
  local branch dir rc=0
  branch="$(current_branch)"
  if ! dir="$(target_dir "${branch}")"; then
    echo "::warning::Branch '${branch}' does not match any known overlay. Skipping."
    set_output updated false
    return 0
  fi
  # Explicit returns: a caller that tests main's status switches off `set -e` inside it.
  fetch_target || return 1
  ensure_target_branch || return 1
  guard_newer_or_equal "${dir}" || rc=$?
  if [[ "${rc}" == "1" ]]; then
    set_output updated false
    return 0
  elif [[ "${rc}" != "0" ]]; then
    return 1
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

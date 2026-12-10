#!/usr/bin/env bash
# Runs every tests/test-*.sh. Needs bash, git, jq and mikefarah yq v4.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
rc=0
for f in test-*.sh; do
  echo "== ${f}"
  bash "${f}" || rc=1
done
exit "${rc}"

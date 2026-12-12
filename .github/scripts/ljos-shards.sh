#!/usr/bin/env bash
# Says which of a Ljós workflow's scenario shards a run needs, as `shards=<JSON list>` for
# $GITHUB_OUTPUT, a list of SHARDS' entries:
#   schedule, workflow_dispatch   all of them: ci.yml's main check (a called workflow has
#                                 its caller's event) or a dispatch of the workflow itself
#   pull_request                  all of them when it changes CLIENT, the code the shards
#                                 test; else the entries whose `globs` name a features/
#                                 directory it changes; else none, and the main check
#                                 runs them
#   push                          none: the main check runs them
#
# Usage: ljos-shards.sh   (EVENT, SHARDS: a JSON list, CLIENT: an extended regex of paths;
#   HEAD a pull request's merge commit, with its parent)
set -euo pipefail

shards=$(jq -c . <<<"${SHARDS:?}")
case "${EVENT:?}" in
  schedule | workflow_dispatch)
    echo "shards=$shards"
    exit 0
    ;;
  pull_request) ;;
  *)
    echo "shards=[]"
    exit 0
    ;;
esac

changed=$(git diff --no-renames --name-only HEAD^1 HEAD)
if grep -qE "${CLIENT:?}" <<<"$changed"; then
  echo "shards=$shards"
  exit 0
fi

# A glob's directory is its first segment (`navigation/*` is navigation); entries
# without globs (the phone's shares, split by hash) hold every directory, so none is picked.
dirs=$(sed -nE 's|^features/([^/]+)/.*|\1|p' <<<"$changed" | jq -Rsc 'split("\n") | map(select(. != ""))')
echo "shards=$(jq -c --argjson dirs "$dirs" \
  'map(select(type == "object" and (.globs | split(" ") | map(split("/")[0]) | any(IN($dirs[])))))' <<<"$shards")"

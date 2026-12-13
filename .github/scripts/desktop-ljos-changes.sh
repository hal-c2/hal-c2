#!/usr/bin/env bash
# Says which conditional jobs of desktop-ljos.yml a commit needs, as `name=value`
# lines for $GITHUB_OUTPUT:
#   macos    "true" or "false" — run the macOS compile check
#
# Run with HEAD a pull request's merge commit, so HEAD^1..HEAD is the whole
# change (same convention as ci-changes.sh). The argument says how to decide:
#   all      every conditional job (ci.yml's main check, which calls the
#            workflow only when the desktop changed since `verified`, and a
#            dispatch)
#   diff     only what the change touches (pull_request)
#
# Set CI_CHANGED_FILES (newline-separated paths) to test without git.
set -euo pipefail

# Rust, Cargo, and toolchain inputs for apps/desktop-ljos (plus its path
# dependency native/syntax and this workflow/script itself). QML-only,
# feature-only, plugin-only, audit-only, and doc-only changes do not match.
macos_inputs='^(apps/desktop-ljos/(.+\.rs|(.+/)?Cargo\.(toml|lock)|\.cargo/.+|mise\.toml)|native/syntax/((.+/)?Cargo\.(toml|lock)|.+\.rs)|\.github/(workflows/desktop-ljos\.yml|scripts/desktop-ljos-changes\.sh))$'

mode=${1:-diff}
if [ "$mode" = all ] || { [ -z "${CI_CHANGED_FILES+x}" ] && ! git rev-parse -q --verify HEAD^1 >/dev/null; }; then
  macos=true
else
  if [ -n "${CI_CHANGED_FILES+x}" ]; then
    changed=$CI_CHANGED_FILES
  else
    # Without rename detection a moved file lists both paths: it left one place and reached another.
    changed=$(git diff --no-renames --name-only "${CI_BASE:-HEAD^1}" HEAD)
  fi
  if [ -n "$(grep -E "$macos_inputs" <<<"$changed" || true)" ]; then
    macos=true
  else
    macos=false
  fi
fi

echo "macos=$macos"

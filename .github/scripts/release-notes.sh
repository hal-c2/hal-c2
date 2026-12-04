#!/usr/bin/env bash
# Prints the body of CHANGELOG.md's `## <version>` section (the heading may
# carry a date after the version), without the heading. Fails when the
# section is missing or holds only blank lines: the release workflow's
# preflight runs this to prove the notes exist, and its publish job runs it
# again for the draft release's notes, so both read the same words.
set -euo pipefail

version="${1:?usage: release-notes.sh <version> [changelog]}"
changelog="${2:-CHANGELOG.md}"

notes="$(awk -v heading="## $version" '
  $0 == heading || index($0, heading " ") == 1 { in_section = 1; next }
  in_section && /^## / { exit }
  in_section { print }
' "$changelog")"

# A section of blank lines is no notes.
if [[ -z "$(printf '%s' "$notes" | tr -d '[:space:]')" ]]; then
  echo "release-notes: no '## $version' section with content in $changelog" >&2
  exit 1
fi

# Trailing blank lines carry nothing; the leading one under the heading neither.
printf '%s\n' "$notes" | sed -e '1{/^$/d;}' -e '${/^$/d;}'

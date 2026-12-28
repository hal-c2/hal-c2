#!/usr/bin/env bash
# Says which of ci.yml's jobs a commit needs, as `name=value` lines for $GITHUB_OUTPUT:
#   mc, unit, props, tui   "true" or "false"
#   scenarios              a JSON list of the scenario groups to run
#   proofs                 a JSON list of the Maude proofs to run
#   desktop, phone         "true" or "false": the main check runs the Ljós shell's workflow
#                          (desktop.yml, mobile.yml), scenarios included. A pull
#                          request runs their quick tier in those workflows instead.
#
# Run with HEAD a pull request's merge commit or a push to main, so HEAD^1..HEAD is the
# whole change, unless a push to main holds several commits (a rebase merge). Then it is
# the last one, and at worst that merge's build isn't saved until the next. The main check
# sets CI_BASE to `verified`, which replaces HEAD^1. The argument says how much to test:
#   all       every job (the nightly run)
#   merged    only mc_check, whose build is what every pull request restores: the merge's
#             tests already ran on its pull request, and the nightly run covers the rest
#   check     what the change needs (the main check, of the commits since `verified`)
#   pr        what the change needs of the quick tier: mc_check, unit tests and the TUI.
#             Properties, scenarios and proofs wait for the main check
#   skip      nothing: the main check has nothing new to look at (main-check-base.sh)
#
# `ci-changes.sh files <group>` lists the feature files a scenario group runs instead, for
# its job.
#
# Each path list names what a job cannot depend on, not what it does: a path no one
# thought of runs everything.
# -f: a group's patterns are matched here, never expanded.
set -eufo pipefail

not_mc='^(docs/|apps/(tui|mobile)/|assets/|[^/]*\.md$|(.*/)?README\.md$)'
not_tui='^(docs/|apps/(server-ex|mobile)/|native/(agent-microvm|hyprland-snap-shot|libghostty-vt|machine-files|mermaid|pid-kill|resource-monitor|syntax)/|assets/|[^/]*\.md$)'
# test/support is shared by every tier, so it is in none of these. Unit tests read neither
# features/ nor test/steps/, which only scenarios_test.exs loads.
not_unit='^(features/|apps/server-ex/(prop|proof|test/steps)/)'
not_props='^(features/|apps/server-ex/(proof|test/steps|test/hal_c2)/)'
not_scenarios='^apps/server-ex/((prop|proof)/|test/hal_c2/)'
scenarios_test=apps/server-ex/test/hal_c2/scenarios_test.exs

# Each group is a job, and names directories under features/, or `dir/pattern` for some of a
# directory's files. A file runs in the first group that names it, and in `rest` when none
# does, new directories included. Sized to end well inside the Scenarios step's limit
# (ci.yml): on 2026-12-27 plugins took 18 of the 36 minutes `rest` then needed, and
# providers would take 29, of which 12 are now with threads, which took 8. On 2026-12-28
# agent-code-review took 21 of source-control's 35: each of its scenarios installs the
# plugin, which compiles it.
scenario_groups=("mc/orchestration" "providers/[a-c]*" "threads providers/[d-z]*" "source-control/agent-code-review*" "source-control" "mc/platform parity connections" "settings terminal files" "plugins" "rest")

# The group that runs a feature file, given its path under features/.
group_of() {
  local group entry
  for group in "${scenario_groups[@]}"; do
    for entry in $group; do
      # shellcheck disable=SC2053 # the entry is a pattern
      if [[ $1 == $entry/* || $1 == $entry ]]; then
        echo "$group"
        return
      fi
    done
  done
  echo rest
}

if [ "${1:-}" = files ]; then
  found=$(git -C "$(dirname "$0")/../.." ls-files 'features/*.feature' | sed 's|^features/||' \
    | while read -r feature; do
      if [ "$(group_of "$feature")" = "$2" ]; then echo "$feature"; fi
    done)
  if [ -z "$found" ]; then
    echo "ci-changes: no feature file is in the group '$2'" >&2
    exit 1
  fi
  echo "$found"
  exit
fi

# A model check depends on the model and how it is checked, never on the MC's code:
# `mix proof --only` in mc_check holds the model to the code on every change. So a proof
# runs only when its model does, or when what every proof runs on changes.
all_proofs='^(apps/server-ex/(mix\.exs|mix\.lock|config/proof\.exs|proof/support/|proof/test_helper\.exs)|\.github/(workflows/ci\.yml|scripts/ci-changes\.sh|actions/setup-mc/))'

# What each Ljós shell builds from, or holds scenarios of in its RATCHET. Unlike the lists
# above, these name what it does depend on, as its workflow's pull_request paths do.
desktop_inputs='^(apps/desktop/|packages/qml/|apps/server-ex/VERSION$|features/|plugins/|native/syntax/|mise-tasks/((desktop|qml)/|_lib/design-audit\.sh$)|\.github/(workflows/(ci|desktop)\.yml|scripts/ci-changes\.sh)$)'
phone_inputs='^(apps/(mobile|desktop)/|packages/qml/|features/|plugins/|mise-tasks/(mobile/audit|_lib/design-audit\.sh)$|\.github/(workflows/(ci|mobile)\.yml|scripts/ci-changes\.sh)$)'

proofs=$(git ls-tree --name-only HEAD apps/server-ex/proof/hal_c2/ | sed -nE 's|.*/(.*)_proof_test\.exs$|\1|p')

# Whether anything changed outside the paths a job cannot depend on. Not `| grep -q .`: it
# exits at its first match, and pipefail then reads the writer's SIGPIPE as nothing changed.
needed() {
  [ -n "$(grep -vE "$not_mc" <<<"$changed" | grep -vE "$1" || true)" ] && echo true || echo false
}

# The groups holding the changed scenarios, or all of them when more than scenarios changed.
scenario_groups_for() {
  local inputs
  inputs=$(grep -vE "$not_mc" <<<"$changed" | grep -vE "$not_scenarios" || true)
  if [ -z "$inputs" ] && ! grep -qFx "$scenarios_test" <<<"$changed"; then
    return
  fi
  if grep -qvE '^features/.*\.feature$' <<<"$inputs" || grep -qFx "$scenarios_test" <<<"$changed"; then
    printf '%s\n' "${scenario_groups[@]}"
    return
  fi
  while read -r feature; do
    group_of "${feature#features/}"
  done <<<"$inputs"
}

mode=${1:-pr}
if [ "$mode" = skip ]; then
  mc=false unit=false props=false tui=false scenarios='' selected='' desktop=false phone=false
elif [ "$mode" = all ] || ! git rev-parse -q --verify HEAD^1 >/dev/null; then
  mc=true unit=true props=true tui=true selected=$proofs desktop=true phone=true
  scenarios=$(printf '%s\n' "${scenario_groups[@]}")
else
  # Without rename detection a moved file lists both paths: it left one place and reached another.
  changed=$(git diff --no-renames --name-only "${CI_BASE:-HEAD^1}" HEAD)
  mc=$(needed '^$')
  desktop=false phone=false
  if [ "$mode" = check ]; then
    if grep -qE "$desktop_inputs" <<<"$changed"; then desktop=true; fi
    if grep -qE "$phone_inputs" <<<"$changed"; then phone=true; fi
  fi
  if [ "$mode" = merged ]; then
    unit=false props=false tui=false scenarios='' selected=''
  else
    unit=$(needed "$not_unit")
    props=$(needed "$not_props")
    scenarios=$(scenario_groups_for | sort -u)
    tui=false
    if grep -qvE "$not_tui" <<<"$changed"; then tui=true; fi
    if grep -qE "$all_proofs" <<<"$changed"; then
      selected=$proofs
    else
      touched=$(sed -nE 's#^apps/server-ex/proof/(hal_c2/(.*)_proof_test\.exs|models/(.*)\.maude)$#\2\3#p' <<<"$changed" | sort -u)
      # A proof deleted by this change has nothing left to run.
      selected=$(grep -Fx -f <(printf '%s\n' "$proofs") <<<"$touched" || true)
    fi
    if [ "$mode" = pr ]; then
      props=false scenarios='' selected=''
    fi
  fi
fi

json_list() { jq -Rsc 'split("\n") | map(select(. != ""))' <<<"$1"; }

# A proof whose checks outrun one job tags some of them `@tag shard: :name`; each shard
# is a job of its own (`proof:name`), and `proof` runs the checks no shard has. The tags
# are read from HEAD, not the working tree: the `changes` job checks out only .github.
with_shards() {
  local proof file source
  while read -r proof; do
    [ -n "$proof" ] || continue
    echo "$proof"
    file="apps/server-ex/proof/hal_c2/${proof}_proof_test.exs"
    if ! source=$(git show "HEAD:$file"); then
      echo "ci-changes: can't read $file at HEAD to find its shards" >&2
      return 1
    fi
    sed -nE 's/^ *@tag shard: :([a-z_]+)$/\1/p' <<<"$source" | sort -u | sed "s/^/$proof:/"
  done <<<"$1"
}

# Before any output, so a failed read fails the step instead of emitting a short list.
proof_jobs=$(with_shards "$selected")

echo "mc=$mc"
echo "unit=$unit"
echo "props=$props"
echo "tui=$tui"
echo "scenarios=$(json_list "$scenarios")"
echo "proofs=$(json_list "$proof_jobs")"
echo "desktop=$desktop"
echo "phone=$phone"

#!/usr/bin/env bash
# The merge queue (.github/workflows/merge-queue.yml). A pull request joins it with the
# `merge` label and leaves when the label goes. One batch at a time: main with every queued
# PR whose own `CI result` passed merged in, in the order they were labelled, pushed as the
# `merge-batch` branch. ci.yml tests the batch in full (`queue` set; its last job is
# `Merge batch`, the check main's ruleset requires) and wakes this again when it ends:
#   passed     main fast-forwards to the batch, which marks its PRs merged
#   failed     a lone PR leaves the queue with the failed jobs and tests on its PR. A bigger
#              batch splits: its first half tests alone, and merges when it passes, while
#              the rest go in the next batch. A culprit among n PRs costs about log2(n)
#              runs, and the PRs beside it merge on the way
#   cancelled  with no job failed (someone cancelled it): the queue builds a new batch.
#              Deleting the `merge-batch` branch does the same
# A batch whose PRs changed while it tested (a push, the label gone, back to draft) or whose
# main moved does not merge, and the next batch tests them as they are now.
#
# A PR that conflicts with main leaves the queue with a comment. One that conflicts only
# with a PR ahead of it in the batch stays queued for the next batch.
#
# Every step reads its state from GitHub and the branches, so a run that is missed or runs
# twice does no harm: the next one finds the same state.
#
# Usage: merge-queue.sh   (GH_TOKEN, GITHUB_REPOSITORY; run in a clone whose origin pushes
#   with the merge queue's deploy key; DRY_RUN=1 changes nothing and says what it would do)
set -euo pipefail

repo=${GITHUB_REPOSITORY:?}
label=${MERGE_LABEL:-merge}
branch=${MERGE_BRANCH:-merge-batch}
max=${MAX_BATCH:-8}
here=$(cd "$(dirname "$0")" && pwd)

act() {
  if [ -n "${DRY_RUN:-}" ]; then echo "would run: $*"; else "$@"; fi
}

# Takes a PR out of the queue and tells it why.
gone=" "
leave() { # number body
  echo "#$1 leaves the queue"
  gone+="$1 "
  act gh api --silent -X DELETE "repos/$repo/issues/$1/labels/$label" || true
  act gh pr comment "$1" --repo "$repo" --body "$2

Label it \`$label\` again to requeue it."
}

# The open PRs with the label, in the order they were labelled, one tab-separated line each:
#   number  head commit  ci (pass, pending, fail)  draft (true/false)  head owner  head branch  title
# shellcheck disable=SC2016 # GraphQL variables, not shell ones
queued() {
  gh api graphql --paginate -F owner="${repo%/*}" -F name="${repo#*/}" -F label="$label" -f query='
    query($owner: String!, $name: String!, $label: String!, $endCursor: String) {
      repository(owner: $owner, name: $name) {
        pullRequests(states: OPEN, labels: [$label], first: 50, after: $endCursor) {
          pageInfo { hasNextPage endCursor }
          nodes {
            number isDraft headRefOid headRefName title
            headRepositoryOwner { login }
            timelineItems(itemTypes: [LABELED_EVENT], last: 20) {
              nodes { ... on LabeledEvent { createdAt label { name } } }
            }
            commits(last: 1) {
              nodes { commit { statusCheckRollup { contexts(first: 100) {
                nodes { ... on CheckRun { name status conclusion } }
              } } } }
            }
          }
        }
      }
    }' | jq -rs --arg label "$label" '
    map(.data.repository.pullRequests.nodes[])
    | map({
        number, isDraft, headRefOid, headRefName, title,
        owner: (.headRepositoryOwner.login // "-"),
        labelled: ([.timelineItems.nodes[] | select(.label.name == $label) | .createdAt] | max // ""),
        ci: ([.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]? | select(.name == "CI result")]
             | if any(.conclusion == "SUCCESS") then "pass"
               elif length == 0 or any(.status != "COMPLETED") then "pending"
               else "fail" end)
      })
    | sort_by(.labelled, .number)[]
    | [.number, .headRefOid, .ci, .isDraft, .owner, .headRefName, (.title | gsub("[\t\n]"; " "))]
    | @tsv'
}

# The PRs a batch holds, in the order they were merged in: number and the head it merged.
members() { # batch tip, its base
  git log --first-parent --merges --reverse --format='%s%x09%P' "$2..$1" |
    sed -nE 's/^Merge pull request #([0-9]+) .*\t[0-9a-f]+ ([0-9a-f]+)$/\1\t\2/p'
}

# The jobs of the batch's run, in its latest attempt.
run_jobs() {
  gh api "repos/$repo/actions/runs/$id/attempts/$attempt/jobs?per_page=100" --paginate |
    jq -s '{jobs: map(.jobs[])}'
}

drop_batch() {
  act git push -q origin ":refs/heads/$branch" || true
}

# Builds a batch on main from the queued PRs (only those named, when any are) and starts
# its tests. Fails when no PR could go in.
build() { # [numbers...]
  local only=" $* " number head ci draft owner ref title out rc merged=()
  git checkout -q --detach "$main"
  while IFS=$'\t' read -r number head ci draft owner ref title; do
    [ -n "$number" ] && [[ "$gone" != *" $number "* ]] || continue
    if [ "$only" != "  " ] && [[ "$only" != *" $number "* ]]; then continue; fi
    [ ${#merged[@]} -lt "$max" ] || break
    if [ "$draft" = true ]; then
      echo "#$number is a draft; it waits"
      continue
    fi
    case $ci in
      pending)
        echo "#$number waits for its own CI result"
        continue
        ;;
      fail)
        leave "$number" "Left the merge queue: this PR's own \`CI result\` failed on $head."
        continue
        ;;
    esac
    git fetch -q origin "refs/pull/$number/head"
    if [ "$(git rev-parse FETCH_HEAD)" != "$head" ]; then
      echo "#$number moved while the queue read it; it waits"
      continue
    fi
    # GitHub marks a PR merged a moment after main holds it.
    if git merge-base --is-ancestor "$head" "$main"; then
      echo "#$number is in main already"
      continue
    fi
    if out=$(git merge -q --no-ff --no-edit -m "Merge pull request #$number from $owner/$ref" -m "$title" "$head" 2>&1); then
      merged+=("$number")
      continue
    fi
    # A merge that stopped before it began leaves nothing to abort.
    git merge --abort 2>/dev/null || git reset -q --hard
    # merge-tree exits 1 for a conflict and more for an error: only a conflict with main
    # sends the PR away.
    rc=0
    git merge-tree --write-tree "$main" "$head" >/dev/null 2>&1 || rc=$?
    case $rc in
      0) echo "#$number conflicts with a PR ahead of it in this batch; it waits for the next" ;;
      1) leave "$number" "Left the merge queue: this PR conflicts with main. Merge main into it, or rebase it." ;;
      *) printf '#%s could not be merged; it waits:\n%s\n' "$number" "$out" ;;
    esac
  done <<<"$queue"

  if [ ${#merged[@]} -eq 0 ]; then
    echo "Nothing to test."
    return 1
  fi
  echo "Batch $(git rev-parse --short HEAD): ${merged[*]/#/#}"
  act git push -q -f origin "HEAD:refs/heads/$branch"
  act gh workflow run ci.yml --repo "$repo" --ref "$branch" -f queue=true
}

git config user.name "hal-c2 merge queue"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git fetch -q origin main
main=$(git rev-parse FETCH_HEAD)
queue=$(queued)
only=()

tip=$(git ls-remote origin "refs/heads/$branch" | cut -f1)
if [ -n "$tip" ]; then
  git fetch -q origin "$branch"
  run=$(gh api "repos/$repo/actions/workflows/ci.yml/runs?head_sha=$tip&event=workflow_dispatch&per_page=1" \
    --jq '.workflow_runs[0] // empty | [.id, .status, .conclusion // "-", .run_attempt, .html_url] | @tsv')
  if ! git merge-base --is-ancestor "$main" "$tip"; then
    echo "Main moved past batch $tip; it cannot merge."
    drop_batch
  elif [ -z "$run" ]; then
    # GitHub takes a few seconds to list a run it was just asked for.
    if [ $(($(date +%s) - $(git log -1 --format=%ct "$tip"))) -lt 300 ]; then
      echo "Batch $tip: its tests have not shown up yet."
      exit 0
    fi
    echo "Batch $tip never started its tests; starting them."
    act gh workflow run ci.yml --repo "$repo" --ref "$branch" -f queue=true
    exit 0
  else
    IFS=$'\t' read -r id status conclusion attempt url <<<"$run"
    jobs=$(run_jobs)
    # `Merge batch` starts once every test has ended, and wakes this from its last step, so
    # the run ends in seconds. Only the run's own conclusion tells a cancel from a timeout.
    if [ "$status" != completed ] &&
      jq -e 'any(.jobs[]; .name == "Merge batch" and (.status == "in_progress" or .status == "completed"))' <<<"$jobs" >/dev/null; then
      gh run watch "$id" --repo "$repo" --interval 10 >/dev/null || true
      IFS=$'\t' read -r status conclusion < <(gh api "repos/$repo/actions/runs/$id" \
        --jq '[.status, .conclusion // "-"] | @tsv')
      jobs=$(run_jobs)
    fi
    if [ "$status" != completed ]; then
      echo "Batch $tip is testing: $url"
      exit 0
    fi
    verdict=$(jq -r --arg run "$conclusion" 'first(.jobs[] | select(.name == "Merge batch")
                                             | .conclusion) // $run' <<<"$jobs")
    batch=$(members "$tip" "$main")
    # A member is unchanged when it is still queued, not as a draft, with the head the batch
    # merged. Read just now: a label taken off while the batch tested must stop its merge.
    queue=$(queued)
    changed=$(awk -F'\t' 'NR == FNR { if ($4 != "true") now[$1] = $2; next } now[$1] != $2 { print "#" $1 }' \
      <(printf '%s\n' "$queue") <(printf '%s\n' "$batch") | paste -sd' ')
    if [ "$verdict" = success ]; then
      if [ -n "$changed" ]; then
        echo "Batch $tip passed, but $changed changed since; testing again."
      else
        echo "Batch $tip passed: $url"
        act git push -q origin "$tip:refs/heads/main"
        main=$tip
        queue=$(queued)
      fi
      drop_batch
    else
      # A cancel leaves the tests cancelled, and `Merge batch` failed: it runs anyway.
      cancelled=$(jq -r --arg run "$conclusion" '$run == "cancelled" and all(.jobs[]
        | select(.name | startswith("Stop the queue run") or . == "CI result" or . == "Merge batch" | not);
        .conclusion != "failure")' <<<"$jobs")
      jobs=$(jq -c -f "$here/failed-jobs.jq" <<<"$jobs")
      count=$(grep -c . <<<"$batch" || true)
      if [ "$cancelled" = true ] || [ "$jobs" = "[]" ]; then
        echo "Batch $tip was cancelled with no job failed: $url"
      elif [ "$count" -eq 1 ]; then
        number=$(cut -f1 <<<"$batch")
        echo "Batch $tip failed, and #$number is its only PR: $url"
        if [ -z "$changed" ]; then
          leave "$number" "$("$here/merge-queue-report.sh" "$id" "$attempt" "$jobs")"
        fi
      else
        mapfile -t only < <(cut -f1 <<<"$batch" | head -n $(((count + 1) / 2)))
        echo "Batch $tip failed: $url. Testing its first half alone: ${only[*]/#/#}"
      fi
      drop_batch
    fi
  fi
fi

# A half whose PRs changed or left since gives way to everything queued.
build "${only[@]}" || { [ ${#only[@]} -gt 0 ] && build; } || true

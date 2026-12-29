# The one open issue a failing scheduled run keeps, by its label. main-check.sh and
# release-check.sh source this. Needs GH_TOKEN, GITHUB_REPOSITORY, GITHUB_SHA,
# GITHUB_SERVER_URL, RUN_ID and RUN_ATTEMPT.
repo=${GITHUB_REPOSITORY:?} sha=${GITHUB_SHA:?}
server=${GITHUB_SERVER_URL:-https://github.com}
run_url="$server/$repo/actions/runs/${RUN_ID:?}"
short=${sha:0:10}

# open_issue <label>: the number of the open issue, or nothing.
open_issue() {
  gh issue list --repo "$repo" --label "$1" --state open --limit 1 --json number --jq '.[0].number // empty'
}

# failed_jobs: this attempt's jobs that failed, were cancelled or timed out, one JSON object a line.
failed_jobs() {
  gh api --paginate "repos/$repo/actions/runs/$RUN_ID/attempts/${RUN_ATTEMPT:-1}/jobs" \
    --jq '.jobs[] | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out")
          | {id, name, html_url, conclusion, steps: [.steps[]? | select(.conclusion == "failure") | .name]}'
}

# file_issue <label> <the label's description> <title> <body>: comments on the open issue, or opens it.
file_issue() {
  local number
  number=$(open_issue "$1")
  if [ -n "$number" ]; then
    gh issue comment "$number" --repo "$repo" --body "$4"
    return
  fi
  gh label create "$1" --repo "$repo" --color B60205 --description "$2" 2>/dev/null || true
  gh issue create --repo "$repo" --label "$1" --title "$3" --body "$4"
}

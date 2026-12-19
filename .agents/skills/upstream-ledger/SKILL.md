---
name: upstream-ledger
description: Turn pull requests merged into upstream T3 Code (pingdotgg/t3code) into Gherkin scenarios in features/, so HAL-C2 keeps its behaviour while rewriting the code. Use when asked to catch up with upstream, ledger upstream changes, or run the scheduled upstream job.
---

# Ledger upstream T3 Code

HAL-C2 rewrites T3 Code, so upstream code does not port. Its behaviour does, and the
behaviour is ledgered in `features/` (read `features/README.md` first). This job reads what
upstream merged and records each behaviour HAL-C2 should have, already has, or declines.

## Get the batch

```bash
mise run upstream --limit 10        # the next 10 PRs after features/UPSTREAM, oldest first
mise run upstream --brief           # everything still to review, one line each
mise run upstream <from>..<to>      # an explicit upstream range
```

The digest prints each pull request's description, the areas it touched, any feature files
already citing it, and the commit to write to `features/UPSTREAM` when the batch is done.
Read the diff (`gh pr diff <n> --repo pingdotgg/t3code`) only when the description does not
say what a user can now do or observe.

If a previous upstream-ledger PR is still open, branch from its head and target it as the
base. Its `features/UPSTREAM` is already advanced, so the digest continues where it stopped.

## Decide each pull request

Every entry in the digest, pull request or direct commit, gets exactly one disposition
before the cursor moves past it:

- **carry**: new or changed behaviour HAL-C2 should have. Write or edit scenarios.
- **covered**: the ledger already says it. Add the PR URL to that file's `# Sources:` and, when
  it covers only some of the file, an `# Upstream #<n>` line above the scenarios it covers (see
  "Cite the pull request"). If upstream changed the behaviour, change the scenario, and mark it
  `@backlog` only if the MC or QML no longer does what it now says.
- **drop**: behaviour HAL-C2 decides not to have. Write it as a `@dropped` scenario with the
  reason in a comment, so the decision can be reviewed.
- **skip**: nothing user-observable. CI, release and build tooling, tests, refactors,
  store screenshots, upstream's hosting and analytics, and visual polish of the legacy
  web or React Native UI (alignment, spacing, icons). Write nothing.

A fix to the legacy clients can still carry: "the draft survives a reconnect" is behaviour
every HAL-C2 client owes, whichever codebase upstream fixed it in. A performance fix carries
only when it states a budget a client can be tested against.

## Write scenarios like the rest of the ledger

These are the mistakes the first upstream batch (hal-c2/hal-c2#10) made and review caught:

- **File by behaviour, never by source.** Put each scenario in the domain file where the
  behaviour lives (`threads/`, `providers/claude.feature`, ...). No `upstream-*.feature`.
- **Search before writing.** `grep -rn` the ledger for the behaviour's nouns. Re-adding a
  scenario that already passes, tagged `@backlog`, makes the ledger contradict itself.
- **One behaviour per scenario.** Do not bundle an invariant the MC already passes with a
  new one; the combined scenario gets the wrong status. Split it.
- **Status from evidence.** A new or changed scenario is `@backlog` unless a runner shows it
  passing: `mise run features:mc <file>` for `@mc`, and for each client surface that
  surface's runner (`features/README.md`), which must select the file and pass it (the
  desktop's and the phone's hold what passes in their `RATCHET`). A surface whose runner does
  not gets `@backlog-<surface>`; `mise run features:check` catches one missed. Upstream
  behaviour is usually new to the clients, so its client scenarios are usually `@backlog`.
- **A priority for new backlog work.** Give each new backlog scenario `@priority-high`,
  `@priority-low` or nothing (normal) by the rubric in `features/README.md`, consistent with
  its neighbours; a scenario added under a group tag inherits it.
- **Every surface tag that applies.** Anything a user sees needs client tags (`@shared`, or
  `@desktop` / `@mobile` / `@tui`), not only `@mc`, or the client runners never select it.
- **Existing plugin ids only.** `grep -rhoE '@plugin-[a-z0-9-]+' features | sort -u` lists
  them. Provider-specific behaviour carries its plugin tag; do not invent a family tag.
- **Declarative.** What the user does and observes, never widgets or layout, per the README.
- **Cite the pull request**, `https://github.com/pingdotgg/t3code/pull/<n>`, in the file's
  `# Sources:` block. A commit without a pull request is cited by the full commit URL the
  digest prints, never a bare hash. Then put `# Upstream #<n>: <what upstream did>`
  (`# Upstream <sha>: ...` with the full 40-character hash for a commit) directly above each
  scenario, `Rule`, `Examples` table or `Feature` it covers, where a tag line would go; a pull
  request the whole file comes from needs only the `# Sources:` line. The citation is what
  credits its authors: the [T3 Code Tracker](https://github.com/hal-c2/t3code-tracker-plugin) plugin lists every
  cited pull request with who wrote it and how far its scenarios have got, counting only
  the scenarios under its `# Upstream` lines (see `features/README.md`, Upstream).
- **Credit by name, not by trailer.** The digest's `By:` line is who wrote the pull request
  upstream. Name them in the PR description; never add them as `Co-authored-by` on a HAL-C2
  commit, which would say they wrote the scenarios.
- **Thank each person once.** The digest's `New to CREDITS.md:` line is who the ledger has
  not carried before. Add each to `CREDITS.md` in name order, `- [Name](https://github.com/<login>)`,
  or `- Name` when no account was found, in the same commit. When it says GitHub could not
  be asked, run the digest again rather than writing `- Name`. A `Link in CREDITS.md:`
  line names someone thanked before by name alone: turn their `- Name` line into the
  linked form, without mentioning them again. The PR description thanks
  them with an `@login` mention; that is their one notification. Everyone else is named
  without `@`, so nobody is pinged twice.
- **No review register.** Nothing under `docs/`. The PR description is the record.

## Finish

1. Write the digest's commit to `features/UPSTREAM`.
2. Run `mise run features:mc <each touched file>`, and `mise run features:tui <file>` for
   files with `@tui` or `@shared` scenarios. They parse the files and keep passing scenarios
   passing. If mix deps are missing, `mise run install:mc` first.
3. Commit as `test(features): ledger upstream T3 Code through <short sha>`. When asked for a
   PR, its description is one table row per digest entry: pull request or commit and title,
   its upstream authors from the `By:` line, disposition, and the scenario or reason in a
   few words. Below the table, a line thanking the newcomers by `@login` for the work
   HAL-C2 now carries.

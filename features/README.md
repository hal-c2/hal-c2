# HAL-C2 feature specifications

Every behaviour HAL-C2 has, will have, or has deliberately dropped is written here in Gherkin.
This tree is the ledger of what HAL-C2 does, including everything the surfaces it started from did.
Those surfaces are no longer in the tree:

| Removed                                              | Replaced by                        |
| ---------------------------------------------------- | ---------------------------------- |
| the Node server (`apps/server`)                      | the MC (`apps/server-ex`)          |
| the Electron desktop app (upstream's `apps/desktop`) | the Ljós desktop (`apps/desktop`)  |
| the Qt/QML desktop (`apps/desktop-qt`)               | the Ljós desktop (`apps/desktop`)  |
| the React Native app (upstream's `apps/mobile`)      | the Ljós phone app (`apps/mobile`) |
| the web app (`apps/web`)                             | nothing; there is no web client    |
|                                                      | the QML TUI (`apps/tui`)           |

A behaviour that is not in this tree does not exist as far as HAL-C2 is concerned.

## Layout

One directory per product domain, not per surface. Surfaces are tags.

| Directory         | Covers                                                                       |
| ----------------- | ---------------------------------------------------------------------------- |
| `threads/`        | thread list and lifecycle: create, fork, pin, snooze, archive, search, moves |
| `composer/`       | writing a turn: text, attachments, context references, editors, voice        |
| `timeline/`       | reading a thread: messages, tool calls, approvals, plans, activity, alerts   |
| `navigation/`     | palette, keybindings, focus, welcome wizard, appearance, layout              |
| `source-control/` | git status, refs, worktrees, review, pull requests and stacks, Snap Shot     |
| `planning/`       | plans of tasks and milestones, timelines, boards, agent actions on a plan    |
| `space/`          | Spaces: pages people and agents write together, their blocks and comments    |
| `flows/`          | flows: graphs of nodes that triggers start, their runs, and plugin flows     |
| `terminal/`       | terminal sessions, tabs, restart, graphics                                   |
| `preview/`        | in-app preview surfaces                                                      |
| `files/`          | project files, explorer, folder operations, project scripts and actions      |
| `settings/`       | every settings panel, scopes and inheritance, storage, diagnostics, updates  |
| `connections/`    | pairing, devices, remote access, HAL-C2 Connect, clustering                  |
| `mc/`             | the MC (hal-c2-mc) itself: protocol, auth, orchestration engine, checkpoints |
| `providers/`      | each agent provider as a plugin: install, auth, models, usage, sessions      |
| `plugins/`        | the plugin system: UI plugins, MC plugins, agent plugins                     |
| `mobile/`         | behaviour that only exists on phones and tablets                             |
| `desktop/`        | behaviour that only exists in the desktop client                             |
| `tui/`            | behaviour that only exists in the terminal client                            |
| `parity/`         | scenario outlines generated from contracts: RPC methods, commands, protocol  |

## Tags

Surface tags say where a scenario must hold. A scenario carries every surface it applies to.

- `@mc` runs against an MC with no client.
- `@desktop` runs against the QML desktop client.
- `@mobile` runs against the QML mobile client.
- `@tui` runs against the terminal client rendered by opentui-qml.
- `@shared` is shorthand for `@desktop @mobile @tui` and means the QML is shared between them.

Status tags say whether the HAL-C2 stack delivers the scenario today. The HAL-C2 stack is the
MC, native QML, and the TUI.

- No status tag means the scenario passes on every one of its surfaces now.
- `@backlog` means it passes on none of its surfaces yet: a removed surface did this and it
  is not carried over, or it is new intended behaviour. This is the list of things we
  must not lose.
- `@backlog-mc`, `@backlog-desktop`, `@backlog-mobile` and `@backlog-tui` mean it does not
  pass on that one surface yet. When a `@backlog @desktop @mobile` scenario starts passing on
  the desktop it becomes `@desktop @mobile @backlog-mobile`; `@shared @backlog-mobile
  @backlog-tui` passes only on the desktop. Each runner treats its own surface's tag like
  `@backlog`.
- `@waiver-desktop-native` is a waiver, not a backlog tag: the scenario passes on the desktop
  surface (on the Ljós desktop against the runner's test doubles) but not yet in the shipped Ljós
  app on the platform it names — Snap Shot has no native side there on Windows
  ([#1568](https://github.com/hal-c2/hal-c2/issues/1568)) or macOS ([#1569](https://github.com/hal-c2/hal-c2/issues/1569)). No runner skips by it and the ledger still counts the
  scenario claimed; it only records that the shipped app waits on native ports and proof on
  those operating systems. Landing and proving those ports removes the tag.
- `@dropped` means we decided not to carry the behaviour. The scenario stays so the decision
  is visible and reviewable.
- `@blocked` goes beside a backlog tag on work that cannot start yet. A comment above it
  names what it waits for: a question the maintainers have to answer, or another scenario
  that has to land first. Remove the tag once that is settled.

Tags on a `Feature`, `Rule` or `Examples` table apply to everything under it.

`@plugin-<id>` marks behaviour a plugin provides, for example `@plugin-claude`. The core must
work with that plugin absent.

`@priority-high` and `@priority-low` weight a backlog scenario for `mise run features:pick`,
which picks random backlog scenarios to work on. Low priority still comes up, just less often.
It takes a count, `@tag`s to require, `-@tag`s to exclude, and files or globs under `features/`:
`mise run features:pick 8 @mc -@plugin-antigravity 'providers/**'`. Requiring a surface keeps
only work still missing on it, so `@desktop` draws `@backlog` and `@backlog-desktop` scenarios.
`@blocked` work is left out; `mise run features:pick 20 @blocked` lists it with what each
scenario waits for.

Priority is user value per unit of work. Our users drive agents all day, so the core loop comes
first.

- `@priority-high`: the everyday loop on the main surfaces (start or continue a thread, compose
  and send, read the timeline, approvals, model and mode) and the MC's protocol, orchestration
  and auth; data loss, safety and security; a shipped feature still missing on a surface where
  users hit the gap; a missing way back out (a one-way door is a bug); and scenarios the MC
  probably already does (`# Likely already implemented:`), because they are cheap to close.
- `@priority-low`: niche settings, polish, rarely used providers (`@plugin-grok`, `@plugin-pi`,
  `@plugin-antigravity`, `@plugin-muse`, `@plugin-acp-registry`), phone-only nice-to-haves, and
  behaviour of the removed surfaces with little value on ours.
- Everything else is normal and carries no tag.

Tag at the widest scope that is true, a `Feature` or `Rule` when all its backlog work shares a
priority, at the end of its tag line. High wins over low, so a low group can hold high
scenarios; a group with normal exceptions is tagged narrower instead.

## Writing rules

- Declarative, in the user's words. "When the user snoozes the thread until tomorrow", not
  "When the user clicks the snooze button". Never name widgets, icons, or layout.
- One behaviour per scenario. Each scenario stands alone; a `Background` carries shared setup.
- Tables of the same behaviour use `Scenario Outline` with `Examples`, never copy-pasted scenarios.
- Reverse states are scenarios too. Snooze has unsnooze. Open has close. Pair has revoke.
- Failure and offline paths are scenarios. An MC that is unreachable, a provider that is not
  installed, a file that no longer exists.
- Every file starts with a comment block naming the sources it was derived from, so the ledger
  can be audited:

  ```gherkin
  # Sources:
  #   docs/user/thread-sidebar.md
  #   apps/web/src/components/Sidebar.tsx
  #   packages/contracts/src/orchestrationV2.ts (thread.snooze, thread.unsnooze)
  ```

  `# Sources:` lines that name `apps/server`, `apps/web`, `apps/desktop` or `apps/mobile` name files
  that are no longer in the tree. They are provenance, readable at commit `8212e08f9`
  (`git show 8212e08f9:<path>`).

## Ledger rule

Each of these must be named in at least one `# Sources:` block:

- every page under `docs/user/`
- every settings panel of the removed web app (`apps/web/src/components/settings/*Settings.tsx` at `8212e08f9`)
- every RPC method in `packages/contracts/src/rpc.ts` (see `parity/rpc.feature`)
- every command and event in `packages/contracts/src/orchestrationV2.ts` (see `parity/commands.feature`)
- every keybinding id in `packages/contracts/src/keybindings.ts` (see `navigation/keybindings.feature`)
- every command palette entry

## Upstream

T3 Code keeps shipping, and its behaviour is ledgered here even though its code is not carried.
`features/UPSTREAM` is the upstream commit the ledger has been reviewed through, and
`mise run upstream` digests the pull requests merged after it. The
[upstream-ledger skill](../.agents/skills/upstream-ledger/SKILL.md) turns them into scenarios.

An upstream pull request named in `# Sources:` is cited for the whole file. When it covers only some
of the file, also put an `# Upstream #<number>` line (`# Upstream <sha>` with the full 40-character
hash, for a commit without one) directly above the `Feature`, `Rule`, scenario or `Examples` it
covers, where a tag line would go. It is cited for what follows it, as a tag would be, and the rest
of the line says what upstream did:

```gherkin
# Upstream #13590: a thread whose worktree is still being checked out is in worktree mode.
@desktop @backlog
Scenario: A thread still preparing its worktree says "New worktree"
```

The [T3 Code Tracker](https://github.com/hal-c2/t3code-tracker-plugin) counts a pull request's
scenarios from these lines, and marks one cited only in `# Sources:` as covering the whole file.
It is a comment, so every runner ignores it.

## Running

The mise tasks in `mise-tasks/` are the way to run them (`mise tasks ls`); globs are relative to
`features/`. On the MC and the TUI, `@backlog` scenarios, and those tagged `@backlog-mc` or
`@backlog-tui` respectively, run only with `--backlog` or `INCLUDE_BACKLOG=1`, and are expected
to fail there.

| Surface | Task                                                | Raw command                                                                                                      |
| ------- | --------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| MC      | `mise run features:mc <globs>`, `features:mc:all`   | `mix features [--backlog] <globs>` in `apps/server-ex`                                                           |
| TUI     | `mise run features:tui <globs>`, `features:tui:all` | `TUI_FEATURES="<globs>" [TUI_INCLUDE_BACKLOG=1] bun test ./features/runner.ts` in `apps/tui`                     |
| Desktop | `mise run features:desktop [globs]`                 | `HAL_C2_FEATURES="<globs>" cargo test -p hal_c2_shell --test features` in `apps/desktop`                    |
| Phone   | `mise run features:mobile [--backlog] [globs]`      | `HAL_C2_FEATURES="<globs>" [HAL_C2_BACKLOG=1] cargo test -p hal_c2_mobile --test features` in `apps/mobile` |

MC globs are required; `features:mc:all` runs the suite one top-level directory at a time,
because one run of everything is slow. `features:tui:all` runs every file with a `@tui` or
`@shared` scenario. On the desktop, the desktop's runner runs its default scope
(`apps/desktop/shell/tests/features/default-globs.txt`) against a fake MC and holds what
passes in its `RATCHET` (`HAL_C2_FEATURES="<globs>"` picks other files). On the phone, the phone's runner
runs the `@mobile` and `@shared` scenarios of the files its `default-globs.txt` lists against the same fake MC, tapping and typing into the phone's real
root, and holds what passes in its own `RATCHET`; like the desktop's it leaves out `@backlog` and its own surface's `@backlog-mobile`, and `--backlog` runs only those instead.
`mise run features` runs all four and reports each. Step definitions live in `apps/server-ex/test/steps/`, `apps/tui/features/`,
`apps/desktop/shell/tests/features/steps/` and `apps/mobile/tests/features/phone/` (beside the desktop's, which it reuses).

The runners select by their own glob lists and RATCHETs, not by tag alone, so a scenario can
look passing here while no runner runs it. `mise run features:check` fails on those (CI's Ledger
check runs it); `--fix` adds the missing `@backlog-desktop` / `@backlog-mobile` tags. It fails too on a desktop or phone step line, backlog ones included, that two of that
runner's definitions match, and on a claimed one none matches, reading the patterns from the Rust source without a build. It also runs `mix features.ambiguous` (CI's MC check
does), which fails on any `@mc` step line, backlog ones included, that two MC step definitions match: cucumber only finds out when that scenario runs.

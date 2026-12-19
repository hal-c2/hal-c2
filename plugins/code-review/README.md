# Code Review

An agent of your choice reviews pull requests on the repositories you pick, and
you decide what of it reaches the pull request. How to use it is in
[docs/user/code-review.md](../../docs/user/code-review.md); what it does, scenario
by scenario, is in
[features/source-control/agent-code-review.feature](../../features/source-control/agent-code-review.feature).

It is an ordinary MC plugin and needs nothing from this repository but the plugin
API: copy the folder into an MC's `plugins` folder to install it.

## The package

- `plugin.json`: the name, description, screenshots, the permissions it asks
  for and why, its settings and what it adds to the clients (including the
  `code-review.review` flow node type and the shipped `review` flow).
- `mc/`: the MC part. `code_review.ex` watches the repositories, runs each review
  in a thread of its own and publishes; `checkout.ex` makes the checkout of a pull
  request's head the agent works in; `review_node.ex` exposes the opaque
  `code-review.review` flow step that hands a GitHub pull request event to
  `code_review.ex` with all trust, sandbox, rate-limit, and cluster-claim checks
  intact.
- `flows/review.json`: the shipped **Pull request review** flow (`trigger.github`
  on pull request `opened` and `pushed` events → cluster-wide `lock` per pull
  request → `code-review.review`). Starts disabled so you can pick the
  repository, add filters or follow-up steps, and turn it on.
- `ui/`: one QML file per part, each self-contained. `ReviewsPage.qml` is the
  **Reviews** tab, `ReviewHeader.qml` and `ReviewRowMark.ljos` are how a review
  thread looks, and `ReviewSettings.qml` replaces the generated settings page.
- `assets/`: the icon and the screenshots `plugin.json` names.

## Between the parts

The UI parts follow two topics of the MC part: `reviews`, every review with what
is watched, for the page; and `threads`, each review thread's pull request, state
and verdict, for the header and row mark, sent only when one of those changes.
They act through calls: `settings` (with the MC's agents and the repositories of
its projects), `start`, `retry`, `refresh`, `dismiss`, `publish` and `discard`.

The agent reports through the `code_review_report` tool the plugin gives its
threads. A thread keeps the tool after its review is published or replaced, so a late
report is told why it is refused.

The MC parts of a cluster share which pull request commits they review through
`HalC2.Plugins.Host.peers/4`: a review starts only once, under a cluster-wide lock,
it finds no other machine has claimed that commit, and a peer's claim shows on the
page as `elsewhere`. A machine whose plugin lacks this is left out and reviews
on its own.

## Tests

The MC scenarios run with `mise exec -- mix features source-control/agent-code-review.feature`
in `apps/server-ex`, and the shipped flow tests run with
`mise exec -- mix test test/hal_c2/code_review_flow_test.exs`. The desktop draws
these QML files against a fake of the MC part:
`HAL_C2_FEATURES="source-control/agent-code-review.feature"` with the desktop's
`tst_Features`.

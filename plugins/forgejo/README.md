# Forgejo

Forgejo hosting as a bundled plugin: the pull request list, review and
thread wakes for repositories on a Forgejo server, through this machine's
`fj` or `tea` sign-in. It is on by default, as Forgejo hosting was when it
lived in core.

Turn it off in Settings → Plugins and Forgejo pull requests can no longer be
browsed or changed and their threads are not woken; linked pull requests and
subscriptions are kept, and local git, worktrees, checkpoints and commits
keep working. The agent tools that link and subscribe to pull requests work
while the plugin is on.

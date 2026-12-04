# Forgejo

The Forgejo plugin gives your projects their Forgejo hosting: the pull
request list and review, and the thread wakes when a linked pull request
changes. It uses this machine's `fj` or `tea` sign-in for the project's
Forgejo server.

It ships with every MC and is on by default. Turn it off in
**Settings → Plugins** and Forgejo pull requests can no longer be browsed or
changed and their threads are not woken. Linked pull requests and
subscriptions are kept while it is off, and local git — branches, worktrees,
checkpoints and commits — keeps working either way.

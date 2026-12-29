# Source control

HAL-C2 integrates with GitHub, GitLab, Forgejo, Gitea, Bitbucket, and Azure DevOps to clone and publish
repositories, create pull requests, and review changes.

## Connect an account

Install Git and configure authentication on the machine running your HAL-C2 server. For a remote
environment, do this on the remote machine. After signing in, open **Settings › Source Control**
and choose **Rescan**. A rescan also finds tools installed since the server started. A tool that
is installed but fails or takes too long to answer shows what was run and what it said.

For GitHub, GitHub Enterprise and Bitbucket, the terminal client can also save a token for a host,
or read it from a [secret provider](./secret-providers.md) such as 1Password: choose the host under
**Settings › Source Control › Tokens for hosts**. A token set there is used instead of the sign-ins
below, also when it cannot be read. Removing the host's settings goes back to them.

### GitHub

Install [GitHub CLI](https://cli.github.com/) 2.81.0 or newer, then sign in:

```bash
gh auth login
```

For a GitHub Enterprise server, add `--hostname your-server`. If you use `GH_ENTERPRISE_TOKEN` in the
server's environment instead, also set `GH_HOST` to the server the token is for. Without `GH_HOST`,
the token is used only when GitHub CLI is signed in to exactly one Enterprise server.

### Forgejo and Gitea

Install [Forgejo CLI (`fj`)](https://codeberg.org/forgejo-contrib/forgejo-cli) or
[Gitea CLI (`tea`)](https://gitea.com/gitea/tea) 0.16 or later on your HAL-C2 server.
Sign in with `fj --host https://your-server auth add-token` or `tea login add`.
Repeat for each server you use, including Codeberg.

HAL-C2 prefers a matching `fj` login and falls back to `tea` when `fj` is unavailable
or has no login for that server. Once an account is selected, failed actions stay on that
account. Settings shows the detected CLI. Forgejo and Gitea share one integration entry.
Servers hosted under a URL subpath, such as `https://example.com/forgejo`, use `tea` because
fj 0.6 does not preserve the subpath when checking its account.

When cloning or publishing, use a full repository URL to select a specific server.
You can use `owner/repo` when only one fj server is configured, or with your default `tea`
login when fj is unavailable or unconfigured. With multiple fj servers, use the full URL.
If you have multiple `tea` accounts on one server, select one with
`tea login default <login-name>`. Git push and clone also need Git credentials or an SSH key
for that server.

### GitLab

Install [GitLab CLI](https://gitlab.com/gitlab-org/cli), then sign in:

```bash
glab auth login
```

For your own GitLab server, add `--hostname your-server`. If you use `GITLAB_TOKEN` in the server's
environment instead, also set `GITLAB_HOST` to the server the token is for. Without `GITLAB_HOST`, the
token goes to the only server GitLab CLI is signed in to, or to gitlab.com when it has no login. With
several logins it is not used.

A project named without its server is on the GitLab server you are signed in to. If you are signed in
to several but not to gitlab.com, start the name with the one you mean, as in
`git.example.com/group/project`.

### Bitbucket

Set an access token in the server's environment:

```bash
export HAL_C2_BITBUCKET_ACCESS_TOKEN="your-access-token"
```

Or use an Atlassian account email and API token with read/write access to repositories and pull
requests, plus user read access (`read:user:bitbucket`):

```bash
export HAL_C2_BITBUCKET_EMAIL="you@example.com"
export HAL_C2_BITBUCKET_API_TOKEN="your-token"
```

The access token takes precedence if both are configured. Restart the server after changing these
variables.

To publish a repository to Bitbucket, the token also needs the repository admin permission
(`admin:repository:bitbucket` for an API token), which Bitbucket asks for to create one.

### Azure DevOps

Install [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/), add the DevOps extension, and sign in:

```bash
az extension add --name azure-devops
az login
```

## Clone or publish a project

Use **Add Project** in the command palette (`Cmd/Ctrl+K`) to clone a repository. Choose a hosting
provider or paste a Git URL, then choose where to save it. The project opens right away while the
clone runs in the background: you can write your first prompt, and sending waits until the files
are in place. A toast tracks progress and lets you cancel; if the clone fails, retry it from the
toast or from the banner above the composer.

The address of a branch or file page, copied from the browser on GitHub, GitLab, Codeberg or
Bitbucket, works as a Git URL too: HAL-C2 clones the repository it belongs to, on its default
branch.

In the terminal, **Add project** can also start one from just a name: choose **New project**, and
the machine if several are connected. HAL-C2 makes the folder with a first commit, and can publish
it as a private repository on a host you are signed in to.

If a host refuses this machine's SSH key, HAL-C2 tries once more over HTTPS, unless you asked for
SSH.

Cancelling removes the files the clone wrote and leaves yours. If something git started is still
working in the folder, they stay, and you can retry once it has ended.

For a local Git repository without a remote, **Publish Repository** creates a hosted repository,
adds it as `origin`, and pushes your commits. If there are no commits yet, it creates the remote;
make your first commit before pushing.

Put an organization, a GitLab group, or an Azure DevOps project before the name to publish there,
as in `acme/notes`. Bitbucket always needs `workspace/repository`. If the first push fails, the
repository already exists and is your checkout's remote: push again rather than publishing again.

Publishing asks for the host, then the repository name and its visibility, and shows a summary to
confirm before anything is created. A host that is not installed or signed in says how to fix it
and cannot be chosen until it is ready.

## Create a pull request

Use a thread's Git actions to commit, push, and create a pull request. HAL-C2 can generate commit
messages, review titles, and descriptions from your changes.

Choose the writing style and model in **Settings › Source Control**. **Repository conventions**
uses the project's instructions and recent commit subjects.

## Review changes beside a thread

In the desktop app, the **Diff** tab beside a thread shows what a turn changed, everything the
thread changed, the checkout's uncommitted **Working tree**, or **Branch changes** against a base.
For branch changes, type another ref and press Enter to compare against it; clear it to return to
the default base. A thread with no finished turn opens on the working tree. The diff does not follow
the checkout: choose **Reload** to read it again.

A turn's diff, and the files listed under its reply, are the files the agent worked on. When the
agent pulled, merged, rebased or switched branches, files changed only by that are left out, and
conflicts it resolved stay. A file that both the agent and a pull changed shows both changes. A diff
over several turns has everything that changed between them; while a thread has only one turn,
everything the thread changed is that turn's diff. Restoring a turn always restores every file.

Opening one changed file from a reply shows that file alone; **Show all files** returns to the
whole turn. Comment on a line to add a note to your prompt: the composer carries it with the file
and the lines, and removing its chip takes it back out. A changed file opens in your preferred
editor from the diff or from the commit review.

In the terminal client, run **Review one commit…** from the command palette, or press `h` in an open
diff, to see what a single commit of the branch changed. The same list leads back to the uncommitted
changes and to the branch against a base. Clicking a link to a commit of the thread's repository opens
that commit there too; hold Ctrl or Alt while clicking to copy the link for your browser instead. A
commit the checkout does not have is copied as well, and one of a pull request opens in that pull
request's changes. This needs an up-to-date HAL-C2 server on the thread's machine.

On the phone, the **Diff** button in a thread's bar opens the same review on its own screen; tap a
line to comment on it, and go back to the thread to send the comment with your message.

To work on an existing pull request, run **Start a thread on a pull request…** from the command
palette, paste its link or number, and choose the local checkout or a new worktree once its title
and branches are shown.

In the terminal client, **Pull request actions…** lists the project's open pull requests; type to
search them, here and on the host. Choose one and then **Continue in a thread…** to open a thread
already on it or start a new one, or **Watch for changes** to have its news wake the thread you are in.

## Review and merge

Open **Pull requests** to review changes and comments, request reviewers, check out a branch,
or merge. You can edit review titles and descriptions and your own comments where the host allows it.
GitLab calls these merge requests.

**Request changes** on a merge request needs GitLab 18.9 or later. GitLab takes a review one comment
at a time, with the approval last: if one is refused, HAL-C2 says what was posted, and sending the
same review again posts only the rest.

A merge or a viewed mark covers the commit you were shown. If someone pushed in the meantime,
HAL-C2 says there are new commits and shows them, so look at them and try again.

GitHub, GitLab, and Azure DevOps support auto-merge while checks are outstanding. GitHub also
supports approving waiting fork workflows and opening a revert pull request for a merged change.
Approving covers the commit you were shown: if the author pushes in the meantime, nothing more is
approved, so look at the new changes and approve again.

GitHub sharing is off by default. In Settings › Connections › GitHub sharing (Environments on mobile), choose
**Read PRs** or **Read and act** for each environment you trust to share GitHub access.
Enable both the original environment and the environment answering its requests on this client.
**Read and act** can use broader GitHub permissions than the original environment's credential;
only enable it for environments you control and trust. Changing a saved endpoint or removing an
environment clears its permission.

GitHub review details, linked PR status, and permitted review actions can then use another
connected environment signed in to the same GitHub account. Each needs a project on that host.
A connected local environment is preferred for actions and can answer slow or failed reads.
Mobile clients need a paired environment to use its GitHub CLI credentials.
Credentials stay on their machines. Previously verified credentials remain usable for routing
for ten minutes during a GitHub outage; new credentials must be verified first. An action with
an uncertain result is never automatically retried elsewhere. Listings, diffs, and checkout or
PR creation from Git actions continue to use the project's environment.

For Azure DevOps, use the host website to change comments.

On Bitbucket you can read the conversation and the diff, merge, decline, comment, approve, and request
changes. Use the Bitbucket website to comment on a line, reply to a thread, or resolve one. Bitbucket
does not support reopening a declined pull request.

### Mark files as viewed

Tick a file off in the **Code** tab once you have read it and it collapses; the toolbar keeps a
running count. A tick belongs to the pull request rather than to a commit, so scoping the tab to a
single commit keeps them. A file pushed to after you cleared it comes back marked **Changed**.

On GitHub these are GitHub's own viewed marks, so a review carries between HAL-C2 and github.com
in either direction. Forgejo, GitLab, Bitbucket, and Azure DevOps expose no record HAL-C2 can read, so the
server you are connected to keeps them instead: they follow you across the apps connected to that
server, but the host's own site will not show them, and the count reads **viewed in HAL-C2**.

## Troubleshooting

- **Not authenticated:** run the provider's login command on the server, then rescan. For Bitbucket,
  confirm the running server received the environment variables.
- **GitHub sign-in cannot be verified:** update GitHub CLI to at least 2.81.0.
- **Push fails despite a connected account:** check the Git remote's credentials. SSH and HTTPS
  remotes can require separate setup from the hosting provider's API access.
- **A review cannot load:** open it on the host website while resolving connectivity, permissions,
  or rate limits.
- **A repository on the pull requests page says when it is read again:** GitHub did not answer in
  time for it, so HAL-C2 waits before asking again, longer each time it fails, and reads it in
  smaller pages for a while. Refresh the page to try at once.

## Linked pull requests

A thread can hold several pull requests, including reviews from another repository on the same host.
Use **Link pull request** in the command palette or **Linked pull requests** panel, or right-click a
pull request link in the conversation. Creating a pull request from Git actions links it automatically,
and so does an agent opening one with `gh pr create` or pushing the thread's worktree as a GitHub
pull request under another branch name. Agents can also link and unlink pull requests with HAL-C2's
tools, one or several at once, for their own thread or another in the project. When a delegated task finishes, the pull requests its agent linked move to
the thread that delegated it, so later reviews and checks wake that thread instead of the finished
task.

Use **Link this PR** in a branch-detected badge's tooltip to keep it with the thread. From a review
on the Pull Requests page, **Link to thread** lets you search for an active thread. The review header
also lists the threads that link to it, including archived threads, so you can return to their context.

Thread badges show a stack's layer count or the current review number with a count of additional
links. On mobile, the Git overview lists linked reviews and their stacks; tap a review to open it.
Linking and unlinking are available in the desktop client, and in the terminal client with
**This thread's pull requests…** in the command palette.

The **Linked pull requests** panel lists every review and groups stacks. Unlink a review from its
row menu. An unlinked stack layer, or a pull request the thread opened, is not linked again
automatically. Open linked reviews refresh on the server; closed reviews refresh periodically so reopening one on the host is detected. Merged reviews refresh
when requested. With **Auto-settle merged threads** enabled, a thread can settle after every linked
review is terminal. An open or unsynced link keeps it active.

Cross-repository links use a project on the same host. Azure DevOps reviews require a project checked
out from the matching organization and repository.

Pull requests on a Forgejo or Gitea server show on the thread of their branch, refresh and wake it as
GitHub ones do, read as the account `fj` or `tea` is signed in with. Reviews count from the
repository's owner, its collaborators and the reviewers asked for; checks are the commit statuses of
the pull request's head, which Forgejo Actions writes. Forgejo has no stacks and no merge queue, so it never tells of leaving one.

A linked pull request wakes its thread for every kind of news: reviews, comments, checks failing,
passing again or waiting for a maintainer's approval (on GitHub), merge conflicts, a rebase it
needs (on GitLab), leaving the merge queue (on GitHub), and merges or closes. An agent can choose
which of them wake it with the `subscribe_pull_request` and `unsubscribe_pull_request` tools, and
see its choices with `list_pull_request_subscriptions`. You can choose them yourself in the
terminal client, with **What wakes this thread…** in the pull request's menu. Checks that pass
without having failed wake nothing unless the agent asks for that, for example because you told it
to wait for green. Unsubscribing keeps the pull request linked, so it still shows and still
settles the thread; what the thread was not subscribed to is not told later.

A merge or a close ends these messages for a pull request, until it is reopened. So do ten in a row that
bring nothing but comments, and a host that keeps refusing access. The last message says why, and the
agent can subscribe again.

While the checks of a pull request it is woken for still run, a thread whose agent is done stays in
Working and does not settle by itself. Stop ends that wait, and the wakes until the thread's next run.
News for a thread that stopped on its provider's usage limit is told once the limit resets.

## GitHub stacks

The Pull Requests page shows each PR's position in its GitHub stack. Open the stack badge in a
review to navigate its layers. **Merge stack** submits the selected pull request and every unmerged
layer below it to GitHub together, respecting branch rules and merge queues. The confirmation shows
the scope and merge strategy. GitHub rebases the remaining stack after merging.

**Rebase stack** updates remote branches from bottom to top without changing your local checkout.
It can rewrite history and restart checks. If a layer fails, earlier updates remain; resolve that
layer before retrying. GitHub may require manual conflict resolution after a lower layer is amended,
even when its changes look independent. Stack actions require an environment that supports them.

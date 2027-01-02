# Agent code review

The code-review plugin has an agent of your choice review pull requests on the
repositories you pick. You decide when a review starts, what the agent is told,
and whether what it finds is posted to the pull request, waits for you, or stays
in HAL-C2.

It runs on an MC, like any [plugin that runs on your MC](plugins.md#plugins-that-run-on-your-mc).
Each machine reviews the repositories of its own projects, with its own agents.
When several of your machines are in one cluster and watch the same repository,
one of them reviews each commit of a pull request; the others show the review
with the machine it runs on, and take it over if that machine leaves before
starting it. If that machine leaves in the middle of a review, the others show it
as out of reach, and you can review the commit on one of them. Machines that cannot reach each other each review on their own, and
a commit another machine already posted a review of is not posted again, and shows
as published.

## Start

1. Put the `code-review` folder in the MC's `plugins` folder, click **Look for
   plugins** in **Settings › Plugins** and turn it on there. It asks to read and comment on pull requests, start
   threads and give the agent a tool to report with.
2. Sign in on the MC's machine: to GitHub with `gh auth login`, or to a Forgejo
   (or Gitea) server with `fj auth login` or `tea login add`. Reviews use that
   login to read pull requests and to post reviews. Pick the host in the plugin's
   settings.
3. Open the plugin's settings and add the repositories to watch. A repository is
   watched only if a project on that MC has it as its remote; the settings
   suggest the ones that do.

GitHub and Forgejo can be chosen today. GitLab, Bitbucket and Azure DevOps are
listed, but cannot be chosen yet.

The plugin fetches each pull request into a clone of its own, which leaves your git
config and credential helpers out. On GitHub it fetches with `gh`'s login. On
Forgejo it fetches with `fj`'s token, and only from that login's server over
HTTPS; with `tea` alone it fetches without signing in, so a private repository
needs `fj` for its reviews to start. On Forgejo with `fj`, a review does not
start when the git configuration the MC is started with would send the fetch to
another server or skip the server's certificate check, as the token would go with
it: turn certificate checks back on, or remove the setting that redirects the
server, and restart the MC.

## When a review starts

- **Every new pull request** reviews each one opened on a watched repository.
  Drafts, authors you ignore (bots, by default) and changes over a size you set
  are left out.
- **Only when asked** waits for you: start a review on the **Reviews** page, or
  ask on the host by requesting a review from the account it is signed in as
  (`gh`'s on GitHub, `fj`'s or `tea`'s on Forgejo), adding a label
  (`agent-review` by default), or commenting a command (`/review` by default).

Each watched repository can make its own choice under **When a review starts
for** that repository; **As above** follows the choice for every repository.

The plugin looks for pull requests every five minutes, or as often as you set,
down to once a minute; **Look now** on the page looks at once. When the host
limits its requests, the next look waits twice as long, up to eight times the
interval, until a look goes through. A commit is reviewed once. With **Review new pushes** on, a pull
request is reviewed again when its head changes; with it off, it is marked as
changed since its review. A push that only rebases the reviewed change keeps its
published or kept review, marked as carried, and counts toward no review limit;
turn on **Review rebases** to review those again too. A pull request you asked for a review of is followed
from then on: new pushes to it are picked up in either mode, and even if you
later take its repository out of the watched list. While the plugin is set to
another host, it waits until you switch back. Discarding its review stops
following it. A re-review is told the previous review's findings, so it can say
which of them the new commits address instead of raising them again. The
exception is a review on this machine that follows one in a sandbox: it starts over
(see **Review trusted pull requests on this machine** below).

## Who can start a review

Only pull requests from people the repository trusts are reviewed on their own:
its owners, members and collaborators, and the logins you list under **Trusted
logins**. A bot login matches with or without `[bot]`: a bare login binds a user
when one holds that name, or the `name[bot]` bot when no user does, and an
explicit `name[bot]` login binds only a bot. Each trusted login is bound to the
account that holds it when HAL-C2 first reads it: the account keeps the trust if
it is renamed, and whoever later takes its old login does not. Until HAL-C2 has
read which account holds it, a trusted login trusts nobody — and if the host
could not be checked, both the settings page and any blocked review say why; each
server binds it on its own, and switching the host binds every login afresh. The
settings page also warns while a trusted login is held by another account than
the one it is bound to, until the login is that account's again or nobody's, and
while a trusted login names no account, until an account takes it and the login
binds to that one. Who supplied the head counts too, and a commit's email never
says who that is, as anyone can set it. A commit the host verified the signature
of counts as its signer's. On Forgejo the signer must be the commit's author or
committer: a commit someone else signed has no known supplier, so its review
waits even when you trust the signer, and a verified commit whose signer Forgejo
does not name counts as unsigned. So does one GitHub signed itself: an edit or
merge made on its website, or a bot's commit, such as Dependabot's. Any other
commit counts as whoever can push to the branch: on a branch of the repository itself only people with write access can,
so it adds no one; on a fork, its owner. The owner may have let others push
there, though, so a pull request with unsigned commits on a fork is always
reviewed in a sandbox, and its review waits for you to publish it. A pull request with a commit supplied by
someone the repository does not trust, or by a fork that is gone, is treated like
one from a stranger, whoever opened it. On GitHub so is one last force-pushed by someone
untrusted, or by an account that is gone; Forgejo does not say who force-pushed.
A pull request from anyone else, or one whose commits come from
someone else's fork, waits on the **Reviews** page, which says why. **Approve
and review** reviews it as shown next to it — that commit, into that base; a
later push needs another approval, even one that pushes back to the commit you
approved, and so does retargeting it to another base or rewriting that base
under it. **Withdraw approval** takes an approval back whenever it is shown. A
push or a retarget while the page is open is shown there, and **Show the new
commit** or **Show the new base** takes it in before you can approve it. Asks on GitHub count only from trusted people: a
review request or a label counts when GitHub shows who made it, and not when
someone untrusted made the same ask at the same time. A review you start in HAL-C2 is always
yours to ask for.

**Reviews per author a day** and **Reviews per repository a day** hold back
reviews over the limit, across all your machines, until enough of the day's
reviews are a day old to make room; the page says until when. Reviews you start
yourself are never held back, but they count toward the limits. While one of your machines in the cluster is out of reach,
even one that has never been in reach, each machine counts only its share of the
limits, so machines apart cannot each spend the whole day's allowance; the full
limits are back once it is in reach. If a machine is gone for good, switch it
off in the cluster settings.

A new review of a pull request stops the agent of the one before it if that agent
is still working, and removes its checkout. Whatever that agent had not reported
stays in its thread only; the new review covers the whole change again.

If the reviewing agent runs into its provider's usage limit, reviews pause
until the limit resets: the review it stopped and the ones behind it wait in
the queue instead of failing one by one, and the Reviews page says so and when
they start again. If you know the limit no longer holds, say after signing in
to another account, click **Resume now**. **Look now**, and picking another
agent or model for the reviews, end the pause too; a limit that a review still
running on the old agent hits after the switch only puts that review back in
the queue. **Review now** on a queued review starts it next, ahead of the rest
of the queue, and ends a pause as well. Other queued reviews start oldest first.

Reviews in an OpenShell sandbox wait in the queue too while OpenShell cannot run
their agent: it is not Claude or Codex, or it has no API key or CLIProxyAPI the
sandbox can use. The Reviews page says once what to set,
and they start by themselves when you set it or pick another agent. A review you start
yourself meanwhile fails and says the same.

A review whose agent loses its connection to the provider, or gets a server
error or a timeout from it, runs again on its own, up to three times; after that
it fails with the provider's last error, and **Retry** or a new push starts the
count over. Three failed runs in a row pause the reviews for a few minutes,
whatever failed them.

A review that could not start because Code review itself was held up on that machine
also runs again, counted with the same three times. That adds nothing towards a pause
or the review limits.

Nobody watches a review as it runs, so an agent that asks a question is told so at
once and goes on. An agent that finishes without reporting its findings gets one more
run; if that one reports nothing either, the review fails and says so.

Restarting the MC, or updating the plugin, does not lose a running review: it goes
on if its agent still works, and runs again on its own if the restart cut its agent
off, counted with the same three times. If its agent stopped by itself meanwhile, the
review ends the way it would have without the restart.

A review that fails because the host does not serve the pull request's head
commit is tried again on its own, at most once every time HAL-C2 is set to look
for pull requests, and an approval you gave that commit stays.

In a repository that publishes automatically, a review the host would not post
because of its own rate limit is posted again at the first look for pull
requests that the limit lets through. A review you publish yourself is not
retried: publish it again once the limit resets.

## Reviews in a sandbox

Every review runs in a sandbox. **Review sandbox** picks which:

| Sandbox    | Agents                             | What the MC needs                                                           |
| ---------- | ---------------------------------- | --------------------------------------------------------------------------- |
| OpenShell  | Claude or Codex                    | [OpenShell](openshell.md), which **Settings › Review sandboxes** installs   |
| OS sandbox | Every built-in agent except Cursor | Linux with Bubblewrap, and the [CLIProxyAPI plugin](plugins.md#cliproxyapi) |
| MicroVM    | Every built-in agent except Cursor | Linux with KVM, and the [CLIProxyAPI plugin](plugins.md#cliproxyapi)        |

It is OpenShell until you pick another. In OpenShell, Claude or Codex needs an API key,
or you pick **Claude via CLIProxyAPI** or **Codex via CLIProxyAPI** from that plugin.
The OS sandbox and the microVM are HAL-C2's own
[agent sandbox](project-settings.md#agent-sandbox), whose agent reaches its model
through the plugin; none of the arguments, variables or keys you set for that agent
reach the review. Neither runs on a Mac: it reviews in OpenShell, or, with one of them
picked, leaves the review to a Linux machine of your cluster.

An agent the chosen sandbox cannot run, or an MC that cannot make that sandbox, fails
the review and says what to set up. A review never falls back to another sandbox, or to
running on your machine. A sign-in
to Claude or Codex on this machine does not reach the sandbox, so the reviews of an
agent signed in without an API key wait until it has one: **Settings › Code review**
says so when you pick it, and names the CLIProxyAPI plugin's provider to pick instead.

**Review trusted pull requests on this machine** opts out for trusted pull requests
where everyone behind the commit can write to the repository: whoever opened it,
supplied its commits, force-pushed it or owns the fork it comes from. You, the
repository's owner and your **Trusted logins** count as people who can write. A member
or collaborator who can only read or triage is still reviewed on their own, but in a
sandbox, and so is a pull request with unsigned commits on any fork, or one where the
host does not say what someone can do. Forgejo tells what others can do only to an
administrator of the repository, so with any other account there, collaborators' pull
requests stay in the sandbox unless you list them under **Trusted logins**. With
it on, those reviews run here, so the pull request's code and text reach your
machine, its files and its credentials. The agent still gets only its tool to report
with, none of HAL-C2's others, and of the review comments already on the pull
request, HAL-C2 puts only those left by people who can write to the repository in the
agent's prompt.
A review in a sandbox can read what anyone wrote, and repeat it, so its findings are
not put there either, nor are those an older HAL-C2 posted without saying where the
review ran.
The agent runs commands as you, though, so it could still fetch the others with
your GitHub login, or post to GitHub with it, whatever **Publishing** says. Every other pull request is
reviewed in a sandbox either way. The old **Sandbox every review** switch is gone,
and whatever it was set to, reviews start out sandboxed.

The agent reviews a copy of the pull request's commits, without those of your other
pull requests, and has no access to your
files, your GitHub login or HAL-C2's tools. In the OS sandbox it can read the programs
installed on your machine and the system's settings in `/etc`, as your account can, so
it can run them. It cannot read the sign-ins your tools keep, other drives or HAL-C2's
own files. It reaches only its model's requests,
on the model's API or on the proxy, and one tool to report with; the key is added to
those requests on their way out and is never in the sandbox. The first report it sends is the review, and its sandbox
is deleted then, so its thread takes no more messages: run the review again instead. The Reviews page, the review's thread and its row in the thread
list say a review runs in a sandbox.

The OS sandbox and the microVM run the agent installed on the MC, or the program its
settings name, and it doesn't have to be signed in. OpenShell brings its own copy of the
agent, so there it doesn't have to be installed either, and the MC's version of it
doesn't matter. None of the MC's other
agent settings, skills or task lists reach a sandbox, and what the
review uses counts against its API key, or the accounts signed in to CLIProxyAPI,
not the MC's own sign-in. The
settings list an agent's models only when it is installed on the MC, so install
it there to pick a model.

A sandboxed review is stopped, and its sandbox deleted, when it runs past
**Sandboxed review time limit** or its agent uses up **Sandboxed review token
budget**, and when you stop, discard or review it again. In OpenShell the
budget counts what the agent reports, so a spending limit on the API key is the firm
cap; the built-in sandbox counts what each model call says it used. **Stop** on the Reviews page or in the
review's thread stops a running review. It stays stopped until you run it again, a
comment asks for it, or a new push starts one.

HAL-C2 also measures what a review in the OS sandbox or the microVM has written, every
few seconds to a minute. It stops one that has added more than 5 GiB or 500,000 files to
this machine's disk, has left the disk with less than 2 GiB free, or cannot be measured
within two minutes, and removes what it wrote. This is no disk quota: a review can write
past these limits before the next measurement finds it.

## The agent and its prompt

Pick the agent, its model, what that model offers beside itself (its reasoning
effort, most of all) and its access in the settings. Each review's agent
works in a checkout of the pull request's head of its own, made from the plugin's
own copy of the repository and fetched over HTTPS with your `gh` or `fj` sign-in. Your
repository is not touched, but if it runs commands it runs the pull request's code. Choose its
access with that in mind. Reviewing a pull request again removes the last
review's checkout.

The checkout carries the submodules the pull request's head pins, fetched over
HTTP(S) or SSH, never over `git://` or from a path on your machine; the plugin's copy
keeps their objects, so later reviews fetch only what is new. A submodule the pull
request points at a host neither the repository nor its base branch already uses is
not fetched on your machine at all. When a submodule cannot
be fetched, the review still runs, and its agent reports the checks that needed it
as blocked on the reviewing machine. A review in a sandbox gets no submodules: they would
be fetched with this machine's credentials from wherever the pull request points them. Its
agent reports the checks that need them as not run.

The prompt is a template: `{{pr.title}}`, `{{pr.base}}`, `{{repository}}` and the
others listed under it are filled in for each pull request. How the agent
reports what it finds is added after it. **Reset to the plugin's prompt** undoes
your changes to it. Each repository can have instructions of its own, and with
**Follow REVIEW.md** the `REVIEW.md` on the pull request's base branch is added too; one the pull
request adds or changes is followed only once that change is on the base branch, by
merging it or otherwise: what is only on the pull request's head is left out.

## What happens with the findings

The agent reports a verdict, a summary, comments on lines, and what it checked.
A comment on a line the pull request does not change goes into the summary
instead. Every comment goes into the summary when the change to the files they
are on is too large to read whole (more than 8 MiB of diff together, or more than
a minute to read), or when git cannot read it. A posted review opens with the count of its findings, such as "No
findings." or "2 findings: 1 high, 1 medium". It counts the comments you kept
and those moved into the summary, which cannot be dismissed. What the agent
checked follows the summary: what it left out and why, and what this machine
kept it from running, are listed in plain view, and the commands it ran are
folded away. A check this machine kept it from running,
such as a missing tool or credential, is a setup problem: the Reviews page
shows it apart from the verdict, so you can fix it on the machine and review
again. Each
comment can say how much it matters (high, medium or low, marked 🔴 🟡 🔵 when posted, with the findings listed at a glance at the end of the review) and carry a
suggested fix, which is posted as a GitHub suggestion you can apply from the
pull request. HAL-C2 also puts the pull request's description and its
unresolved review comments in the agent's prompt (on this machine, only the
comments of people who can write to the repository), so it can judge the
change against what it says it does and check whether each of them is fixed,
still open, or wrong, rather than skip them. Resolved comments are not
included.

**Publishing** decides what reaches GitHub, for every repository or per
repository:

- **Keep in HAL-C2** never posts, and its reviews cannot be published.
- **Wait for me to publish** keeps the review until you publish it. Dismiss the
  comments you do not want first.
- **Post automatically** posts it as soon as the agent is done. A pull request
  from someone the repository does not trust, or with unsigned commits on a fork,
  waits for you to publish instead.

What a pull request says can sway the agent that reviews it, its verdict included. If
an approval from your account counts toward merging in a repository, use **Post
verdicts as comments** with **Post automatically** there, or publish approvals yourself.

**Review heading** sets the first line of every posted review, so readers can tell an agent wrote it; leave it empty to skip the heading.

With **Post verdicts as comments**, a review is posted as a comment rather than
an approval or a request for changes. **Verdicts for** a repository overrides it
there, either way. On your own pull requests, which GitHub
does not let you approve or request changes on, it always is. If GitHub refuses
a review, you are told why and the review keeps waiting with its comments. On
Forgejo, a review is not posted while your account has a pending review of its
own on the pull request, as its comments would be published into that draft.
Open the draft in Forgejo first: discard the comments left by a post that
failed, submit a draft of your own only if you mean to publish it, then publish
again. Forgejo has no way to keep a draft you save meanwhile out of a review
being posted, so post reviews from an account that nobody uses to write review
drafts by hand.

**Publish** posts the review as you see it. On the **Reviews** page it first
says whether the review goes up with its verdict or as a comment; in a review's
thread it first shows the summary and comments it will post. Either way it posts
only that, and if the review changes while it is shown, it shows the new one. If it changes in the meantime,
say a comment is dismissed from another of your devices, nothing is posted and
you are asked to look again. An agent reports once per review; what it writes
mentions nobody on GitHub, shows no images and hides nothing, and a report too
long to post is sent back for the agent to shorten. A draft kept from before
code review checked reports this way is shown the same way, but is not posted:
review it again, then publish.

## Where reviews show up

**Show reviews** picks where:

- **On the Reviews page** keeps review threads out of the thread list.
- **As threads** and **Both** list them, marked with the state of their review.

Changing this moves the review threads there already are, not only new ones.

The search field above the Reviews page's list finds a pull request by its
title, repository, author or branch, or by its number: `#83` finds that pull
request only, and `83` also finds a title or branch that names 83. Every word
you type has to match.

When a review is done — reported, published or failed — its thread is settled,
so finished reviews leave your active list on their own. Unsettle one to bring
it back; writing in it brings it back too. Settled reviews stay off the
**Settled** shelf so they do not bury your own threads; search and the Reviews
page still find them. Turn on **Show plugin threads in Settled** in Settings ›
General (or from the command palette in the terminal client) to list them there.

A review thread stays on the machine that ran the review. The agent works in a
checkout of the pull request's code, with that machine's credentials and
sandbox, so the thread cannot be moved or exported to another machine, and
HAL-C2 says so when you try. This holds for forks of a review, and even while
Code Review is turned off or removed. Reviews started before this was the rule
stay too, but only until you remove Code Review.

The **Reviews** page is a tab next to **Threads** with every review by state, and
the picked one's verdict, summary and comments. Publish, retry, dismiss comments
or discard a review there. Discarding a review forgets it and removes its
checkout. A review's thread shows its pull request, verdict and **Publish** above
the conversation, whichever you pick.

## Pull request review flow

Code Review also ships a **Pull request review** flow (`trigger.github` on pull
request `opened` and `pushed` events → cluster-wide `lock` per pull request →
`code-review.review`) and adds the **Review pull request** (`code-review.review`)
step to the flow builder.

The shipped flow starts off. Pick a repository on its GitHub trigger (and add
any filters or follow-up steps you want), then turn it on to drive reviews
through Flows. Every review started from a flow still runs through the plugin's
own trust checks, approval gate, sandbox, rate limits, `REVIEW.md` loading,
cluster claims and publishing rules. If you let the trigger hear comments
too, only a comment by someone trusted starts a review. New pushes are followed
after one that starts with the review command, as without a flow.

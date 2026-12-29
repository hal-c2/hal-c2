# Working with threads

Use a new thread for a separate task. Choose **New worktree** when its code changes
need a separate branch and working directory.

## Start a thread

On desktop, a new thread keeps the current project and carries your model
and mode selections, unless the destination project has its own model default.
Its branch and workspace mode come from your configured defaults. To continue in
an existing worktree, use **New thread in this worktree** from the branch toolbar.

The base picker of a new worktree has **Start from origin**, which starts it from
the latest matching branch on origin instead of your local branch. It applies to
that thread only and starts as **Start from origin** is set in Settings.
When you send to several models, each one starts in its own worktree.

When you change a new thread's project, HAL-C2 stays in the current environment
if that project exists there. Otherwise it selects an environment that has it.

### Start in the background

In the desktop app, press `Cmd+Enter` on macOS or `Ctrl+Enter`
on Windows and Linux to start a new thread and immediately open another draft. The
next draft keeps the workspace mode and base branch you selected. With **New
worktree**, each background submission creates its own worktree.

To send the same prompt to several models on desktop, **Shift-click** models
in a new thread's model picker to add or remove them. A regular click returns to a
single model. Choose a base branch and send. Each selection starts a separate thread
and worktree while you stay in the new thread composer. This requires a Git project.

## Pin and reorder threads

Pin a thread from its menu to keep it above your active work.

On desktop, unpinning, settling, snoozing, and archiving a thread each show
a notification with **Undo** for five seconds. Undo restores the thread's previous
state, including its pinned position, and reopens an archived thread you were
viewing. `mod+z` triggers the most recent Undo when no text field is focused; see
[Keybindings](./keybindings.md#commands-with-special-behavior).
In the terminal client, **Undo settle** in the command palette brings back the thread
you settled last, to the place it had.

In the terminal client, **Linked threads…** in a thread's menu or the command palette goes
to the thread it was forked from and to its own forks, side chats and subagents, including
settled ones the list does not show.

On desktop, you can also drag files from your computer onto any thread row:
the thread opens and the files are attached in its composer, ready for
your next message. The same per-message file limits apply as when attaching
files directly; see [Attach files](./composer.md#attach-files).

On desktop, pinning or unpinning a thread keeps the sidebar at your current
scroll position instead of following the thread to its new place in the list.

A pinned thread never settles on its own. Settling it yourself removes its pin.

On desktop, drag a thread between sections to change its state. Drag a thread up into
the pinned section to pin it at the spot you drop it; drag a pinned thread down into the active
list to unpin it. Dragging a thread onto the **Settled** header settles it, and dragging a settled
thread into the active list un-settles it. A snoozed thread can be dragged out of the snoozed
shelf, which wakes it, but threads cannot be dragged into the shelf because snoozing needs a wake
time. Dragging a pinned thread out of the pinned section does not ask for unpin confirmation.
Pinned and active boundary labels appear only while dragging, without moving the rows. The
other rows slide aside to show where the thread will land. When you cross into another section,
the dragged thread shows the action the drop performs, with its icon: **Pin**, **Unpin**,
**Settle**, **Un-settle**, or **Wake**. Its status and hover actions hide during the drag. A pinned
thread keeps its pin only while it stays in the pinned section; once it leaves, the badge takes
over. Reordering within the same section shows no badge. When there are no pins, drag to the top
edge to pin a thread. Section labels stay readable for the whole drag, and the section the
thread is over takes the accent color. Section labels also
identify empty sections and a collapsed settled shelf.

Drag within the pinned or active section to change its order. Other rows slide aside to show the
spot where the thread will land. Drops into either section keep the position you choose. On
mobile, open a thread's menu and choose **Arrange threads**. Drag a handle within or between
**Pinned** and **Active** to reorder, pin, or unpin. Drop onto the **Settled** divider to
settle a thread. The dragged card shows the action before you release it. Expand **Snoozed**
or **Settled** to drag a parked thread back into either live section. Each drop saves; **Done** returns to the thread list.
**Move up** and **Move down** are also available in the thread menu. The server
saves the order, so it survives a refresh and appears on your other connected devices.

On desktop, the list also animates section changes made with thread actions such as
**Pin**, **Settle**, and **Snooze**. These transitions respect your system's reduced-motion
preference. While dragging, rows follow the insertion gap without replaying a second transition
after the drop.

New threads appear above the active threads you have arranged (on desktop, with the
[Working section](#the-working-section) off). Settling clears a thread's active
position, so using **Un-settle** returns it to the top. Pinning and snoozing preserve its active
position until you move it again. Thread activity does not change the order. The settled shelf
continues to use settlement time.

Threads a plugin started and settled, such as finished code reviews, stay off the settled shelf
unless you turn on **Show plugin threads in Settled** in Settings › General (from the command
palette in the terminal client). Search and the plugin's own page still find them, and one you
open stays listed.

If dragging is unavailable for one environment, update the HAL-C2 server running in that
environment. Pinned and active reordering require server support. Threads from older servers keep
their default order until the server is updated.

To generate a fresh title from the conversation, open a thread's menu and choose
**Regenerate title**. The action is unavailable while title generation is in progress
or when the connected environment needs a server update.

Agents connected through HAL-C2 can use the same server-owned metadata workflow to
rename a thread, regenerate its title, or link and unlink a pull request. These changes
appear on desktop and mobile without requiring the originating client to remain
open.

### The Working section

On desktop, threads whose agent is running, connecting, or waiting on background work
fold into a collapsed **Working** section above **Snoozed** and **Settled**, ordered by the
last message you sent. A thread comes back to the top of the active list when it finishes,
fails, or asks for an approval or an answer. A thread that stops waits two seconds before
it leaves, so a run that continues or a settle that follows doesn't flash it through the list.

While the section is on, the active list keeps the order threads came back in, so you can't
rearrange it; drags into other sections still work. Turn it off with **Working section** in
Settings › General to arrange the active list yourself.

### Group threads by project

In the terminal client, choose **Turn on Boring sidebar (group by project)** in the command
palette to list active threads in a folder per project, between your pinned threads and
**Snoozed**. The setting is kept on this device and starts off.

Click a folder to close or open it, its **+** to start a thread there, and right-click it to pin
the project, copy its path or open its settings. A closed folder shows how many threads it holds
and whether one needs you. With **Go to the thread list** in the command palette, use the arrow
keys: `Left` closes a folder, `Right` opens it, and `m` opens its menu.

A project without active threads has no folder unless you pin it or filter the list to it.
There is no Working section while threads are grouped.

Folders follow your own project order. To put the project with the latest message or the newest
thread first, choose **Change project order…** in the command palette. The choice is for this
terminal client only.

## Settle finished work

Choose **Settle thread** from its menu to move finished work out of the active list
without deleting the conversation. **Un-settle thread** restores it to active work
and prevents automatic settlement until new activity resumes the usual rules.
On a phone or tablet, you can also swipe a thread sideways to settle or snooze it.
Swipe all the way across to settle it at once, or to bring back a settled or snoozed thread.
Manually settling an idle thread dismisses unanswered async questions without
sending an answer or restarting the agent.

By default, environments settle inactive threads after three days and settle
threads whose pull request merged. A closed pull request can also settle an idle
thread. Work in progress, pending questions or approvals, live background work, and a
delegated task whose result the thread has not been given yet prevent automatic settlement.
A subagent's thread settles with the thread that started it, once it is idle itself.
Days a thread spent snoozed do not count as inactive: its delay starts again when it wakes.
An open linked pull request does not hold off settling for inactivity. With several linked pull requests, the thread does not settle on a merge or a
close while any one is still open; otherwise the one that finished last decides. An old
closed or merged pull request does not settle work you resumed after it closed, and a merged
pull request no longer counts once its branch has a new open one. Only messages you write
count as resuming: a turn the agent starts on its own, such as when a background command
finishes, does not undo a merge. A pull request linked after it had already merged or closed
is kept as a record and does not settle the thread.

Change these rules in **Settings › General** on desktop, or **Settings › Thread behavior** on mobile.
They continue to run when your apps are closed. On desktop, choose an environment at the
top to change only its rules, or **All environments** to update connected environments together.
Mixed values show where the selected environments disagree. Mobile applies these
rules to connected environments that support shared settings. Offline environments
and older servers keep their previous values. Changing a rule does not reopen
already settled threads.

To keep one thread out of automatic settlement, set **Auto-settle behavior** to **Disabled**
in its menu (in the terminal client, also **Turn auto-settle off** in the command palette).
The thread stays active until you settle it yourself, and settling and un-settling it keep
the choice. Set it back to **Enabled** to let the environment's rules apply again.

## Link a pull request

The server finds the PR for each unsettled thread's saved branch, even when your
apps are closed. Settled threads keep their saved links. Update the server if
automatic branch links do not appear.

On desktop, right-click a pull request link in a thread and choose
**Link to thread** to select a different PR. Use **Unlink from thread** on the
same link to return to the branch PR, if one exists.
The linked pull request participates in automatic settlement.

## Find and reference work

On desktop, open the command palette with `Cmd/Ctrl+K` or **Search** in
the sidebar to search threads across connected environments by title, project,
branch or linked pull request. A thread found by its branch or a pull request says so.
From two characters on, threads whose messages have those words are listed below the others.
Choosing a project opens the thread you last wrote in there, leaving out settled and snoozed
ones; when none is left, it starts a new one.

In the terminal client, press `Ctrl+F` and type part of a title, a project's name or a branch.
From two characters on, threads whose messages have those words are listed too, under
**In messages**, on every connected machine of your cluster. `Enter` opens the selected thread,
at the message found when it is listed for one.

To find text in the open thread on desktop, press `Cmd/Ctrl+F` or choose **Find in thread**
in the command palette. `Return` goes to the next match and `Shift+Return` to the previous
one, starting from what you are reading; matches in earlier messages that are not loaded yet
count too. `Escape` closes the bar and leaves you where you are. The environment that owns
the thread does the search, so an older one must be updated first.

In the terminal client, press `Ctrl+X` and then `/`, or choose **Find in thread** from the
command palette or by clicking the thread's title. `Enter` and `Down` go to the next match, `Up`
to the previous one, starting from the first in the thread.

Use **Settings › Keybindings** to find or customize shortcuts for searching files
and copying a thread reference. A copied reference uses the thread's pull request
link when available, otherwise its thread ID. See [keybindings](./keybindings.md)
for custom configuration.

## Inspect agent work

**Limited** means the provider stopped on a usage or rate limit. The conversation
keeps the provider's explanation. Retry after the limit resets, or switch to
another provider instance.

When the provider reports a reset time, choose **Resume at reset** to schedule a
continuation. You can cancel it from the thread. Enable **Auto-resume limited
threads** in **Settings › General** on desktop, or **Settings › Thread
behavior** on mobile, to schedule limit stops by default.
The environment must be running when the reset arrives; it resumes overdue
continuations after a restart. Sending a new message, archiving, or settling the
thread prevents a pending continuation from starting. Unsettling does not bring
it back; choose **Resume at reset** again.

In the terminal client, choose **Resume thread** on the limit notice, in the thread's
menu or in the command palette to continue right away, for example after switching to
another model. The agent continues on the model and mode the composer shows, before any
queued messages.

Choose **Snooze until reset** to hide the thread until its allowance returns.
Snooze and auto-resume are independent: snooze alone wakes the thread without
sending a message; enabling both wakes and continues it. **Wake now** cancels
the snooze. Enable **Snooze limited threads** in thread behavior settings to
snooze limit stops by default; a thread you already snoozed keeps the time you
chose. Both choices are for the agent that hit the
limit: after switching the thread to another agent, choose again what you want
to keep. Neither default applies to a subagent whose
delegating thread is archived, settled or deleted; unarchive or unsettle that thread to have
it apply again. Providers without a reset time offer manual
retry and the normal snooze choices.

On desktop, use **Agents** to follow work delegated to subagents.

Expand a tool call in the conversation to see its full command and output.
Summaries shorten shell wrappers and can still describe the latest call after it
finishes; the call's own result shows its status.

## Ask in a side chat

A side chat answers a question about a thread without stopping or steering it. It knows
the conversation so far and works in the same folder. In the terminal client, send
`/side` or `/btw` followed by your question, or choose **Side chat** in the command
palette. The thread stays beside it when the terminal is wide enough; `F6` moves
between the two.

A side chat is text only, starts with the model and permission mode the thread's composer
shows, and is in no thread list. What it needs from you shows on its thread, and you
answer it in the side chat.

Choose **Bring back** in the side chat's title menu to give its answer to the thread with
your next message there. The thread has to finish its turn first. Closing a side chat you
sent something in keeps it: choose **Reopen a side chat…** in the command palette.
Deleting a thread deletes its side chats.

## Snooze until later

Choose **Snooze → Custom…** from a thread's menu to pick a date and time in your
local time zone, or a duration in minutes, hours, or days. Durations start when
you confirm; one day means 24 hours. On desktop, you can also snooze
several selected threads together. Choose **Wake thread** to bring a thread back early.

A snoozed thread comes back by itself only when it needs you: the agent asks for
an approval or a question, or a run it started after you snoozed it fails. Work
that merely finishes, including a run the thread started on its own, leaves it
snoozed until its wake time.

The choices in the **Snooze** menu are yours to pick: up to eight, kept by the
environment, so every device connected to it shares the same list. Each is a
duration such as "In 2 hours" or a day and time such as "Tomorrow at 21:00" or
"Monday at 18:00". Which of them a menu offers, and what it calls them, follows
that device's local time: a choice is named for the day it wakes on, so on
Sunday "Monday at 18:00" reads **Tomorrow**; a time later today is left out once
it is less than an hour away, and of two choices that wake at the same minute
only the first in your list is offered. Open **Settings → Snooze options** on desktop or phone, or **Snooze
options** from the terminal client's command palette, to change, add or remove
them, or reset them to the five defaults. At least one option is always kept:
to start over, reset them.

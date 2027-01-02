# Messages and context

Give the agent a task in the composer. Add files, quote a previous response, or
include a skill when the task needs more context.

A message longer than 120,000 characters is saved as `message.txt` and attached to
it. The agent gets its beginning and end, and reads the rest from the file.

Pasting 32 KiB or more of text adds that fragment as a text-file attachment so
the agent can inspect it without filling the model context. A smaller paste also
becomes an attachment when inserting it would exceed the message limit. On a
hardware keyboard, use `Cmd+Shift+V` on Apple devices or `Ctrl+Shift+V` elsewhere
to keep a large paste editable in the composer instead.

## Attach files

Attach up to 100 files per message. Each image can be up to 10 MiB, with at most
80 MiB of images in one message. Other files, including videos, can be up to
50 MiB each, subject to the environment's upload support and limit. The agent
receives them on the environment's machine. Provider and model limits still
apply, including images already in the conversation. A video attachment gives
the agent a file path; it does not enable native video input. Antigravity does
not accept video attachments.

Uploads begin when you add an attachment, and the chip shows how much has
gone up. On mobile and in the terminal client, a message sent while an upload is
still going waits and sends when the upload finishes; on desktop, all uploads must
finish before the message can send. Retry or remove a failed upload. On desktop, reloading
before an upload finishes requires you to attach that file again.

On desktop, you can paste images into the composer, or drop files anywhere
over the conversation to attach them; a dropped folder is referenced by its
path. HEIC and HEIF photos are converted to JPEG there and when selected from the mobile photo
library; photos over the image limit are also resized to fit. On mobile, you can
also send files to HAL-C2 through another app's system share sheet.

In the terminal client, run **Attach a file** from the command palette and give the file's
path on the machine the terminal runs on; the file is uploaded, so the environment can be
another machine. A message that still waits for its files can be taken back into the prompt
with **Take back**, and it comes back by itself, with everything it held, when an upload
fails. It is sent in the mode and on the model you had chosen when you pressed Enter; what
you switch to while it waits applies from the next message. If the thread's model was changed
from another client meanwhile, the message comes back for you to check. A change of access
applies at once, also to a message that waits.

See [images and videos](#images-and-videos-in-messages) for previewing and saving media.

## Send while the agent is working

A message sent while the agent is working steers the running turn: the agent
reads it straight away and carries on with it in mind. On desktop, choose
**Settings › General › Follow-up behavior** to queue new messages for a later turn
instead. The setting applies to this client; already queued messages keep their place. Queued messages
are saved on the server and can be edited, reordered, or removed above the composer.
`Cmd+Enter` on macOS or `Ctrl+Enter` on Windows and Linux uses the opposite action:
it steers when your default is Queue and queues when your default is Steer.

Use `Cmd+Shift+Enter` on macOS or `Ctrl+Shift+Enter` on Windows and Linux to send
the oldest queued message as a steer. This leaves the current draft intact and
requires an active turn that supports steering. Change
`thread.steerQueuedMessage` in **Settings › Keybindings** to use another shortcut.

Press `Option+Up` on macOS or `Alt+Up` on Windows and Linux with the cursor at the
start of the composer to edit the most recently queued message. Change
`thread.editQueuedMessage` to use another shortcut.

Mobile has the same choice under **Settings › Follow-ups**. While a turn is
running the send button shows which action it will take. Long-press it to use the
other action for a single message, or to stop the turn and start a new one with
your message, or hold `Cmd` while sending from a hardware
keyboard. The button only offers Steer when the running agent supports it.

## Queue messages offline on mobile

Mobile keeps local copies of draft attachments, so you can preview them and queue
messages while disconnected. Uploads resume when you reconnect. Drafts and queued
messages survive app restarts.

## Custom models

On desktop, use Settings › Providers › **Models** to add an unlisted model with a custom
name and options. Only options supported by the provider integration affect turns. Antigravity
uses its account catalog and does not support custom models.

## Model defaults

HAL-C2 remembers your provider, model, and model options for new threads. A
project's configured model takes precedence; resetting that project setting
returns to the remembered selection.

Leaving reasoning level or service tier unset uses the provider's own configuration.

## Quote an assistant response

On desktop, select text within one assistant response and choose
**Cite in composer**. You can add a comment about the quote and write instructions
around it.

Select the quote in a draft or sent message to return to its source. If the source
is unavailable or has changed, the saved quote remains readable.

The chip shows your comment when it has one, or a short quote preview otherwise. Use the pencil
button to add or change the comment. To remove the citation, place the caret beside its chip and
delete it like other inline context. Copying, reloading, and restoring a
[stashed prompt](#prompt-stash) keep each comment
with its quote, and sending tells the agent which words were quoted and which comment you wrote.
The quoted text and comment count toward the message limit.

In the terminal client, run **Quote part of a reply in the prompt…** from the command palette. A
sent quote shows the passage in the words around it with your comment below, and copying the
message copies both.

Mobile displays saved quotes and comments, but does not create citations or
navigate to their sources.

## Recall a sent prompt

Press `ArrowUp` in an empty composer to bring back the last prompt you sent in this thread. Press
`ArrowUp` again to go further back, and `ArrowDown` to come forward. Moving forward past the newest
prompt clears the composer. Recall walks the prompts loaded in the thread. Attachments, terminal
context, and other extras from the original message are not restored, only the text you typed. A
composer that holds an attachment or a picked element does not count as empty.

When the composer has text, the arrow keys move the caret as usual. Recall takes over only while
the text is an unedited recalled prompt, with the caret on the first visual line for `ArrowUp` or
the last visual line for `ArrowDown`, counting wrapped lines. Editing a recalled prompt turns it
into a normal draft.

## Edit an earlier prompt

On desktop, choose **Edit from here** beneath a sent message to rewind
the conversation to before that message. Choose **Revert and keep changes** to
leave workspace files as they are, or **Revert files too** to restore them as well.
File restore is only offered for threads running in a worktree, and it is
refused when another thread or agent session also uses that directory, or one inside
or around it in the same checkout, since restoring would erase their changes. A git
worktree inside another one is separate. While another thread's turn runs in a folder
that holds the worktree, wait for the turn to end or stop it, or keep the files as they
are. File restore is also refused when HAL-C2 cannot save
your current files first, since the restore could not be undone, and when it would
replace a git repository inside the worktree, or part of one, with an earlier file: move that
repository out first, or keep the files as they are. Build caches (folders with a
`CACHEDIR.TAG`) and files over 50 MB that git does not track are not part of a checkpoint: a restore
leaves them as they are, and the thread names them. A thread that
works in the project directory rewinds the conversation only. The selected prompt and its attachments return to the composer for editing and
resending. Any unsent draft stays above the restored prompt.

This removes the selected message and later conversation from the active thread
and provider history. It does not undo external actions or separate provider
memory. The action is available only when the provider supports rewind.

## Keep or hand off a proposed plan

When the agent proposes a plan, **Implement** carries it out in the same thread. In the desktop
app the plan's menu also implements it in a new thread beside the planning one, copies it, downloads
it as a Markdown file, or saves it to a path in the thread's workspace.

## Prompt stash

On desktop, press `Option+Cmd+S` on macOS or `Ctrl+S` on Windows and Linux to save
the current prompt and its attachments for later. Wait for uploads to finish first.
With an empty composer, the same shortcut restores a single stash or opens the
stash menu when there are several.

Stashes containing uploaded files must be restored in their original environment.
Those files are retained for 24 hours. After an upload expires, restore the prompt
and use **Attach again** or remove the missing file before sending.

In the terminal client, press `Ctrl+S` to stash the prompt, and again with an empty prompt to
choose one to restore. The command palette also restores a stashed prompt into a draft you have
started, and deletes one. Every terminal client on the same computer shares these prompts, apart
from the desktop's. Files that are not images are read again from where they were, so keep them
there until you restore the prompt.

## Vim keys

On desktop, turn on **Vim keys in the composer** in Settings › General. `Esc` leaves insert
mode; `h`, `j`, `k`, `l`, `w`, `b`, `0` and `$` move, `x` deletes, `u` undoes, and `i`, `a`, `I`
and `A` insert again. `Enter` sends only in insert mode.

## Voice input

Speaking instead of typing is the [Dictation](dictation.md) plugin's: it adds
the composer's microphone, and dictated words land in your draft where your
cursor was, ready for you to review and edit before sending.

## Queued messages

On desktop, the composer shows **Interrupt** while the agent is working and the draft is
empty. Adding text or attachments replaces it with a steer arrow. Click it to send a message into
the active turn, or press `Enter` on desktop. Hold `Cmd` on macOS or `Ctrl` on Windows and Linux to
switch the button to a queue icon. Click while holding that key, or press `Cmd+Enter` or
`Ctrl+Enter` on desktop, to queue the message for after the active turn.

Queued messages appear above the composer. Rows show a thumbnail of any attached image alongside
the text. Drag a row by its handle to reorder it, use the handle's arrow keys, promote the message
to a steer, or remove it.

A queued message runs in the mode it was sent in, Plan or Build, even if you switch the thread
before its turn comes; its row names that mode while the thread is in the other. A change of
access applies to queued messages at once.

Stopping the agent holds the queue, and so does a server restart: saved queued messages keep
their order and wait. Choose **Resume queue** above the composer on desktop or in the queue sheet
on mobile, or press `Ctrl+X` then `q` in the terminal client (also **Resume the queue** in its
command palette). Sending a message resumes it too. You can edit, reorder, or remove held messages
without starting them. A message you queue while the queue is held waits behind them.

When a task the agent delegated finishes, its result waits at the front of the queue, so the
agent hears it before your next message. It cannot be moved, edited, or sent as a steer.
Removing it means the agent is not woken for that task; the task's result stays readable.

A queued row shows its message's attachments; select one to open it full size, as in the
timeline.

The pencil on a queued row opens that message in the composer for editing. The original message
stays in the queue until you save, and its row is highlighted while you edit. The message's
attachments appear above the text with a remove control, and new images can be added the usual way.
The checkmark saves the queued message in place; **Cancel** on its row leaves it unchanged. Whatever
you had typed in the composer before starting the edit is restored afterwards. If the queued
message starts or is removed while you are editing, the edit ends: changed content moves into the
composer when it is empty, and is discarded otherwise.

## Goals

On Codex and Claude, `/goal` followed by what you want done has the agent keep working until it
gets there. The thread shows the goal and where it stands.

In the terminal client, the goal at the end of the thread has **Clear goal** (`^X y`), also while
the agent works, and, for a goal that stopped short, **Resume goal** (`^X j`) once the turn has
ended. Claude cannot resume a goal. Both are in the command palette too.

- `/goal` alone says what the goal is, and `/goal clear` removes it.
- Codex also takes `/goal pause` and `/goal resume`. Stopping a Codex goal pauses it.
- Stopping Claude ends its turn, but the goal stays set: Claude checks it again at the end of your
  next message.
- A new goal, or `/goal resume`, sent while the agent works stops the current turn and starts next,
  ahead of the queue. `/goal clear` and `/goal pause` stop the turn only when it is working toward
  the goal, and otherwise wait for it. Send one with the queue shortcut to have it wait its turn.

## Commands and skills

Type `/` for commands or `$` to add a skill from the selected environment and
provider. On mobile, both are also available before starting a thread on
**New task**.

The slash menu also includes skills unless you turn off **Settings › General ›
Show skills in slash menu**. Only skills enabled for the provider are listed.
They include the skills and commands of the folder the thread works in, its
project or worktree, read when the composer first opens there and again after
five minutes, so a skill added to the project shortly shows up.

Provider commands must start the message to run. HAL-C2 commands such as
`/model` and `/plan`, and skill mentions, work on any line. After other text, the menu
opens only for a word that starts a command or skill name, so words such as `/tmp` stay
part of your message and Enter sends it.

In the terminal client, send `/clear` to start over in the same thread: your next message starts a
fresh session, and the agent is given nothing from before it. The thread keeps its history, with a
**New session** divider above that message. To go on in the current session instead, press Esc with
nothing typed, or select the × on the notice above the composer.

Send `/compact` in an existing conversation to reduce context usage when the
provider supports it. Desktop also offers compaction from the context meter.

## Context in your message

Context you attach lands where your cursor is, as a chip inside your text: a terminal excerpt,
a review comment from a diff or file, a preview annotation, or a file. You can type before and
after a chip, move it by cutting and pasting, and delete it like a character. Hover a chip for
its brief details. Select a terminal excerpt to open its captured output, or select a review
comment, picked element, or preview annotation to open its full details. Chips read as "Terminal
excerpt, Terminal 1 lines 3-4" and similar to screen readers.

A pull request appears as its icon and number. Its color reflects whether it was open, draft,
merged, or closed when it was attached. Select it to inspect the captured title and branches,
then choose **Open pull request** to visit the pull request. On desktop, type `#` to browse the newest
pull requests in the current project's repository. Continue typing digits to filter the recent list
by any part of its pull request numbers. A complete number is also resolved directly, even when that
pull request is older than the recent list. Type a single word after `#` to search pull requests in
the repository by text. Choose a result to insert it as a chip.

In the terminal client, `#` lists the project's open pull requests, and choosing one inserts a link
to it. Type `@` there for a file or folder, or at least two letters of a model's or provider's name
to name a model. Naming a model tells the agent which one you mean; the thread keeps running on its
own. Enter, Tab or a click takes a suggestion, and Escape leaves what you typed as text.

Another thread can be context too. Type `@` followed by part of its title to pick one from
the same server, or on desktop drag a thread out of the sidebar and drop it on the
composer; a multi-selection drops together. The chip shows the thread's current title and
opens it when selected. Your prompt only carries a reference: the agent reads the thread's
history on demand, so attaching a long thread costs nothing until the agent looks. Attaching a
thread does not change it, and the agent cannot send messages to it unless you ask.

Images keep their thumbnail shelf above the text and also get a chip at your cursor, so you can
say exactly which image you mean. Deleting an image chip leaves the image on the shelf; removing
the thumbnail asks first when the image is still mentioned in your text, then removes both. Files
exist only as chips: deleting a file's last chip removes the file from the message.

Copy text that holds chips and paste it into another draft, in the same thread or another one,
and the chips come along with what they point to. Images and files are fetched again from the
environment they came from; while that happens the chip shows a dashed outline, and if it cannot
complete HAL-C2 tells you and leaves the chip for you to remove or replace. A chip whose
context is no longer available shows the same dashed outline; hover it for what to do.

Copying a message with the copy button, or copying text out of it, gives other apps readable
Markdown with a link in place of each chip. Older messages that were sent before chips still
show their context. Stashing a prompt keeps its chips and what they point to; restoring brings
them back.

On mobile, tap a chip to inspect its content. File references open the current file; attached
files show the copy that was attached to the message.

## Attached files

Select a file chip in your draft or a sent message to preview it. Code and JSON use syntax
highlighting; Markdown, HTML, CSV, and TSV offer rendered and raw views. A Mermaid diagram, in a
reply, a page or a rendered file, is drawn; one that can't be drawn shows its source and why, and
the terminal client draws flowcharts, sequence, state and class diagrams in characters and shows
other types as their source. Audio files have
playback controls. Large text files show a limited preview; save the file to read it in full.

On desktop, files open beside the conversation with the same controls as a workspace
file: a header row with the view toggle, **Copy contents** and **Save file**. On mobile, documents
open in the same file screen as workspace files; its menu holds **Copy contents**, **Save or
share** and **Open in file viewer**. Pictures, videos and PDFs keep their native viewers, and
other document formats such as Word or Pages open in the device's own viewer when it has one.
If nothing on the device can show a format, save or share it to open it elsewhere.

## Images and videos in messages

Select an image or video attachment or link to preview it. Playback support depends
on your device; save an unsupported video to open it in another app.

On desktop, right-click media to save it or copy its path or URL. On mobile,
touch and hold an image or video thumbnail and choose **Save or share**. On iOS,
return to the thumbnail to open this menu after watching a full-screen video.

File links refer to the environment's machine, including when you connect remotely.
Previews use the original file, even outside the workspace. Moving or deleting it
can break the preview, so save a copy if you need to keep it.

## Files outside the workspace

Follow an agent's file link to read a report or other file outside the workspace.
These files open read-only. An HTML file outside the workspace cannot load scripts,
styles, or images from neighboring files.

## HTML and PDF files in the file viewer

On desktop, HTML and PDF files open as rendered pages. Switch an HTML
file to source view to read its markup; a link to a specific line opens source
automatically. HTML previews cannot access your HAL-C2 session.

On mobile, select a PDF attachment or link to open it. iOS uses the native viewer;
Android opens a compatible installed file viewer.

## Mermaid diagrams

On desktop and mobile, a `mermaid` code block is drawn as its diagram in replies, on pages in a
Space, and in Markdown files, and a whole `.mmd` file is drawn in the file viewer. Switch to the
source to read or copy it. A diagram that can't be drawn shows its source and says why, with the
line of the mistake when there is one.

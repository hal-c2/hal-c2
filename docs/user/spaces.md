# Spaces

A Space holds pages that you and your agents write together: plans, notes, research, anything
you want to keep beside your threads rather than inside one. Open **Spaces** from the command
palette, or from the home screen on the phone. HAL-C2 starts you with a **Personal** Space; make
more to keep subjects apart, and rename them as you go. A Space can only be deleted once it is
empty.

Every device paired with your MC sees the same Spaces, and an edit shows on each of them as it
lands. An open page shows who else is on it: your other devices, and any agent working on it.

## Pages

A page is a list of blocks: paragraphs, headings, checklists, callouts and links to its subpages.
A page can sit inside another page, and you can move it to the top of the Space or into another
page at any time. Comment on a block to leave a note on it, and resolve the comment when it is
dealt with; a resolved comment can be reopened. Start a comment with `@agent` to
[ask an agent](#agents-working-in-a-space) about that block.

A page you move to the trash takes the pages inside it along. It can't be edited there, and
restoring it brings them all back. Deleting it from the trash removes it for good, with its
comments.

Every edit is kept in the page's history, which names who wrote each version, you or an agent's
thread. Restoring a version is an edit of its own, so a restore can be undone by restoring the
version before it.

You can also make a page from a thread, which writes a summary of it (this needs a text
generation provider), import Markdown as a new page, or export a page as Markdown. A page can
update itself on a schedule from an instruction you give it; it rewrites only its generated part
and never what you wrote by hand. See [charts](charts.md) for charts on a page and
[sites](sites.md) to publish one.

## Search and links

Search a Space from the box at the top of its page list. Every word you type must appear in a
page's title or text; pages whose title matches come first. Pages in the trash are left out. Names like `C++` or `C#` are
found as written.

Link to another page by writing `[[Page title]]`, or `[[Page title|other words]]` to show other
words; a subpage is linked too. A page's links, opened from its menu or its **Links** button, list the pages it links to,
the pages that link to it, and every dead link in the Space: one whose page is missing or in the
trash. Restoring or creating that page brings the link back. Links inside code are only text.
In the terminal client, `/` searches, `b` shows the page's links and `K` the Space's dead links.

## The page's prompt

A page is written from the prompt at the bottom of the page, the same prompt a thread uses. On the
desktop it is the only prompt on screen while a page is open, and it is the thread's prompt again
once you open a thread. Each page keeps its own draft, apart from every other page and thread.

- Plain words become a new block at the end of the page.
- `/` picks the kind of block, and `/visualize` asks for a [chart](charts.md).
- Start with `@agent` to ask an agent to work on the page, such as `@agent tidy this into a
  checklist`. Take `@agent` back out and the words are a block again.

An ask takes what the prompt gives a turn: the model and its effort, the mode, attachments, file
mentions and skills. It runs in the project you last worked in, on the model a new thread there
would use, unless you pick another project or model in the prompt; the prompt says where the ask
will run before you send it. If the ask is refused, your words and attachments stay in the prompt
to try again.

Stop a working agent from the prompt as you would stop a turn. An agent slow to stop can be
stopped again.

## Agents working in a Space

An ask from a page starts an ordinary thread, which shows in the sidebar, and the page links to
it. The page says what its agent is working on, then whether it finished and changed the page,
finished without changing it, was stopped, or failed and why. Dismiss that once you have read it.
Whatever the agent wrote before it stopped or failed stays on the page.

A page has one agent at a time, and a second ask is refused until the first is done. There is no
queue or steering on a page: to tell a working agent more, write in its thread. Its approvals,
questions and plans are asked in its thread too; in the terminal client the page says when its agent
waits for you, and `o` opens the question. The agent works in the project's own folder, never a
worktree, and the thread can go elsewhere afterwards.

An agent's edits land live and are versions in the page's history under its thread's name, so
anything it did can be undone by restoring an earlier version. Asking needs no approval of its
own beyond what the agent's mode asks for. An ask is refused on a page in the trash, when no
project is left on the MC, and in a project whose HAL-C2 tools are turned off. Deleting the
agent's thread ends the ask, and the page says so.

Start a comment with `@agent`, such as `@agent is this still true?`, to ask about the block it is on.
The agent answers under your comment, and can change the page as any ask can. An agent's own comment
never asks another agent. If the ask is refused, for one because an agent is already working on the
page, the comment is not written.

An agent in any other thread can work on a page too. While it does, the page shows it by its
thread, and its edits are versions in the history under that thread's name. Agents can also make and
edit slide decks when you ask them to in a thread.

You and an agent can write in the same block at the same time. Each edit says which words it
was made from, so changes to different words are merged and both survive. If you both changed
the same words, the second edit is not written over yours: it stays under the block as a
conflict showing both versions, the agent is told not to retry it, and you settle it there by
keeping the block's words or taking the other edit, or by editing the block yourself. An agent's
later edits to the block don't settle it: the conflict waits for you. An agent's edit also
carries a short summary of itself, shown under the block it wrote.

## Project files

Each project with Space files, its Markdown unless the project chooses otherwise, has its own
section in the Space sidebar, listing those files by folder. Sections start collapsed, and each
device remembers which ones you opened. Pick a file to edit it in place as a page: the page is the
file, and an edit is written to it. See
[Project files in the Space view](project-files.md) for which files count and what happens when
the page and the file both change.

## Keyboard

`mod+Alt+P` opens Spaces on the desktop, outside a terminal; change it under **Space: Open** in
**Settings › Keybindings**. In the terminal client, press `Ctrl+X` and then `p`.

An ask about the open page can start from the page's menu, the command palette, or a key. It
keeps whatever you had written in the prompt, with `@agent` in front of it.

On the desktop the command is `space.agent.focus`, listed as **Space: Ask an Agent About the Page**.
It has no default key; bind one in **Settings › Keybindings**. In the terminal client, `A` on a page
does the same, and `A` on a slide deck asks about the deck. There `s` stops the agent, `o` opens its
thread and `z` clears what the deck says about it.

Search the Space, a page's links and a page's history have a palette entry and a key each on
the desktop, listed in **Settings › Keybindings** and changeable there:

| Palette entry     | Command              | Default key       |
| ----------------- | -------------------- | ----------------- |
| Search Space      | `space.search.focus` | `mod+Alt+Shift+F` |
| Show page links   | `space.links.open`   | `mod+Alt+Shift+L` |
| Show page history | `space.history.open` | `mod+Alt+Shift+H` |

Search puts the keyboard in the Space's search field. Links and history need a page open and
say so when none is.

## On the phone and in the terminal

On the phone, a page made from a thread opens once it has been written, even if you went to
look at other Spaces meanwhile.

In the terminal client, `.` on a block opens its menu: a heading's level, an alert's kind, code's
language, and a table's cells, rows and columns. `Tab` and `Shift+Tab` indent and outdent a list
item with what is nested under it, `w` copies a block or a comment, and `Enter` opens or closes a
collapsed section. If a change to a block or a slide, or a comment, can't be saved, what you typed
stays on the page or the deck, on this device, even after you close the terminal client: `e` tries
again, `w` copies it and `d` drops it. The last 20 are kept. When the page itself is gone, its text
waits in the Space's list of pages, to copy or drop.

The terminal client marks the block another of your devices is at, and says when someone is typing
in it. Your other devices see the same of you.

The terminal client shows an image on a page as text. Press `Enter` on it to see the image, if your
terminal can draw images; an image from the web is fetched only then. A slide can carry one of the
Space's images: `i` on the slide picks it, shows it or takes it off. The slide names the image, and
`v` opens it on its own while you present; `Esc` goes back to the slide. The page prompt attaches
any file of your machine with **Attach a file…** in the command palette, and `@` mentions a thread
as well as a file. It has no vim keys or rich text.

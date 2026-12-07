# Ljós Studio

[Ljós Studio](https://github.com/hal-c2/ljos-studio) is the design tool for Ljós
apps. The Ljós Studio plugin ships with every MC and is off until you turn it on
in **Settings → Plugins**. With Studio installed on the MC's machine, it gives
your agents Studio's design tools and adds a **Studio** page.

## Install Studio

Studio runs on the machine of the MC, not on the device you look from. Install
it there: run `mise run install` in a Ljós Studio checkout, or
`cargo install --path crates/studio --locked`. If `studio` is not on the PATH
of the MC, set **Studio program** in the plugin's settings. Previews and decks
also need the `ljos` program: put it on the PATH, set `LJOS`, or set
**Ljós program for previews**. Until Studio is found, agents get nothing from
the plugin and the Studio page says how to install it.

## Agents

Each agent session gets Studio's MCP server, started in the thread's checkout:
its worktree, else the project's folder. It sits beside your
[MCP connectors](mcp-connectors.md) and follows their rules: a session gets it
when it starts, a project turns it off as it does a connector
(`plugin:ljos-studio:ljos-studio`), and a connector of yours named `ljos-studio`
takes its place.

Claude, Codex and the ACP agents (OpenCode, Cursor, Grok, Antigravity and
registry agents) get it. Muse agents take only HTTP servers and Pi agents take
none yet, so neither gets Studio.

**What agents may do with Studio** in the plugin's settings sets how far they
reach: edit documents, write files and run previews (the default), edit
documents only, or look only.

## The Studio page

Pick a machine (when you have several) and a project. The page shows:

- the tokens in the project's `DESIGN.md`, with a swatch beside each colour;
- the project's Studio comment pins, open and resolved, with where each sits;
- the exports Studio wrote under the project's `build/` folder, newest first.

From it:

- **Hand the open pins to an agent** starts a thread in the project whose agent
  works through the open pins with Studio's tools, resolving each one it
  settles and replying on the ones it cannot.
- **Export deck** renders a document as a PDF or PowerPoint deck under
  `build/pdf/` or `build/pptx/` in the project, on the MC's machine.
- **Open in Studio** opens the project in Studio's window on the MC's machine,
  which the button names. Looking from another device, you still open it there,
  not on that device; a machine with no display refuses. Open the exported deck
  from that machine, or copy it from the project's `build/` folder.

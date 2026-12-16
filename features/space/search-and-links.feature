# Sources:
#   claude-cleanroom spec.txt, OK-FR-03 (search a Space) and OK-FR-04 (links, backlinks
#     and dead links); clean-room design doc, no other project's source
#   packages/contracts/src/space.ts (space.search, space.page.links, space.links.dead)
#   apps/server-ex/lib/hal_c2/space/search.ex and apps/server-ex/lib/hal_c2/space/links.ex
#   apps/server-ex/lib/hal_c2/space/markdown.ex (a subpage is written `[Title](#pageId)`)
#   packages/qml/HalC2/Mobile/SpacePageView.qml (keepRevealed, keepEditingInView)

Feature: Searching a Space and following its links
  Search finds a Space's live pages by their title and their blocks' text. A page links to
  another by a subpage block, a wikilink `[[Title]]` or `[[Title|label]]`, or a Markdown
  link to the page's id, `[label](#pageId)`; never from inside code. A link is dead when
  its page is missing or in the trash. Search and links are read from the Space when asked,
  so they follow every edit, rename, trash and restore; nothing is kept beside the Space.

  Background:
    Given a connected environment
    And the Space "Knowledge"

  @mc
  Rule: The MC answers searches and link questions

    Scenario: Full-text search ranks title matches above body matches
      Given the page "Daily Notes" reads "We reviewed the telemetry pipeline today."
      And the page "Telemetry Overview" reads "Metrics and traces for the cluster."
      When the user searches the Space for "telemetry"
      Then the search results are "Telemetry Overview, Daily Notes"
      And the search result for "Telemetry Overview" matched in "title"
      And the search result for "Daily Notes" matched in "body"

    Scenario: A name written with symbols is not found by its letter alone
      Given the page "Toolchain" reads "We build the helpers in C++."
      And the page "Caches" reads "Every cluster keeps a cache."
      When the user searches the Space for "C++"
      Then the search results are "Toolchain"

    Scenario: Trashing a page removes it from search and restoring brings it back
      Given the page "Scratchpad" reads "Unique obsidian notes"
      When the user searches the Space for "obsidian"
      Then the search results are "Scratchpad"
      When the user moves the page "Scratchpad" to the trash
      And the user searches the Space for "obsidian"
      Then the search results are empty
      When the user restores the page "Scratchpad"
      And the user searches the Space for "obsidian"
      Then the search results are "Scratchpad"

    Scenario: Wikilinks and subpage links populate outgoing links and backlinks
      Given the page "Architecture"
      And the page "Submodule" inside "Architecture"
      And the page "Architecture" has a subpage link to "Submodule"
      And the page "Design Notes" reads "See [[architecture|the arch]] for details."
      When the user inspects links on "Architecture"
      Then "Architecture" has backlinks from "Design Notes"
      And "Architecture" has outgoing links to "Submodule"
      When the user inspects links on "Submodule"
      Then "Submodule" has backlinks from "Architecture"

    Scenario: Missing and trashed targets appear as dead links and revive on create or restore
      Given the page "Roadmap"
      And the page "Hub" reads "Read [[Roadmap]] and [[Upcoming Spec]]."
      When the user checks dead links in the Space
      Then the dead links include "[[Upcoming Spec]]" with reason "missing"
      And the dead links do not include "[[Roadmap]]"
      When the user moves the page "Roadmap" to the trash
      And the user checks dead links in the Space
      Then the dead links include "[[Roadmap]]" with reason "trashed"
      When the user restores the page "Roadmap"
      And the user makes the page "Upcoming Spec"
      And the user checks dead links in the Space
      Then there are no dead links in the Space

    Scenario: Links inside inline code are ignored
      Given the page "Architecture"
      And the page "Style Guide" reads "Write `[[Architecture]]` to create a link."
      When the user inspects links on "Architecture"
      Then "Architecture" has no backlinks

    Scenario: An escaped bracket opens no link
      Given the page "Architecture"
      And the page "Style Guide" reads "Write \[[Architecture]] to show the syntax."
      When the user inspects links on "Architecture"
      Then "Architecture" has no backlinks

    Scenario: Code closes only on a run of backticks as long as the one that opened it
      Given the page "Architecture"
      And the page "Style Guide" reads "Two ``[[Architecture]]` do not close one."
      When the user inspects links on "Architecture"
      Then "Architecture" has backlinks from "Style Guide"

  @desktop @mobile
  Rule: The client draws wikilinks as the MC reads them

    Scenario: A wikilink inside code is not drawn as a link
      Given the page "Hub" reads "``[[Roadmap]]`` is how [[Roadmap|the plan]] is linked."
      When the user opens the page "Hub"
      Then only the wikilink outside the code is drawn as a link

  @desktop @mobile @tui
  Rule: The user searches and follows links in the client

    Scenario: The user opens a page from the Space's search
      Given the page "Telemetry Overview" reads "Metrics and traces for the cluster."
      When the user searches the Space for "traces"
      And the user opens the search result "Telemetry Overview"
      Then the page "Telemetry Overview" is open

    Scenario: Opening a search hit shows its matching block
      Given the page "Runbook" has 30 paragraphs and then reads "Unique sentinel block at the bottom."
      When the user searches the Space for "sentinel"
      And the user opens the search result "Runbook"
      Then the page "Runbook" is open
      And the block "Unique sentinel block at the bottom." is in view and marked

    Scenario: Opening a search hit whose block is gone opens the page at the top
      Given the page "Runbook" has 30 paragraphs and then reads "Ephemeral sentinel block."
      When the user searches the Space for "Ephemeral"
      And elsewhere the block "Ephemeral sentinel block." on "Runbook" is deleted
      And the user opens the search result "Runbook"
      Then the page "Runbook" is open at the top without a marked block

    Scenario: A hit with no block on the page already open takes the mark off and goes to the top
      Given the page "Runbook" has 30 paragraphs and then reads "Unique sentinel block at the bottom."
      When the user searches the Space for "sentinel"
      And the user opens the search result "Runbook"
      Then the block "Unique sentinel block at the bottom." is in view and marked
      When the user searches the Space for "Runbook"
      And the user opens the search result "Runbook"
      Then the page "Runbook" is open at the top without a marked block

    Scenario: A hit with no block on a page the user has scrolled by hand goes to the top
      Given the page "Runbook" has 30 paragraphs and then reads "Unique sentinel block at the bottom."
      When the user searches the Space for "sentinel"
      And the user opens the search result "Runbook"
      And the user scrolls the page by hand
      And the user searches the Space for "Runbook"
      And the user opens the search result "Runbook"
      Then the page "Runbook" is open at the top without a marked block

    Scenario: The user opens the page a wikilink names
      Given the page "Roadmap"
      And the page "Hub" reads "Read [[Roadmap]] first."
      When the user follows the link "Roadmap" on "Hub"
      Then the page "Roadmap" is open

    Scenario: A link to a page under a trashed parent does not open as live
      Given the page "Archive"
      And the page "Spec" inside "Archive"
      And the page "Hub" reads "Read [[Spec]] first."
      And the page "Archive" is in the trash
      When the user follows the link "Spec" on "Hub"
      Then the page "Spec" does not open
      And the client says the linked page is in the trash

    Scenario: The links of the open page list its backlinks and the Space's dead links
      Given the page "Roadmap"
      And the page "Hub" reads "Read [[Roadmap]] and [[Upcoming Spec]]."
      When the user opens the links of "Roadmap"
      Then the links show a backlink from "Hub"
      And the links show 1 dead link in the Space

    Scenario: The open links view refreshes when the Space changes elsewhere
      Given the page "Roadmap"
      And the page "Hub" reads "Notes."
      When the user opens the links of "Roadmap"
      And elsewhere the page "Hub" reads "Read [[Roadmap]] and [[Upcoming Spec]]."
      Then the links show a backlink from "Hub"
      And the links show 1 dead link in the Space

  # The window's own palette and keys reach what the Space view's buttons do: the desktop
  # lists "Search Space" and "Show page links" in the command palette and binds
  # space.search.focus (mod+alt+shift+f) and space.links.open (mod+alt+shift+l). The terminal
  # client has the same as palette entries and chords (apps/tui/src/keymap.ts); the phone has
  # neither a palette nor keys.
  # The phone's keyboard shrinks the page; the desktop has no such resize.
  @mobile
  Rule: The phone keeps the block being edited in view over a search hit's mark

    Scenario: Editing a block while a search hit is marked keeps the edited block in view
      Given the page "Runbook" has 30 paragraphs and then reads "Unique sentinel block at the bottom."
      When the user searches the Space for "sentinel"
      And the user opens the search result "Runbook"
      Then the block "Unique sentinel block at the bottom." is in view and marked
      When the user starts editing the block "Paragraph 24"
      And the keyboard comes up
      Then the block "Paragraph 24" is in view

  @desktop
  Rule: The user searches the Space and opens a page's links from the command palette and the keyboard

    Scenario: The user opens the open page's links from the command palette
      Given the page "Roadmap"
      And the page "Hub" reads "Read [[Roadmap]] first."
      When the user opens the page "Roadmap"
      And the user runs "Show page links" from the command palette
      Then the links show a backlink from "Hub"

    Scenario: The user opens the open page's links with its keybinding
      Given the page "Roadmap"
      And the page "Hub" reads "Read [[Roadmap]] first."
      When the user opens the page "Roadmap"
      And the user presses the "space.links.open" keybinding
      Then the links show a backlink from "Hub"

    Scenario: The user starts a search from the command palette
      Given the Space's sidebar is on screen
      When the user runs "Search Space" from the command palette
      Then the Space's search field has the keyboard

    Scenario: The user starts a search with its keybinding
      Given the Space's sidebar is on screen
      When the user presses the "space.search.focus" keybinding
      Then the Space's search field has the keyboard

    # The Space view is not loaded yet when the command runs from a thread, so the request
    # waits for the field instead of being lost.
    Scenario: The user starts a search from a thread with the command palette
      Given a thread is on screen while the Space is followed
      When the user runs "Search Space" from the command palette
      Then the window shows the Space
      And the Space's sidebar is drawn
      And the Space's search field has the keyboard

    Scenario: The user starts a search from a thread with its keybinding
      Given a thread is on screen while the Space is followed
      When the user presses the "space.search.focus" keybinding
      Then the window shows the Space
      And the Space's sidebar is drawn
      And the Space's search field has the keyboard

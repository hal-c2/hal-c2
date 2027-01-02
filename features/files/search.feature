# Sources:
#   https://github.com/pingdotgg/t3code/pull/37927
#   https://github.com/pingdotgg/t3code/pull/37138
#   https://github.com/pingdotgg/t3code/pull/33138
#   https://github.com/pingdotgg/t3code/pull/38585
#   https://github.com/pingdotgg/t3code/pull/38337
#   https://github.com/pingdotgg/t3code/pull/39285
#   https://github.com/pingdotgg/t3code/pull/37451
#   https://github.com/pingdotgg/t3code/pull/36588
#   https://github.com/pingdotgg/t3code/pull/36273
#   https://github.com/pingdotgg/t3code/pull/24578
#   https://github.com/pingdotgg/t3code/pull/23182
#   https://github.com/pingdotgg/t3code/pull/30569
#   https://github.com/pingdotgg/t3code/pull/29167
#   apps/server-ex/lib/hal_c2/workspace.ex (search_entries, rank, search_contents)
#   apps/web/src/components/search/ProjectContentSearchDialog.tsx
#   apps/server/src/workspace/WorkspaceSearchIndex.ts (content time budget, per-file cap, whole words, ranges)
#   apps/server/src/workspace/WorkspaceEntries.test.ts (typo-resistant file search)
#   apps/web/src/components/files/ProjectFilePicker.tsx
#   apps/web/src/components/files/ProjectFilePicker.logic.ts (limit, highlighted characters)
#   apps/web/src/components/CommandPalette.tsx (Go to file, Search project contents)
#   apps/tui/src/features.backlog.test.ts (file mentions)
#   packages/contracts/src/filesystem.ts (ProjectSearchEntriesInput, ProjectSearchContentsInput)
#   packages/contracts/src/rpc.ts (projects.searchEntries, projects.searchContents)
#   packages/contracts/src/keybindings.ts (filePicker.toggle, projectSearch.toggle)
#   apps/desktop-qt/src/native/CommandPaletteController.cpp (files and content modes)
#   https://github.com/pingdotgg/t3code/pull/30448
#   https://github.com/pingdotgg/t3code/pull/30467
#   https://github.com/pingdotgg/t3code/pull/26126
#   https://github.com/pingdotgg/t3code/pull/35020
#   https://github.com/pingdotgg/t3code/pull/35059
#   https://github.com/pingdotgg/t3code/pull/35239
#   https://github.com/pingdotgg/t3code/pull/35460
#   https://github.com/pingdotgg/t3code/pull/35673
#   https://github.com/pingdotgg/t3code/pull/35672

Feature: Searching project files
  The user finds files by name and finds text across a project's files.

  Background:
    Given a connected environment with the project "shop"
    And "shop" holds "src/cart.ts", "src/lib/cart-total.ts", "docs/shopping-cart.md" and "assets/logo.png"

  # Upstream #36588: find files in newline-named nested worktrees.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Exact paths reach nested worktrees with newlines in their names
    Given an ignored nested worktree has a newline in its directory name
    When the user looks up a file by its exact project path
    Then the file can be attached or opened from a thread link

  # Upstream #24578: workspace search finds symbolic links by their own names.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Workspace search finds symbolic links by their own names
    Given the project has file and directory aliases matching "link" and an ignored alias
    When the user searches for "link" in Files or with @
    Then each visible alias appears once with its target's kind
    And the search does not descend through directory aliases

  # Upstream #36273: a large file being indexed leaves other threads accessible.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui
  Scenario: A large file being indexed leaves other threads accessible
    Given the file watcher is reading a large changed file
    When the user starts a file search and opens another thread
    Then the thread opens before the watcher finishes

  Rule: Finding files by name

    @mc
    Scenario: Name matches rank above path matches and shorter paths win ties
      When a client searches "shop" for files named "cart"
      Then "src/cart.ts" is ranked first
      And "src/lib/cart-total.ts" is ranked before "docs/shopping-cart.md"

    @mc
    Scenario: Letters typed in order find a file even when they are not adjacent
      When a client searches "shop" for files named "sct"
      Then "src/cart.ts" is returned

    # Legacy: apps/server/src/workspace/WorkspaceEntries.test.ts (supports typo-resistant file search through fff)
    @mc @priority-low
    Scenario: A name typed with two letters swapped still finds the file
      Given "shop" holds "src/Composer.tsx"
      When a client searches "shop" for files named "compoesr"
      Then "src/Composer.tsx" is returned

    @mc
    Scenario Outline: A leading mention or relative prefix is ignored
      When a client searches "shop" for files named "<query>"
      Then "src/cart.ts" is returned

      Examples:
        | query      |
        | @cart      |
        | ./src/cart |

    @mc
    Scenario Outline: A search can be narrowed to one kind of entry
      When a client searches "shop" for <kind> named "<query>"
      Then only <returned> is returned

      Examples:
        | kind        | query | returned           |
        | folders     | src   | "src"              |
        | image files | logo  | "assets/logo.png"  |

    # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.test.ts (filters image searches before applying the result limit)
    @mc @priority-low
    Scenario: A search for image files drops everything else before it applies the limit
      Given "shop" holds 300 files named like "logo" and only 3 of them are images
      When a client searches "shop" for image files named "logo" with a limit of 50
      Then the 3 images are returned
      And the result is not marked as truncated

    # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.test.ts (filters image searches ... kind directory)
    @mc @priority-low
    Scenario: Asking for folders and image files at once returns image files
      Given "shop" holds "public/icon.svg" and the folder "public"
      When a client searches "shop" for image files and folders with an empty query
      Then only "public/icon.svg" is returned

    @mc
    Scenario: A search returns a limited number of matches and says there are more
      Given "shop" holds 300 files named like "cart"
      When a client searches "shop" for files named "cart" with a limit of 50
      Then 50 entries are returned
      And the result is marked as truncated

    # Neither server records which files were opened; both rank an empty search by
    # how recently files changed (the TS index's modification frecency).
    @mc
    Scenario: An empty file search lists the files that changed most recently first
      Given "docs/shopping-cart.md" changed most recently
      When a client searches "shop" for files with an empty query
      Then "docs/shopping-cart.md" is listed first

    @desktop @mobile @backlog-mobile
    Scenario: The file picker opens the chosen file
      When the user goes to a file and types "cart"
      And the user picks "src/cart.ts"
      Then "src/cart.ts" opens in the viewer

    @desktop @mobile @backlog-mobile
    Scenario: The file picker says when nothing matches
      When the user goes to a file and types "zzz"
      Then the user is told no files match

    @backlog @desktop @mobile @priority-low
    Scenario Outline: The file picker says when it is still working or has nothing to list
      Given <state>
      When the user goes to a file
      Then the picker says "<message>"

      Examples:
        | state                                   | message                    |
        | the project's files are still indexing  | Indexing workspace files…  |
        | a search is still running               | Searching workspace files… |
        | the project has no files                | No files found.            |

    @backlog @desktop @priority-low
    Scenario: The picker lists only files, in the order the environment ranked them
      Given the environment ranks "src/cart.ts" above "src/cart/index.ts" for "cart"
      When the user goes to a file and types "cart"
      Then only files are listed, folders are left out
      And "src/cart.ts" is listed before "src/cart/index.ts"
      And the characters that matched are highlighted in each path

    @backlog @desktop @priority-low
    Scenario: The picker lists at most 200 files
      Given 500 files match "a"
      When the user goes to a file and types "a"
      Then 200 files are listed

    # Upstream #26126: a project at the home folder read nearly every file under it, which on
    # Windows downloaded online-only OneDrive files.
    @mc @priority-high
    Scenario: A project at the home folder does not read every file under it
      Given the project's folder is the user's home folder
      When the user searches its files by name
      Then the MC does not read the contents of the files under the home folder
      And files kept only online are not downloaded
    # Upstream #35239: file search treated a literal "{" in a query as a glob brace pattern,
    # returning no matches for filenames containing braces.
    @mc
    Scenario: File search finds filenames containing literal curly braces
      Given "shop" contains "src/foo{bar}.ts"
      When a client searches files in "shop" for "foo{bar}.ts"
      Then the matches include "src/foo{bar}.ts"

    # Upstream #38585: every finished turn rescanned a project's file index and kept it in memory, though nobody searched any more.
    @backlog @mc @priority-low
    Scenario: A file index nobody searches is let go while turns keep finishing
      Given a client searched the files of "shop" once, 20 minutes ago
      When a turn in "shop" finishes
      Then the MC releases the file index of "shop" instead of scanning the project again
      And the next search of "shop" builds the index anew
      But an index searched within the last 15 minutes is brought up to date after the turn

    # Upstream #35673: workspace search only honored .gitignore, exposing untracked files ignored via .git/info/exclude or global excludes and letting them crowd out visible pages.
    @mc
    Scenario: Workspace file listing and search honor local and global git ignore rules
      Given a repository ignores untracked files through ".git/info/exclude", "core.excludesFile", or the global git ignore file
      When a client lists files, searches filenames, or searches file contents
      Then those ignored untracked files are excluded and do not crowd out visible results when paging

    # Upstream #37927: an ignore rule's "?" hid names with a letter outside ASCII that git keeps.
    @mc @backlog @priority-low
    Scenario: An ignore rule's question mark hides only what git hides
      Given the project's ignore rules hold "?.txt"
      And the project has the links "a.txt" and "ø.txt"
      When a client searches filenames for ".txt"
      Then "ø.txt" is found, as git does not ignore it
      And "a.txt" is not

    # Upstream #38337: a file git ignores stayed hidden from search even where a .ignore file brought it back.
    @backlog @mc
    Scenario: Search finds a file git ignores that a .ignore file includes again
      Given ".gitignore" in "shop" ignores "notes/" and its ".ignore" includes the Markdown files under "notes/" again
      And "notes/daily" holds "standup.md" and "standup.txt"
      When a client searches the names and then the contents of the files in "shop" for "standup"
      Then "notes/daily/standup.md" is found
      And "notes/daily/standup.txt" is not

    # Whoever opens an ignored folder as a project wants its files: a folder of a home
    # folder kept in git with "*" in its .gitignore, say.
    @mc
    Scenario: A project in a folder its repository ignores still lists and searches its files
      Given a repository ignores the folder of a project in it, which has tracked and untracked files and a "node_modules"
      When a client lists files, searches filenames, or searches file contents
      Then the project's tracked and untracked files are all found, and none in "node_modules"

    # Upstream #35672: on POSIX hosts, workspace search rewrote literal backslashes in filenames to forward slashes, making such files unopenable.
    @mc
    Scenario: Workspace file listing and search preserve literal backslashes in POSIX filenames
      Given a repository on Linux or macOS contains a file or directory whose name includes a literal backslash
      When a client lists files, searches filenames, or searches file contents
      Then the returned path keeps the literal backslash instead of rewriting it to a forward slash

  Rule: Finding text across files

    Background:
      Given "src/cart.ts" contains the line "const Total = cartTotal(items)"

    @mc
    Scenario: Content search is case-insensitive by default
      When a client searches the contents of "shop" for "total"
      Then the line "const Total = cartTotal(items)" in "src/cart.ts" is returned
      And each match carries its line number and the character range of the match

    @mc
    Scenario Outline: Content search options narrow the matches
      When a client searches the contents of "shop" for "<query>" with <option>
      Then "src/cart.ts" <result>

      Examples:
        | query | option                  | result             |
        | total | matching case           | is not returned    |
        | Total | matching case           | is returned        |
        | cart  | matching whole words    | is not returned    |
        | T.tal | a regular expression    | is returned        |

    # Upstream #30569: an invalid regular expression fell back to a case-sensitive text search even
    # with Match case off.
    @mc
    Scenario: An invalid regular expression falls back to a plain text search and says why
      When a client searches the contents of "shop" for "cart(" as a regular expression
      Then matches for the text "cart(" are returned
      And the result explains why the regular expression was not used

    @mc
    Scenario: Literal content search works without ripgrep installed
      Given ripgrep is not installed on the environment
      When a client searches the contents of "shop" for "total"
      Then "src/cart.ts" is returned

    @mc
    Scenario: Regular expression content search without ripgrep says what it needs
      Given ripgrep is not installed on the environment
      When a client searches the contents of "shop" for "T.tal" as a regular expression
      Then the MC answers that regular expression search needs ripgrep

    # Upstream #29167: a match past a line's first 512 characters was dropped, and the result
    # still said it was complete.
    @mc
    Scenario Outline: A <kind> content search finds a match far along a long line
      Given "dist/app.min.js" in "shop" is one line with "checkout" after its first 600 characters
      When a client searches the contents of "shop" for "<query>" <how>
      Then "dist/app.min.js" is returned

      Examples:
        | kind               | query    | how                     |
        | plain              | checkout | as plain text           |
        | regular expression | check.ut | as a regular expression |

    @mc
    Scenario: Content search skips files larger than one megabyte
      Given "logs/huge.log" in "shop" is 5 MB and contains "total"
      When a client searches the contents of "shop" for "total"
      Then "logs/huge.log" is not returned

    # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.ts (CONTENT_SEARCH_TIME_BUDGET_MS)
    @mc @backlog
    Scenario: A content search that runs out of its short time budget returns what it has
      Given "shop" is so large that a content search cannot read every file in a quarter of a second
      When a client searches the contents of "shop" for "total"
      Then the matches found so far are returned
      And the result is marked as truncated

    # Upstream #23182: a rescan after a save or a turn that outlasted its wait threw away the
    # working index, and the rebuild that followed failed the search.
    @mc @backlog
    Scenario: A slow rescan keeps content search answering from the index it had
      Given a rescan of "shop" takes longer than the MC waits for it
      When a file in "shop" is saved and the rescan runs out of time
      And a client searches the contents of "shop" for "total"
      Then the search answers from the index "shop" had before the rescan
      And the rescan's results are used once it finishes

    # Upstream #33138: a first index that took over 15 seconds was thrown away and begun again, so content search never worked.
    @backlog @mc @shared
    Scenario: Content search works once a slow first index has finished
      Given the folder of "shop" is no Git checkout and its first index takes 50 seconds
      When the user searches the contents of "shop" for "total" while it is being built
      Then the user is told the index is not ready, not that nothing was found
      And the same index is carried through to its end, also when a file is saved meanwhile
      When the index has finished
      Then the search for "total" shows its matches without the user typing it again

    # Upstream #37138: a fresh clone on Windows could not be searched for minutes while a virus scanner slowed its first index.
    @backlog @mc
    Scenario: A Git project can be searched while its first index is being built
      Given "shop" is a fresh Git clone whose first index is still being built
      When a client searches the contents of "shop" for "total"
      Then the matches are returned before the index is ready, those in files not yet added to Git among them
      And files that an ".ignore" file of the project leaves out are not among them

    # Upstream #37451: the first file search after a folder of 200,000 files arrived froze the server for seconds.
    @backlog @mc @priority-low
    Scenario: A huge folder moved into a project does not hold up the MC while it is indexed
      Given no client has searched the files of "shop" since the MC started
      When a folder of 200,000 files is moved into "shop" and a client searches its files at once
      Then the MC keeps answering other clients within a second while the folder is indexed

    # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.ts (CONTENT_SEARCH_MAX_MATCHES_PER_FILE)
    @mc @priority-low
    Scenario: One file with a very large number of matches does not fill the whole result
      Given "logs/trace.log" in "shop" contains "total" on 1,000 lines
      And "src/cart.ts" contains "total" once
      When a client searches the contents of "shop" for "total" with a limit of 200
      Then no more than 100 matches come from "logs/trace.log"
      And "src/cart.ts" is returned

    # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.ts (isWholeWordRange, mapContentMatchRanges)
    @mc @priority-low
    Scenario Outline: Whole-word search treats punctuation and accented letters like a word processor
      Given "src/cart.ts" contains the line "<line>"
      When a client searches the contents of "shop" for "<query>" matching whole words
      Then the line <result>

      Examples:
        | line                | query | result          |
        | total, subtotal     | total | is returned     |
        | subtotal only       | total | is not returned |
        | (total)             | (total) | is returned   |
        | écran total écrans  | écran | is returned     |
        | écrans only         | écran | is not returned |

    # Upstream #39285: the search ran out of time on hits inside other words, such as "import", and
    # listed few or none of the files that hold the word itself.
    @backlog @mc
    Scenario: A whole-word search finds every file though most hits are inside other words
      Given 200 files in "shop" contain "import" and "export" thousands of times
      And four of them also contain "port" as a word of its own
      When a client searches the contents of "shop" for "port" matching whole words
      Then all four files are returned
      And the result is not marked as cut short

    # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.ts (mapContentMatchRanges: byte offsets to characters)
    @mc @priority-low
    Scenario: The match range counts characters even when the line has wide characters before it
      Given "src/cart.ts" contains the line "日本語 total"
      When a client searches the contents of "shop" for "total"
      Then the match range starts at character 4 of the line

    # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.ts (buildContentSearchQuery)
    @mc @priority-low
    Scenario: A regular expression search is case-insensitive unless the user asked to match case
      Given "src/cart.ts" contains the line "const Total = 1"
      When a client searches the contents of "shop" for "T.tal" as a regular expression
      Then the line is returned
      When a client searches the contents of "shop" for "t.tal" as a regular expression matching case
      Then the line is not returned

    @desktop
    Scenario: Content search groups matches by file and opens a match at its line
      When the user searches the project contents for "total"
      Then the matches are grouped under "src/cart.ts"
      When the user opens the match
      Then "src/cart.ts" opens at the matching line

    @desktop
    Scenario: The result count summarises matches and files
      When the user searches the project contents for "cart"
      Then the user sees how many results were found in how many files

    @backlog @desktop @priority-low
    Scenario: A long list of content matches is shown a part at a time
      Given the search for "item" has 450 matches
      When the user looks at the results
      Then the first 100 matches are shown
      When the user scrolls to the end of the shown matches
      Then the next matches are added below
      And the result count still says 450 results

    @backlog @desktop @priority-low
    Scenario: The keyboard can move past the matches shown so far
      Given the search for "item" has 450 matches and 100 are shown
      When the user moves down to the 101st match with the keyboard
      Then the 101st match is shown and highlighted

    @backlog @desktop @priority-low
    Scenario: Enter does not open a match from the previous search
      Given the user searched the project contents for "total" and sees its matches
      When the user changes the query to "cart" and presses Enter before its matches arrive
      Then no match is opened
      When the matches for "cart" arrive and the user presses Enter
      Then the highlighted match for "cart" opens at its line

    @desktop
    Scenario Outline: Content search explains empty and invalid states
      Given <situation>
      When the user searches the project contents
      Then the user is told "<message>"

      Examples:
        | situation                                  | message                                 |
        | the query is empty                         | Type to search across your project.     |
        | nothing matches "zzz"                      | No results found.                       |
        | the query is the regular expression "cart(" | Invalid regular expression              |
        | no project is open                         | Open a project to search its files.     |

    @desktop
    Scenario: The search is cleared when the user switches project
      Given the user searched the project contents of "shop" for "total"
      When the user switches to the project "docs"
      Then the content search is empty

    @tui
    Scenario: The terminal client searches project contents
      When the user searches the project contents for "total"
      Then "src/cart.ts" is listed with its matching line

    # Upstream #30448: the Enter confirming an IME candidate opened the highlighted result.
    @backlog @desktop @priority-low
    Scenario: Keys of an IME composition stay in the content search
      Given the content search lists matches
      When the user confirms an IME candidate with Enter and browses candidates with the arrow keys
      Then no result opens and the highlighted match stays put

    # Upstream #30467: an Escape ending an IME composition sent the search back to the command palette.
    @backlog @desktop @priority-low
    Scenario Outline: An Escape that ends an IME composition leaves the <search> open
      Given the user is composing text with an IME in the <search>
      When the user presses Escape to end the composition
      Then the <search> is still open

      Examples:
        | search         |
        | file picker    |
        | content search |
    # Upstream #35020: pasting more than 256 characters into content search sent an invalid RPC
    # and displayed a raw schema error instead of an inline limit message.
    @backlog @desktop @priority-low
    Scenario: Content search over 256 characters tells the user the limit without sending a request
      When the user enters a content search query longer than 256 characters
      Then the search panel shows "Search is limited to 256 characters."
      And no content search request is sent to the MC
    # Upstream #35059: reading a changed file synchronously in the search watcher froze the
    # server when a file stalled; watcher reads are now async with bounded concurrency and drop
    # stale results if a newer change lands before a slow read finishes.
    # Upstream #35460: after #35291 reverted #35059's worker threads, file index refreshes and
    # scan progress polls run off the main thread with shared in-flight scans and safe destroy.
    @mc
    Scenario: A slow file read in the search watcher does not stall other requests
      Given a changed file in "shop" hangs while being read
      When the search watcher refreshes that file and a client sends another request to the MC
      Then the MC answers the other request without waiting for the stalled read
      And a later save of that file replaces the stalled read's index entry

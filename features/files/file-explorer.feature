# Sources:
#   https://github.com/pingdotgg/t3code/pull/39470
#   https://github.com/pingdotgg/t3code/pull/36590
#   https://github.com/pingdotgg/t3code/pull/29996
#   https://github.com/pingdotgg/t3code/pull/34346
#   https://github.com/pingdotgg/t3code/pull/21258
#   https://github.com/pingdotgg/t3code/pull/17132
#   https://github.com/pingdotgg/t3code/pull/17378
#   https://github.com/pingdotgg/t3code/pull/11500
#   https://github.com/pingdotgg/t3code/pull/26579
#   apps/server-ex/lib/hal_c2/workspace.ex (index, list_entries)
#   apps/web/src/components/files/FileBrowserPanel.tsx
#   apps/web/src/components/files/useDirectoryEntries.ts
#   apps/web/src/components/files/fileTreeDragMention.ts
#   apps/web/src/fileContextMenu.ts
#   apps/tui/src/components/FilesView.tsx
#   apps/server/src/workspace/WorkspaceEntries.ts, WorkspaceSearchIndex.ts (listing limits, ignored files, scan timeout)
#   apps/server/src/workspace/WorkspaceEntries.test.ts (tracked paths under an ignore rule, .convex)
#   apps/tui/src/components/ChatView.tsx (Browse files)
#   apps/tui/src/fileTree.ts
#   apps/mobile/src/features/files/FileTreeBrowser.tsx
#   apps/mobile/src/features/files/useFileTreeEntries.ts
#   packages/contracts/src/filesystem.ts (ProjectListEntriesInput, ProjectEntry)
#   packages/contracts/src/rpc.ts (projects.listEntries)
#   apps/desktop-qt/src/native/WorkspaceFiles.cpp, FileTreeModel.cpp
#   packages/qml/HalC2/Bricks/FilesPanel.qml
#   apps/desktop-qt/tests/native/features/PanelSteps.cpp
#   https://github.com/pingdotgg/t3code/pull/21920
#   https://github.com/pingdotgg/t3code/pull/23398
#   https://github.com/pingdotgg/t3code/pull/28521
#   https://github.com/pingdotgg/t3code/pull/29650
#   https://github.com/pingdotgg/t3code/pull/35067

Feature: Exploring project files
  The user can walk a project's files from any client without leaving the thread.

  Background:
    Given a connected environment with the project "shop"
    And "shop" holds "src/app.ts", "src/lib/cart.ts", "README.md" and an ignored "node_modules" folder

  @mc
  Scenario: Listing a folder returns its immediate children including ignored ones
    When a client lists the folder "" of "shop"
    Then "src", "README.md" and "node_modules" are returned
    And "node_modules" is marked as ignored

  @mc
  Scenario: Listing a folder never shows git's own folder
    When a client lists the top folder of "shop"
    Then ".git" is not returned

  @mc
  Scenario: Asking to list git's own folder is refused
    When a client lists the folder ".git" of "shop"
    Then the MC answers with a folder listing failure

  @mc
  Scenario: Listing the whole project walks its tracked and untracked files
    Given "shop" is a git repository with an untracked "draft.md"
    When a client lists every entry of "shop"
    Then "src/lib/cart.ts" and "draft.md" are returned
    And nothing under "node_modules" is returned

  @mc
  Scenario: Listing a folder that is not a repository skips build and dependency folders
    Given "shop" is not a git repository and holds "dist/app.js" and "_build/x.beam"
    When a client lists every entry of "shop"
    Then nothing under "dist" or "_build" is returned

  # Legacy: apps/server/src/workspace/WorkspaceEntries.test.ts (excludes tracked paths that match ignore rules)
  @mc
  Scenario: A tracked file that an ignore rule now covers is not listed
    Given "shop" is a git repository that tracks ".convex/local-storage/data.json" and "src/keep.ts"
    And ".gitignore" now ignores ".convex/"
    When a client lists every entry of "shop"
    Then "src/keep.ts" is returned
    And nothing under ".convex" is returned

  # Legacy: apps/server/src/workspace/WorkspaceEntries.test.ts (excludes .convex in non-git workspaces)
  @mc
  Scenario: A local Convex data folder is not listed even without a repository
    Given "shop" is not a git repository and holds ".convex/local-storage/data.json" and "src/keep.ts"
    When a client lists every entry of "shop"
    Then "src/keep.ts" is returned
    And nothing under ".convex" is returned

  @mc
  Scenario: A very large project lists a capped set and says so
    Given "shop" holds more than 25,000 files
    When a client lists every entry of "shop"
    Then 25,000 entries are returned
    And the result is marked as truncated

  # Legacy: apps/server/src/workspace/WorkspaceEntries.ts (list: directory must be inside the workspace)
  @mc @priority-high
  Scenario: A folder that is really a link to somewhere outside the project is not listed
    Given "shop" holds a link "outside" to a folder elsewhere on the machine
    When a client lists the folder "outside" of "shop"
    Then the MC answers with a folder listing failure
    And nothing from the linked folder is returned

  # Legacy: apps/server/src/workspace/WorkspaceEntries.ts (list: only files and folders)
  # Upstream #21920: links inside the project are now listed as what they point to.
  @mc @priority-high
  Scenario: Special files are not listed as entries
    Given "shop" holds a named pipe next to "README.md"
    When a client lists the folder "" of "shop"
    Then "README.md" is returned
    And the named pipe is not

  # Upstream #21920: the Files tree never showed links to files or folders in the project.
  @mc
  Scenario: A link to a file or folder in the project is listed as what it points to
    Given "shop" holds "link.txt", a link to "real.txt", and "linkdir", a link to the folder "realdir"
    When a client lists the folder "" of "shop"
    Then "link.txt" is returned as a file
    And "linkdir" is returned as a folder

  # Upstream #21920: links the MC would refuse to open, or that loop, stay out of the tree.
  @mc
  Scenario Outline: A link that cannot be followed safely is not listed
    Given "shop" holds a link "<link>" that <points>
    When a client lists the folder "" of "shop"
    Then "<link>" is not returned

    Examples:
      | link    | points                                      |
      | gone    | points to nothing                           |
      | outside | points to a folder elsewhere on the machine |
      | git     | points into ".git"                          |
      | self    | points to the folder it is in               |
      | up      | points to the folder above it               |

  # Legacy: apps/server/src/workspace/WorkspaceEntries.ts (list: check-ignore in batches, optional)
  @mc @backlog @priority-low
  Scenario: A folder of thousands of entries still reports which are ignored
    Given a folder of "shop" holds 5,000 entries and 2,500 of them are ignored
    When a client lists that folder
    Then every entry is returned and the 2,500 are marked as ignored

  # Legacy: apps/server/src/workspace/WorkspaceEntries.ts (list: ignore classification is optional)
  @mc
  Scenario: A folder is listed even when git cannot say what is ignored
    Given "shop" is not a git repository or git is not installed
    When a client lists the folder "" of "shop"
    Then its entries are returned with none marked as ignored

  # Upstream #29650: git refuses paths inside a submodule from the outer repository, so nothing
  # inside a submodule was marked ignored and Expand all walked into its "node_modules".
  @mc
  Scenario: Folders a submodule ignores are marked as ignored
    Given "shop" has the submodule "vendor/ui", which ignores its "node_modules" folder
    When a client lists the folder "vendor/ui" of "shop"
    Then "vendor/ui/node_modules" is marked as ignored
    And a plain clone inside "shop" is still judged by the ignore rules of "shop"

  # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.ts (withDirectoryAncestors)
  @mc
  Scenario: A listing includes the folders that hold the files it returns
    Given "shop" holds "src/lib/deep/cart.ts"
    When a client lists every entry of "shop"
    Then "src", "src/lib" and "src/lib/deep" are returned as folders

  # Legacy: apps/server/src/workspace/WorkspaceSearchIndex.ts (scan timeout), WorkspaceEntries.ts
  # Upstream gives up after the 15 seconds; the MC gives a big or slow disk 60 (`@scan_ms`).
  @mc
  Scenario: A project too slow to scan answers with an error instead of waiting
    Given scanning the files of "shop" does not finish within 15 seconds
    When a client lists every entry of "shop"
    Then the MC answers that the project's files did not finish scanning in time

  @mc
  Scenario: A written file shows up in the next listing
    When a client writes "src/new.ts" in "shop"
    And a client lists every entry of "shop"
    Then "src/new.ts" is returned

  @tui
  Scenario: The terminal client browses the project's files as a tree
    When the user browses files
    Then folders are listed before files
    And each folder can be expanded and collapsed

  @tui
  Scenario: Closing the file browser returns to the conversation
    Given the user is browsing files
    When the user closes the file browser
    Then the conversation is shown again

  @tui
  Scenario: A project the terminal client cannot list says so
    Given the environment cannot list "shop"
    When the user browses files
    Then the user is told the files could not be listed

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Expanding a folder loads its children on demand
    When the user expands "src"
    Then "app.ts" and "lib" are shown under "src"

  # Upstream #17378: expanding a folder shows a row spinner instead of a banner
  @backlog @desktop
  Scenario: A folder loading its children for the first time shows it on its own row
    Given listing "src" takes a while
    When the user expands "src"
    Then the row "src" shows that it is loading
    And the rows of the tree do not move until the children arrive
    When the user refreshes the tree after "src" has loaded
    Then "src" keeps showing its children while they are listed again

  @desktop
  Scenario: Expanding and collapsing every folder at once
    When the user expands every folder
    Then "cart.ts" is visible
    When the user collapses every folder
    Then only the top level is visible

  # Upstream #21258: Expand all skips ignored folders; Collapse all still closes them.
  @backlog @desktop
  Scenario: Expanding every folder leaves ignored folders closed
    Given the project has an ignored "node_modules" folder
    When the user expands every folder
    Then "node_modules" stays closed
    And "cart.ts" is visible

  @desktop
  Scenario: Filtering the tree can hide entries that do not match
    When the user filters the tree by "cart" and hides non-matches
    Then only "src/lib/cart.ts" and its folders are shown
    When the user stops filtering
    Then the full tree is shown again

  # Upstream #17132: a filter that hides non-matches and matches nothing says "No matching
  # files." instead of showing the unfiltered tree.
  @backlog @desktop
  Scenario: A tree filter that matches nothing says so
    When the user filters the tree by ".env.local" and hides non-matches
    Then the tree says "No matching files."
    And no other files are shown
    When the user clears the filter
    Then the full tree is shown again

  @desktop
  Scenario: The tree follows the file open in the viewer
    When the user opens "src/lib/cart.ts" from a message
    Then the tree reveals and selects "src/lib/cart.ts"

  # Upstream #39470: folders that loaded above the revealed one pushed it out of view.
  @backlog @desktop
  Scenario: A folder opened from a message stays in view while the tree is still loading
    Given the folders the user had expanded last time are still loading
    When the user opens the folder "src/lib" from a message
    Then "src/lib" is selected and in view, also once the folders above it have loaded
    But once the user scrolls the tree, loading folders no longer move it

  @desktop
  Scenario: The tree refreshes when the agent changes files
    When the agent creates "src/checkout.ts"
    Then "src/checkout.ts" appears in the tree

  @desktop
  Scenario: A file can be sent to the composer as a mention
    When the user adds "src/app.ts" to the chat
    Then the composer mentions "src/app.ts"

  @desktop
  Scenario: Adding a file to the chat without an open chat is refused
    Given no chat is open for "shop"
    When the user adds "src/app.ts" to the chat
    Then the user is told to open a chat for this project and try again

  @backlog @desktop
  Scenario: Adding a file to a chat that cannot take input says so
    Given the chat for "shop" is open but not ready to accept input
    When the user adds "src/app.ts" to the chat
    Then the user is told the chat is not ready to accept input right now

  @backlog @desktop @priority-low
  Scenario Outline: Copying a mention reports how it went
    Given the clipboard <state>
    When the user copies a mention of "src/app.ts"
    Then the user is told <result>

    Examples:
      | state             | result                                              |
      | accepts the text  | the mention was copied, with the path               |
      | refuses the text  | the mention could not be copied, with the reason    |

  @backlog @desktop
  Scenario: The tree and the open file can be refreshed by hand
    Given the tree and the open file were changed on disk outside HAL-C2
    When the user refreshes the files
    Then the tree lists the change
    And the open file shows its new contents
    And an active filter is applied to the new listing

  # Upstream #28521: clicking a file in the tree moved keyboard focus to the row that last had it
  # in that file's tab, so the selection and the focus sat on different rows.
  @backlog @desktop
  Scenario: Clicking a file in the tree keeps the keyboard on that row
    Given the user had focused "src/lib/tax.ts" in the tree and then opened another file
    When the user clicks "src/lib/cart.ts" in the tree
    Then "src/lib/cart.ts" opens and is the focused and selected row
    And the arrow keys move from "src/lib/cart.ts"

  @backlog @desktop @priority-low
  Scenario: Choosing a file in the tree does not clear the user's filter
    Given the user filtered the tree by "cart"
    When the user opens "src/lib/cart.ts" from the filtered tree
    Then the file opens and the filter stays as typed
    But opening the same file from a message clears the filter and reveals it

  # Upstream #26579: Copy mention and Add to chat in a file's menu did nothing when clicked with the pointer.
  @desktop
  Scenario Outline: File actions available from a file entry
    When the user chooses to <action> "src/app.ts"
    Then <outcome>

    Examples:
      | action                     | outcome                                          |
      | open                       | the file opens in the viewer                     |
      | reveal in its folder       | the system file manager shows the file           |
      | open with the editor       | the file opens in the user's editor              |
      | copy a mention of          | a mention of "src/app.ts" is on the clipboard    |

  @desktop @mobile @backlog-mobile
  Scenario: A folder that fails to load can be retried
    Given listing "src" fails once
    When the user expands "src"
    Then the user is told the folder could not be loaded
    When the user retries
    Then "app.ts" is shown under "src"

  @desktop
  Scenario: A project the desktop cannot list can be retried
    Given the environment cannot list "shop"
    When the user opens the Files tab
    Then the user is told the files could not be listed
    When the environment can list "shop" again
    And the user retries
    Then the top of "shop" is shown

  # Upstream #11500: a timed-out workspace index returns what was found so far
  @backlog @mc @shared @priority-low
  Scenario: A workspace too large to index in time lists what was found so far
    Given the project's folder is too large to scan within the initial scan budget
    When the user opens the file explorer or searches for a file
    Then the entries found so far are listed
    And the results are marked as incomplete until the scan finishes
    And the list completes by itself once the scan finishes

  # Upstream #11500: a timed-out workspace index returns what was found so far
  @backlog @mc
  Scenario: Searching file contents has no partial answer when the scan times out
    Given the project's folder is too large to scan within the initial scan budget
    When the user searches file contents
    Then the search fails with a timeout instead of showing partial content results

  # Upstream #23398: on Linux and macOS a backslash in a folder's name was read as a separator,
  # so the folder opened empty or failed to list.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A folder with a backslash in its name lists its files on Linux and macOS
    Given "shop" on a Linux or macOS environment has the folder "<folder>" holding "q3-notes.md"
    When the user expands "<folder>" in the file explorer
    Then "q3-notes.md" is listed inside "<folder>"

    Examples:
      | folder       |
      | exports\2026 |
      | ..\archive   |

  # Upstream #34346: Ctrl+F in the files panel did nothing, and opening the panel left the
  # keyboard on the button that opened it.
  @backlog @desktop
  Scenario: Ctrl+F in the files panel searches the files
    Given the user opened the files panel
    When the user presses Ctrl+F
    Then the keyboard is in the panel's file search
  # Upstream #35067: restoring hundreds of saved expanded folders recursively could overflow or
  # lose expanded state on remount.
  @backlog @desktop @priority-low
  Scenario: Files tree restores many saved expanded folders cleanly on remount
    Given a project has many expanded folders saved in the Files tree
    When the Files tree remounts
    Then every saved expanded folder is restored without overflowing or losing state

  # Upstream #36590: recreated folders no longer show deleted files.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A recreated folder shows only its new contents
    Given the user viewed a folder that was deleted and recreated under the same name
    When an old listing arrives after the replacement appears
    Then opening the folder shows only the replacement's files

  # Upstream #29996: opening or refreshing a folder with tens of thousands of siblings froze the
  # Files panel because incremental sorted insertions shifted existing siblings on each entry.
  @backlog @desktop @priority-low
  Scenario: Opening or refreshing a very large folder stays responsive in the Files panel
    Given a project folder contains tens of thousands of sibling entries
    And the user has expanded folders, a selected file or an active file search
    When the user opens or refreshes that large folder in the Files panel
    Then the tree reconciles in a batch rebuild without freezing the panel
    And expanded folders, the selected file and active search are preserved

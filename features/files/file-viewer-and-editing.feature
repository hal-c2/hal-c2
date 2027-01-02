# Sources:
#   https://github.com/pingdotgg/t3code/pull/39105
#   https://github.com/pingdotgg/t3code/pull/39057
#   https://github.com/pingdotgg/t3code/pull/39846
#   https://github.com/pingdotgg/t3code/pull/39815
#   https://github.com/pingdotgg/t3code/pull/39681
#   https://github.com/pingdotgg/t3code/pull/39643
#   https://github.com/pingdotgg/t3code/pull/39574
#   https://github.com/pingdotgg/t3code/pull/39616
#   https://github.com/pingdotgg/t3code/pull/37072
#   https://github.com/pingdotgg/t3code/pull/38510
#   https://github.com/pingdotgg/t3code/pull/36624
#   https://github.com/pingdotgg/t3code/pull/37950
#   https://github.com/pingdotgg/t3code/pull/37676
#   https://github.com/pingdotgg/t3code/pull/37674
#   https://github.com/pingdotgg/t3code/pull/37361
#   https://github.com/pingdotgg/t3code/pull/38749
#   https://github.com/pingdotgg/t3code/pull/29409
#   https://github.com/pingdotgg/t3code/pull/36703
#   https://github.com/pingdotgg/t3code/pull/36685
#   https://github.com/pingdotgg/t3code/pull/36689
#   https://github.com/pingdotgg/t3code/pull/36664
#   https://github.com/pingdotgg/t3code/pull/36613
#   https://github.com/pingdotgg/t3code/pull/36595
#   https://github.com/pingdotgg/t3code/pull/36602
#   https://github.com/pingdotgg/t3code/pull/31929
#   https://github.com/pingdotgg/t3code/pull/33125
#   https://github.com/pingdotgg/t3code/pull/34329
#   https://github.com/pingdotgg/t3code/pull/35122
#   https://github.com/pingdotgg/t3code/pull/36738
#   https://github.com/pingdotgg/t3code/pull/36767
#   https://github.com/pingdotgg/t3code/pull/29802
#   https://github.com/pingdotgg/t3code/pull/33294
#   https://github.com/pingdotgg/t3code/pull/33461
#   https://github.com/pingdotgg/t3code/pull/27353
#   https://github.com/pingdotgg/t3code/pull/34360
#   https://github.com/pingdotgg/t3code/pull/34578
#   https://github.com/pingdotgg/t3code/pull/34480
#   https://github.com/pingdotgg/t3code/pull/22339
#   https://github.com/pingdotgg/t3code/pull/27497
#   https://github.com/pingdotgg/t3code/pull/22412
#   https://github.com/pingdotgg/t3code/pull/21839
#   https://github.com/pingdotgg/t3code/pull/25737
#   https://github.com/pingdotgg/t3code/pull/25228
#   https://github.com/pingdotgg/t3code/pull/23416
#   https://github.com/pingdotgg/t3code/pull/24255
#   https://github.com/pingdotgg/t3code/pull/25768
#   https://github.com/pingdotgg/t3code/pull/20950
#   https://github.com/pingdotgg/t3code/pull/24627
#   https://github.com/pingdotgg/t3code/pull/23106
#   https://github.com/pingdotgg/t3code/pull/18092
#   https://github.com/pingdotgg/t3code/pull/22853
#   https://github.com/pingdotgg/t3code/pull/22188
#   https://github.com/pingdotgg/t3code/pull/19526
#   https://github.com/pingdotgg/t3code/pull/19898
#   https://github.com/pingdotgg/t3code/pull/18819
#   https://github.com/pingdotgg/t3code/pull/14044
#   https://github.com/pingdotgg/t3code/pull/18647
#   https://github.com/pingdotgg/t3code/pull/16955
#   https://github.com/pingdotgg/t3code/pull/20449
#   https://github.com/pingdotgg/t3code/pull/19078
#   https://github.com/pingdotgg/t3code/pull/17361
#   https://github.com/pingdotgg/t3code/pull/17555
#   https://github.com/pingdotgg/t3code/pull/16950
#   https://github.com/pingdotgg/t3code/pull/17352
#   https://github.com/pingdotgg/t3code/pull/17271
#   https://github.com/pingdotgg/t3code/pull/15045
#   https://github.com/pingdotgg/t3code/pull/15628
#   https://github.com/pingdotgg/t3code/pull/11425
#   apps/server-ex/lib/hal_c2/workspace.ex (read_file, write_file, path checks)
#   apps/server-ex/lib/hal_c2/rpc.ex (required_scope/2: a write by full path needs terminal:operate)
#   apps/server-ex/lib/hal_c2/attachments.ex (assets.createUrl: the signed address a media file previews from)
#   apps/server/src/workspace/WorkspaceFileSystem.ts, WorkspacePaths.ts (read limits, binary guard, path checks)
#   apps/server-ex/lib/hal_c2/editors.ex (shell.openInEditor)
#   apps/server-ex/lib/hal_c2/environment/machine.ex (platform.machineId: the machine an MC runs on)
#   apps/desktop-qt/src/native/ThisMachine.cpp, WorkspaceController.cpp (localPathFor, openHere: editors and the file manager start only on this machine)
#   apps/tui/src/thisMachine.ts, apps/tui/src/host/filesState.ts (the same for the terminal client)
#   apps/web/src/components/files/FilePreviewPanel.tsx
#   apps/desktop-qt/src/native/CodeReader.cpp, WorkspaceFiles.cpp (TextLinesModel: a file's lines coloured by its language, off the GUI thread)
#   native/syntax (syntect with bat's syntaxes: the language a file's name picks; the Pierre light and dark themes)
#   apps/web/src/components/chat/ThreadDetailsPanel.tsx, OpenInPicker.tsx, OpenInPicker.logic.ts (open the workspace)
#   apps/web/src/remoteOpen.ts (SSH deep links for a remote environment; remoteOpenTargets not sent by the MC)
#   apps/desktop/src/ipc/methods/window.ts (probeRemoteEditors: which local editors can work over SSH)
#   apps/web/src/components/files/FileBreadcrumbs.tsx
#   apps/web/src/components/files/useFileSaveCoordinator.ts, projectFilesQueryState.ts (follow the agent's changes)
#   apps/web/src/components/files/FilePreviewPanel.tsx (explorer visibility, rendered preference, open in preview browser)
#   apps/web/src/fileContextMenu.ts, apps/web/src/editorPreferences.ts, apps/web/src/editorLabels.ts
#   apps/web/src/components/files/fileSaveCoordinator.ts
#   apps/web/src/components/files/fileEditorDismissal.ts
#   https://mermaid.js.org/intro/syntax-reference.html (Mermaid in Markdown files and .mmd files)
#   https://github.com/hal-c2/hal-c2/issues/843 (Mermaid)
#   apps/web/src/components/files/filePreviewMode.ts
#   apps/web/src/components/files/filePath.ts
#   apps/web/src/components/files/fileContentRevision.ts
#   apps/web/src/components/files/AttachmentFilePreview.tsx (attachments shown like files: Draft origin, remove, download)
#   apps/web/src/components/chat/ExpandedImageDialog.tsx, ExpandedImagePreview.tsx (images from the conversation)
#   apps/web/src/components/chat/ZoomableImage.tsx (zoom limits, keyboard zoom, dragging, arrow keys)
#   apps/web/src/components/chat/ChatComposer.tsx (opening a draft attachment)
#   packages/shared/src/filePreview.ts (preview kinds: image, pdf, markdown, html, text, media)
#   packages/shared/src/delimitedPreview.ts (table preview limits, quoting, delimiter by type or name)
#   packages/qml/HalC2/Bricks/Composer.qml (draft attachments listed, not opened)
#   apps/desktop-qt/src/native/WorkspaceFiles.cpp, qml/HalC2/Bricks/FilesPanel.qml (media previewed from the address the thread's MC signs)
#   apps/tui/src/components/FilesView.tsx
#   apps/tui/src/features.backlog.test.ts (workspace-file-actions)
#   apps/mobile/src/features/files/ThreadFilesRouteScreen.tsx
#   apps/mobile/src/features/files/SourceFileSurface.tsx
#   apps/mobile/src/features/files/WorkspaceFilePreviewError.tsx
#   packages/contracts/src/filesystem.ts (ProjectReadFileInput, ProjectWriteFileInput, ProjectFileError)
#   packages/client-runtime/src/state/projectCommands.ts (optimisticFile)
#   packages/contracts/src/rpc.ts (projects.readFile, projects.writeFile, shell.openInEditor, assets.createUrl)
#   apps/desktop-qt/src/native/WorkspaceFiles.cpp (openFile, truncatedNotice, revealLine, wrap)
#   apps/desktop-qt/src/native/WorkspaceController.cpp, FileActionsController.cpp, TerminalController.cpp (editor and reveal on the environment)
#   apps/server-ex/lib/hal_c2/attachments.ex (assets.createUrl: workspace-file, media-file)
#   packages/qml/HalC2/Bricks/FilesPanel.qml
#   apps/desktop-qt/tests/native/features/PanelSteps.cpp
#   apps/desktop-qt/src/native/FileActionsController.cpp (files.copyContents, the palette's "Copy file contents")
#   apps/tui/src/host/filesState.ts, apps/tui/src/keymap.ts (files.viewer.copy, "c" in the viewer)
#   apps/tui/src/host/features/editor.ts (a file larger than 1 MB opens read-only in $EDITOR too)
#   apps/tui/features/support/steps/files.steps.ts, files-viewer.steps.ts
#   apps/desktop-qt/tests/native/features/FilesViewerSteps.cpp
#   https://github.com/pingdotgg/t3code/pull/10311
#   https://github.com/pingdotgg/t3code/pull/21362
#   https://github.com/pingdotgg/t3code/pull/21466
#   https://github.com/pingdotgg/t3code/pull/21467
#   https://github.com/pingdotgg/t3code/pull/21469
#   https://github.com/pingdotgg/t3code/pull/25804
#   https://github.com/pingdotgg/t3code/pull/25702
#   https://github.com/pingdotgg/t3code/pull/25555
#   https://github.com/pingdotgg/t3code/pull/14989
#   https://github.com/pingdotgg/t3code/pull/25496
#   https://github.com/pingdotgg/t3code/pull/26432
#   https://github.com/pingdotgg/t3code/pull/23732
#   https://github.com/pingdotgg/t3code/pull/30601
#   https://github.com/pingdotgg/t3code/pull/30706
#   https://github.com/pingdotgg/t3code/pull/29360
#   https://github.com/pingdotgg/t3code/pull/30812
#   https://github.com/pingdotgg/t3code/pull/33479
#   https://github.com/pingdotgg/t3code/pull/21661 (covered: a file opens in the user's editor when the thread runs on this computer)
#   https://github.com/pingdotgg/t3code/pull/31868
#   https://github.com/pingdotgg/t3code/pull/29051
#   https://github.com/pingdotgg/t3code/pull/34331
#   https://github.com/pingdotgg/t3code/pull/32040
#   https://github.com/pingdotgg/t3code/pull/34530
#   https://github.com/pingdotgg/t3code/pull/30738
#   https://github.com/pingdotgg/t3code/pull/27557
#   https://github.com/pingdotgg/t3code/pull/34724
#   https://github.com/pingdotgg/t3code/pull/34722
#   https://github.com/pingdotgg/t3code/pull/34992
#   https://github.com/pingdotgg/t3code/pull/35144
#   https://github.com/pingdotgg/t3code/pull/35448
#   https://github.com/pingdotgg/t3code/pull/35539
#   https://github.com/pingdotgg/t3code/pull/32693
#   https://github.com/pingdotgg/t3code/pull/35548
#   https://github.com/pingdotgg/t3code/pull/33903
#   https://github.com/pingdotgg/t3code/pull/33956
#   https://github.com/pingdotgg/t3code/pull/29314
#   https://github.com/pingdotgg/t3code/pull/35666
#   https://github.com/pingdotgg/t3code/pull/36466
#   https://github.com/pingdotgg/t3code/pull/34569
#   https://github.com/pingdotgg/t3code/pull/36545
#   https://github.com/pingdotgg/t3code/pull/36552

Feature: Viewing and editing files
  The user can read any text file in a project, preview media, and make small edits that
  save themselves. A path in the project never escapes it; a file the agent left elsewhere
  on its machine is opened, and edited, by its full path.

  Background:
    Given a connected environment with the project "shop"
    And "shop" holds the text file "src/app.ts"

  # Upstream #36602: preserve saved notebook traceback frame boundaries.
  @backlog @desktop @mobile @priority-low
  Scenario: Notebook tracebacks keep separate frames
    When the user previews a saved notebook error whose frames lack trailing newlines
    Then each frame starts on its own line without extra blank lines between terminated frames

  # Upstream #36595: preserve literal entities in EPUB CDATA.
  @backlog @desktop @mobile @priority-low
  Scenario: EPUB examples preserve literal entities
    When the user previews an EPUB that shows "&amp;" inside CDATA
    Then the example reads "&amp;" exactly as written

  # Upstream #36624: a literal "<!DOCTYPE html>" in a listing was erased, and a literal "<!ENTITY"
  # made the whole book unreadable.
  @backlog @desktop @mobile @priority-low
  Scenario: EPUB examples of document declarations are shown as written
    When the user previews an EPUB whose code listings show "<!DOCTYPE html>" and "<!ENTITY name 'x'>"
    Then both listings read exactly as written
    And a book that declares entities of its own is still refused

  # Upstream #36613: open colon-number project folders correctly in VS Code.
  @mc @desktop @backlog-desktop @priority-low
  Scenario: VS Code opens a folder whose name ends in a colon and digits
    When the user opens the existing project folder "build:2026" in VS Code
    Then a new window opens the entire folder "build:2026"

  # Upstream #36664: saved files show external edits after a failed reload.
  @backlog @desktop @mobile @priority-high
  Scenario: A failed reload after saving does not hide later changes
    Given a file was saved but reloading it failed
    When another editor changes the file and the next reload succeeds
    Then the external changes appear unless the user has newer unsaved edits

  # Upstream #36689: show repeated table rows and cells in ODT previews.
  @backlog @desktop @mobile @priority-low
  Scenario: ODT tables show repeated rows and cells
    When the user previews an ODT table with repeated rows and cells
    Then the table reads as if each row and cell had been written out

  # Upstream #36685: ODS time cells without display text show their value.
  @backlog @desktop @mobile @priority-low
  Scenario: ODS time cells display their stored value
    When the user previews a sheet containing only time cells without display text
    Then the sheet shows the stored times

  # Upstream #36703: notebook previews strip ANSI colors from saved tracebacks.
  @backlog @desktop @mobile @priority-low
  Scenario: Notebook errors omit terminal colour codes
    When the user previews a saved IPython traceback with ANSI colours
    Then the error text is readable without the escape sequences

  # Upstream #39643: only errors were cleaned; a command's coloured output still showed the codes.
  @backlog @desktop @mobile @priority-low
  Scenario: A notebook's printed output omits terminal colour codes
    When the user previews a saved notebook whose cell printed coloured test results
    Then the results are readable without the escape sequences
    And a code split over two saved pieces of the output is left out too

  Rule: Reading

    # Upstream #29409: reopened files show host edits instead of the first read.
    @mc @shared @backlog-desktop @backlog-mobile @priority-high
    Scenario: A reopened file reflects host edits
      Given the user closed a file and an agent edited it on the host
      When the user reopens the file
      Then the viewer shows the new text

    # Upstream #34329: show TAR hard links in archive previews.
    @backlog @desktop @mobile @priority-low
    Scenario: A broken TAR hard link explains why it cannot be previewed
      When the user previews a TAR hard link whose target is missing
      Then the preview reports the missing target

    # Upstream #34329: show TAR hard links in archive previews.
    @backlog @desktop @mobile @priority-low
    Scenario: A TAR hard link previews the earlier file it names
      Given "alias.txt" in a TAR archive links to an earlier "original.txt"
      When the user previews "alias.txt"
      Then it has the same contents and size as "original.txt"

    @mc
    Scenario: Reading a text file returns its contents
      When a client reads "src/app.ts" from "shop"
      Then the file's contents are returned
      And the result is not marked as truncated

    @mc
    Scenario: A file larger than one megabyte is returned in part
      Given "logs/big.log" in "shop" is 3 MB
      When a client reads "logs/big.log" from "shop"
      Then the first megabyte is returned
      And the result is marked as truncated

    # Upstream #14989: on network and FUSE filesystems a read can return less than asked; the
    # server returned that prefix as the whole file, and saving an edit cut the rest of it off.
    @mc @priority-high
    Scenario: A file the filesystem hands over in pieces is read whole
      Given "src/app.ts" in "shop" is on a filesystem that returns it a few bytes at a time
      When a client reads "src/app.ts" from "shop"
      Then all of the file's contents are returned
      And the result is not marked as truncated

    # Upstream #24255: a preview cut at the 1 MiB limit inside a multibyte character ended in a
    # replacement character; the cut now falls before the split character.
    @mc
    Scenario: A file cut at the size limit does not end in a broken character
      Given "notes/long.md" in "shop" is 3 MB of text with a multibyte character across the one-megabyte mark
      When a client reads "notes/long.md" from "shop"
      Then the returned text ends before that character
      And it does not end in a replacement character

    @mc
    Scenario Outline: Files that cannot be shown as text are refused
      When a client reads "<path>" from "shop" as text
      Then the MC answers that "<path>" <reason>

      Examples:
        | path           | reason              |
        | assets/logo.db | is not a text file  |
        | src            | is not a file       |

    @mc
    Scenario: A binary file can be read as base64
      Given "assets/logo.png" is an image in "shop"
      When a client reads "assets/logo.png" from "shop" as base64
      Then the image bytes are returned

    # Legacy: apps/server/src/workspace/WorkspaceFileSystem.ts (readFile: base64 limited to images and the image size cap)
    @mc
    Scenario Outline: A file can be read as base64 only when it is an image within the size limit
      Given "<path>" in "shop" is <file>
      When a client reads "<path>" from "shop" as base64
      Then <result>

      Examples:
        | path             | file                     | result                                                              |
        | assets/logo.png  | an image of 2 MB         | the image bytes are returned                                        |
        | assets/huge.png  | an image of 30 MB        | only its size is returned, with no bytes, and it is marked truncated |
        | data/export.zip  | an archive               | the MC answers that the file is binary and cannot be read as text    |

    # Legacy: apps/server/src/workspace/WorkspaceFileSystem.test.ts (rejects an image-named symlink to a non-image target)
    @mc
    Scenario: A link named like an image does not make another file readable as an image
      Given "shop" holds "preview.png" as a link to the binary file "database.sqlite"
      When a client reads "preview.png" from "shop" as base64
      Then the MC answers that the file is binary and cannot be read as text

    # Legacy: apps/server/src/workspace/WorkspaceFileSystem.ts (readFile: non-blocking open, stat check)
    @mc
    Scenario: A named pipe in the project is refused instead of waiting for it
      Given "shop" holds a named pipe "queue.fifo" nobody writes to
      When a client reads "queue.fifo" from "shop"
      Then the MC answers that "queue.fifo" is not a file without waiting

    @mc
    Scenario: A file on the host outside the project can be read by its full path
      Given the host has the file "/home/sam/notes/todo.txt"
      When a client reads "/home/sam/notes/todo.txt" from "shop"
      Then the file's contents are returned
      And the file comes back under its full path

    # Upstream #15045: folder crumbs list and open host folders outside the project
    @mc @priority-low
    Scenario: A folder on the host outside the project and its parent can be listed
      Given the host has the folder "/home/sam/study" with "notes.md" in it
      When a client lists "/home/sam/study" and then "/home/sam" from "shop"
      Then each listing returns that folder's entries
      And a listing that climbs out of the folder it was given with ".." is refused

    # Upstream #15045: folder crumbs list and open host folders outside the project. Upstream
    # opens their files read-only; here they are edited where they are, as "A file on the host
    # outside the project is written back by its full path" further down says.
    @shared @backlog @priority-low
    Scenario: A link to a folder outside the project opens that folder
      Given the agent linked "/home/sam/study"
      When the user opens the link
      Then the files panel shows a tree rooted at "/home/sam/study"
      And its files are edited where they are

    # Upstream #22853: a "../" link that climbs out of the project was read as a project path,
    # which the MC refused, so it failed to open. Upstream opens such a file read-only; here
    # it is edited where it is, as "A file on the host outside the project is written back by
    # its full path" further down says.
    @shared @backlog-desktop @backlog-mobile
    Scenario Outline: A relative file link resolves inside or outside the project by where it lands
      Given a thread in "shop" at "/home/sam/shop"
      And the agent linked "<link>"
      When the user opens the link
      Then <outcome>

      Examples:
        | link              | outcome                                         |
        | ../other/notes.md | "/home/sam/other/notes.md" opens as a host file |
        | docs/a/../b.md    | "docs/b.md" opens as a project file             |

    # Upstream #20950: "~/" links opened in an external editor instead of the file panel.
    @shared @mc @backlog-desktop @backlog-mobile
    Scenario: A home-relative file link opens in the file panel
      Given the thread's MC runs as the user "sam" with the home "/home/sam"
      And the agent linked "~/notes/todo.txt"
      When the user opens the link
      Then "/home/sam/notes/todo.txt" opens in the file panel
      And the home is the thread's MC's, not the client machine's

    # Upstream #22188: a relative link to a folder ending in "/" did nothing when clicked.
    @shared @backlog @priority-low
    Scenario Outline: A relative link to a folder is a folder link
      Given the agent's reply holds <text>
      Then <outcome>

      Examples:
        | text                                | outcome                                        |
        | the link "[patches/](patches/)"     | the link opens the folder "patches"            |
        | the link "[My Folder](docs/My Folder/)" | the link opens the folder "docs/My Folder" |
        | the link "[src](./apps/web/src/)"   | the link opens the folder "apps/web/src"       |
        | the inline code "patches/"          | "patches/" is plain code, not a link           |

    # Upstream #15045: folder breadcrumbs navigate to parent folders
    @shared @backlog
    Scenario: Each folder in the path moves to that folder
      Given the files panel shows "/home/sam/study/data/raw.csv"
      When the user chooses "study" in its path
      Then the files panel shows "/home/sam/study" with "data" expanded and chosen
      And "data" and "raw.csv" stay in the path, dimmed, and lead back down
      And "raw.csv" keeps its tab

    # Upstream #30706: a folder tab closed and reopened came back without the dimmed trail back down,
    # and at the project's top without its path at all.
    @backlog @desktop @priority-low
    Scenario: A reopened folder tab keeps the trail back down
      Given the user moved from "src/cli" up to "src" in the files panel
      When the user closes that tab and reopens it
      Then the files panel shows "src" with "cli" still in the path, dimmed, leading back down

    # Upstream #15045: the project crumb goes to the Files explorer
    @shared @backlog-desktop @backlog-mobile
    Scenario: The project in the path leads to the file explorer
      Given the files panel shows "src/lib/util.ts" in the project
      When the user chooses the project in its path
      Then the file explorer is shown

    # Upstream #15045: walking up the crumbs stops at the top
    @shared @backlog @priority-low
    Scenario Outline: Walking up stops at the top of the path
      Given the files panel shows a file under "<top>"
      Then "<top>" is the highest folder the path can move to

      Examples:
        | top            |
        | /tmp           |
        | C:\            |
        | \\server\share |

    # Upstream #22412: the ~ crumb of a home path was plain text
    @desktop @backlog
    Scenario: The "~" in a home path opens the home folder
      Given the files panel shows "~/.claude/CLAUDE.md"
      When the user chooses "~" in its path
      Then the files panel lists the home folder
      And ".claude" and "CLAUDE.md" stay in the path and lead back down

    # Upstream #22412: a project folder named ~ is not the home folder
    @desktop @backlog @priority-low
    Scenario: A project folder named "~" is a project folder
      Given the files panel shows "~/notes.md" in the project
      When the user chooses "~" in its path
      Then the files panel shows the project's folder "~"

    # Upstream #38510: a path starting with "~\" showed the home folder's file, but saving wrote a new file in the project.
    @backlog @shared
    Scenario: A path that starts with "~\" is the home folder's file
      Given the home folder on a Windows machine holds ".claude/CLAUDE.md"
      When the user opens "~\.claude/CLAUDE.md" in the files panel
      Then the path shown is "~", ".claude" and "CLAUDE.md", as for "~/.claude/CLAUDE.md"
      And the file can be edited or not just as "~/.claude/CLAUDE.md" can
      And nothing the user types is written to a file in the project


    # Upstream #15045: a host folder gets a file tree of its own
    @shared @backlog @priority-low
    Scenario: Searching a host folder's tree filters only the folders already loaded
      Given the files panel shows a tree rooted at "/home/sam"
      When the user searches the tree for "notes"
      Then only the folders already opened are searched
      And the host folder is not indexed

    @tui
    Scenario: The terminal client shows an opened file with syntax colouring
      When the user browses files and opens "src/app.ts"
      Then the contents of "src/app.ts" are shown with syntax colouring
      And the user can scroll through the file and go back to the tree

    @desktop @mobile @backlog-mobile
    Scenario Outline: An opened file is coloured by its language
      Given "<file>" in "shop" holds <language> code
      When the user opens "<file>"
      Then the lines of "<file>" are coloured as <language>

      Examples:
        | file                | language   |
        | src/cart.ts         | TypeScript |
        | lib/shop/cart.ex    | Elixir     |
        | ui/Cart.qml         | QML        |

    @desktop @mobile @backlog-mobile
    Scenario Outline: A file of no known language, or too large to colour, is shown plain
      Given "<file>" in "shop" <holds>
      When the user opens "<file>"
      Then the lines of "<file>" are shown plain

      Examples:
        | file            | holds                                      |
        | notes/todo.txt  | holds plain text                           |
        | data/blob.zzz   | holds plain text                           |
        | src/bundle.ts   | holds more than 512K characters of code    |

    @desktop @mobile @backlog-mobile @priority-low
    Scenario: A coloured line too long to show is cut with its colours
      Given "src/long.ts" in "shop" has a line of TypeScript 3000 characters long
      When the user opens "src/long.ts"
      Then the long line is shown up to its 2000th character and then "…"
      And no colour reaches past the cut

    @desktop @mobile @backlog-mobile @priority-low
    Scenario: An open file follows the theme without being read again
      Given the appearance is Light
      And "src/cart.ts" in "shop" holds TypeScript code
      And the user is reading "src/cart.ts" in the viewer
      And the lines of "src/cart.ts" are coloured as TypeScript
      When the app turns dark while the file is open
      Then the lines of "src/cart.ts" are coloured for the dark theme
      And the file was not read again

    @tui
    Scenario: The terminal client marks an empty file as empty
      Given "src/empty.ts" in "shop" is empty
      When the user browses files and opens "src/empty.ts"
      Then the user is told the file is empty

    @tui
    Scenario: A file the terminal client cannot read says so
      Given reading "src/app.ts" fails
      When the user browses files and opens "src/app.ts"
      Then the user is told the file could not be read

    @desktop @mobile
    Scenario: A partial preview says how much of the file is shown
      Given "logs/big.log" in "shop" is 3 MB
      When the user opens "logs/big.log"
      Then the user is told the preview is limited to the first 1 MB of the file

    # Legacy: packages/shared/src/filePreview.ts (decodeFilePreviewText)
    @desktop
    Scenario Outline: A file that is not text says why it is not shown
      Given "<path>" in "shop" <content>
      When the user opens "<path>"
      Then the file is not shown as text
      And the user is told "<message>"

      Examples:
        | path          | content                                  | message                                                                |
        | assets/a.dat  | contains null bytes                      | This file contains binary data and cannot be shown as text.            |
        | notes/old.txt | is written in a non-UTF-8 text encoding  | This file is not UTF-8 text. Open it in another app to view its contents. |

    @desktop @mobile
    Scenario Outline: Media files are previewed instead of shown as text
      When the user opens "<path>"
      Then the file is previewed as <kind>

      Examples:
        | path            | kind     |
        | assets/logo.png | an image |
        | media/intro.mp4   | a video    |
        | media/theme.mp3   | audio      |
        | docs/manual.pdf   | a document |
        | public/index.html | a web page |

    # Upstream #21839: a portrait or square video in the file preview played inside a 16:9 box.
    @backlog @shared @priority-low
    Scenario: A portrait video in the file preview keeps its own shape
      Given "media/phone.mp4" is a 1080 by 1920 recording
      When the user opens "media/phone.mp4"
      Then the video is shown at its own proportions, fitted inside the preview

    # Upstream #25702: a phrase that wraps across lines in a PDF was not found.
    @backlog @desktop @mobile
    Scenario Outline: Searching a PDF finds a phrase across a line break
      Given "docs/report.pdf" has <text> where the line breaks
      When the user searches the document for "<search>"
      Then the phrase is found and both of its parts are highlighted

      Examples:
        | text                                          | search            |
        | "quarterly" ending one line and "outlook" starting the next | quarterly outlook |
        | "quar-" ending one line and "terly" starting the next       | quarterly         |

    # Upstream #25555: a PDF that reloaded went back to its first page and default zoom.
    @backlog @desktop @mobile
    Scenario: A PDF that reloads keeps the reader's place and zoom
      Given the user has "docs/report.pdf" open on page 4, zoomed in and scrolled sideways
      When the agent changes "docs/report.pdf" and the viewer reloads it
      Then the document shows the same place on page 4 at the same zoom
      And a document that lost pages shows its last page instead

    # Upstream #25496: switching threads lost the place in an open PDF.
    @backlog @desktop
    Scenario: A PDF keeps the reader's place across thread switches
      Given the user has "docs/report.pdf" open on page 3 at 65% zoom
      When the user switches to another thread and back
      Then the document shows the same place on page 3 at 65% zoom

    # Upstream #25555
    @backlog @desktop @mobile
    Scenario: Opening a different PDF starts at its beginning
      Given the user has "docs/report.pdf" open on page 4, zoomed in
      When the user opens "docs/manual.pdf"
      Then it shows its first page at the default zoom

    # Upstream #38749: a PDF was the one file the desktop's panel offered no way to save.
    @backlog @desktop
    Scenario: A PDF open in the file panel can be saved to the user's computer
      Given the user has "docs/report.pdf" open in the file panel
      When the user saves the file
      Then "report.pdf" is saved on the user's computer, unchanged

    @desktop @mobile
    Scenario: Media files of a thread on another machine are previewed
      Given the thread is on another machine of the cluster
      When the user opens "assets/logo.png"
      Then the file is previewed as an image
      And the image comes from the machine the thread is on

    # Upstream #23106: a paused video jumped back to its first frame whenever the agent ran a
    # command, even one that never touched it.
    @backlog @desktop
    Scenario: A paused video keeps its place until its file changes
      Given the user paused "media/intro.mp4" at 5 seconds in the preview
      When the agent runs a command that does not touch the video
      Then the video stays paused at 5 seconds
      But once the agent changes "media/intro.mp4" the new video loads, once

    # Upstream #23732: a PDF in the preview reloaded at its first page whenever the agent responded.
    @backlog @desktop
    Scenario: A PDF preview keeps its page until its file changes
      Given the user is reading page 4 of "docs/spec.pdf" in the preview
      When the agent runs a command that does not touch the PDF
      And the PDF's link is renewed
      Then the preview still shows page 4
      But once the agent changes "docs/spec.pdf" the new PDF loads

    # Upstream #17352: images, video, HTML and PDF preview before a thread's first message
    @backlog @desktop @mobile
    Scenario Outline: Media files are previewed in a new thread before its first message
      Given a new thread in "shop" that has no message yet
      When the user opens "<path>" from the file tree
      Then the file is previewed as <kind>

      Examples:
        | path              | kind       |
        | assets/logo.png   | an image   |
        | media/intro.mp4   | a video    |
        | docs/manual.pdf   | a document |
        | public/index.html | a web page |

    # Upstream #16950: file previews handle downloads
    @backlog @desktop @mobile @priority-low
    Scenario: A download link in a previewed web page downloads its file
      Given "public/report.html" has a link that downloads "report.csv"
      When the user previews "public/report.html" and follows that link
      Then "report.csv" is downloaded
      And the page still cannot open dialogs or reach the app

    # Upstream #17555: copy images from HTML previews
    @backlog @desktop @priority-low
    Scenario Outline: An image in a previewed web page can be copied
      Given "public/index.html" shows <image>
      When the user previews "public/index.html" and copies that image
      Then the image is on the clipboard

      Examples:
        | image                                   |
        | a PNG image                             |
        | an animated GIF                         |
        | a WebP image given inline as data       |

    # Upstream #16950: file previews handle in-page links
    @backlog @desktop @mobile @priority-low
    Scenario: A table of contents link in a Markdown preview moves within the file
      Given "docs/plan.md" has a heading "1. Operating model" and a contents link to "#1-operating-model"
      When the user previews "docs/plan.md" and follows that link
      Then the heading "1. Operating model" scrolls into view
      And the thread and the file stay open
      And a contents link to a heading that does not exist does nothing

    # Upstream #16950: file previews resolve repo paths
    @backlog @desktop @mobile
    Scenario Outline: A path in inline code in a Markdown preview is found from where it is written
      Given the user previews "docs/ai/plans.md"
      When the user opens the inline code "<code>" in it
      Then "<opened>" opens

      Examples:
        | code              | opened            |
        | docs/ai/design.md | docs/ai/design.md |
        | design.md:12      | docs/ai/design.md |
        | ../README.md      | docs/README.md    |

    # Upstream #18647: Markdown file previews reload their embedded images when reopened or edited.
    @backlog @desktop @mobile @priority-low
    Scenario: A Markdown preview shows an embedded image created or changed after it first loaded
      Given "docs/plan.md" embeds "docs/diagram.svg", which did not exist when the user first previewed it
      When "docs/diagram.svg" is created and the user previews "docs/plan.md" again
      Then the preview shows "docs/diagram.svg"
      When "docs/diagram.svg" is replaced and the user previews "docs/plan.md" again
      Then the preview shows the new "docs/diagram.svg"

    @desktop @mobile
    Scenario Outline: A media preview that fails to load can be retried
      Given loading "<path>" fails once
      When the user opens "<path>"
      Then the user is told the <kind> could not be loaded
      When the user retries
      Then the <kind> <result>

      Examples:
        | path            | kind  | result   |
        | assets/logo.png | image | is shown |
        | media/theme.mp3 | audio | plays    |

    @desktop @tui
    Scenario Outline: Rendered files can be switched to their source and back
      When the user opens "<path>"
      Then the file is shown rendered
      When the user switches to the source
      Then the file's text is shown
      When the user switches back
      Then the file is shown rendered

      Examples:
        | path            |
        | README.md       |
        | data/orders.csv |
        | public/index.html |

    # Upstream #37072: a page that follows the light or dark appearance but names no background showed
    # light text on white in the dark appearance.
    @backlog @desktop
    Scenario: A rendered page that names no background can be read in the dark appearance
      Given the app is in the dark appearance
      And "report.html" follows the appearance and sets no background of its own
      When the user opens "report.html"
      Then its light text is shown on a dark background
      And a page that knows no dark appearance still shows black text on white

    # The same renderer draws diagrams in pages and replies
    # (features/space/markdown.feature, features/timeline/markdown.feature).
    # https://github.com/hal-c2/hal-c2/issues/843
    @shared
    Scenario Outline: Mermaid diagrams are drawn in a rendered file
      Given "shop" holds the file "<path>" with a flowchart in it
      When the user opens "<path>"
      Then on the desktop and the phone the flowchart is drawn
      And in the terminal the diagram is drawn in characters, or its source is shown, named as a "flowchart" diagram
      When the user switches to the source
      Then the diagram's source is shown

      Examples:
        | path             | how it holds the flowchart |
        | docs/flow.md     | a "mermaid" code block     |
        | docs/flow.mmd    | the whole file             |

    # https://github.com/hal-c2/hal-c2/issues/843
    @shared
    Scenario: A Mermaid file that cannot be drawn shows its source and says why
      Given "shop" holds the file "docs/broken.mmd" with a flowchart with an unclosed bracket
      When the user opens "docs/broken.mmd"
      Then the file's text is shown
      And the user is told where the mistake is

    # Legacy: packages/shared/src/delimitedPreview.ts (parseDelimitedPreview limits)
    @desktop
    Scenario: A large table shows only its first rows and columns
      Given "data/orders.csv" has more than 100 rows and more than 30 columns
      When the user opens "data/orders.csv" rendered
      Then the first 100 rows and 30 columns are shown
      And the user is told the table is limited and that the source shows the rest

    # Legacy: packages/shared/src/delimitedPreview.ts (parseDelimitedPreview quoting, byte order mark)
    @desktop
    Scenario: A table keeps quoted commas, doubled quotes and multi-line cells in one cell
      Given "data/orders.csv" has a cell reading "Smith, Jane" and a cell holding two lines
      When the user opens "data/orders.csv" rendered
      Then each of those is shown as a single cell
      And a leading byte order mark is not shown as text

    # Legacy: packages/shared/src/delimitedPreview.ts (a final quoted empty record with no line ending)
    # Upstream #11425: preserve final quoted empty CSV records
    @desktop
    Scenario: A table keeps a final quoted empty row that has no line ending
      Given "data/orders.csv" ends with a row whose only cell is an empty quoted value and no line ending
      When the user opens "data/orders.csv" rendered
      Then that empty row is shown after the last data row

    # Legacy: packages/shared/src/delimitedPreview.ts (filePreviewDelimiter)
    @desktop
    Scenario Outline: Which files are shown as a table
      When the user opens "<path>" of type "<type>" rendered
      Then <outcome>

      Examples:
        | path          | type                      | outcome                                  |
        | data/a.csv    | text/csv                  | the file is shown as a comma table       |
        | data/a.tsv    | text/tab-separated-values | the file is shown as a tab table         |
        | data/a.csv    | application/json          | the file is not shown as a table         |
        | data/a.csv    | text/plain                | the file is shown as a comma table       |
        | data/a.txt    | text/plain                | the file is not shown as a table         |

    # Upstream #30601: a CSV or TSV labelled with a generic type other than application/octet-stream
    # opened as raw text.
    @desktop @mobile @backlog-mobile @priority-low
    Scenario Outline: A CSV or TSV under a generic file type is shown as a table
      When the user opens "<path>" of type "<type>" rendered
      Then <outcome>

      Examples:
        | path       | type                     | outcome                            |
        | data/a.csv | binary/octet-stream      | the file is shown as a comma table |
        | data/a.tsv | application/unknown      | the file is shown as a tab table   |
        | data/a.csv | application/octet-stream | the file is shown as a comma table |

    # Upstream #27497: a cell cut where an emoji's two halves met ended in a broken character.
    @backlog @desktop @mobile @priority-low
    Scenario: A table cell cut at its limit keeps every character whole
      Given "data/a.csv" has a cell of 1,999 letters followed by an emoji
      When the user opens "data/a.csv" as a table
      Then the cell is cut before the emoji, not through it

    # Upstream #21362: Word, Excel and PowerPoint files are previewed in the Files tab.
    @backlog @desktop @priority-low
    Scenario Outline: An office file is shown rendered
      When the user opens "<path>" rendered
      Then <shown>

      Examples:
        | path             | shown                                                                       |
        | docs/plan.docx   | its pages are shown with the page count, and their text can be selected     |
        | data/budget.xlsx | its sheets are shown as tabs, and a selection of cells copies with its format |
        | docs/pitch.pptx  | its slides are shown with their notes, and previous and next step through them |

    # Upstream #21362: a slide deck's Next stops at its last slide.
    @backlog @desktop @priority-low
    Scenario: Next stops at a deck's last slide
      Given "docs/pitch.pptx" is open rendered
      When the user steps to the last slide
      Then the last slide is the one shown as current
      And next can no longer be chosen

    # Upstream #21362: Refresh reloads an office file that was overwritten.
    @backlog @desktop @priority-low
    Scenario: Refreshing reloads an office file that was overwritten
      Given "docs/plan.docx" is open rendered
      And the file is overwritten with new pages
      When the user refreshes the Files tab
      Then the new pages are shown

    # Upstream #21466: large text, CSV and TSV previews load as they scroll and describe the whole file.
    @backlog @desktop @priority-low
    Scenario: A large text file says how long it is
      When the user opens "logs/build.log" of 45,000 lines
      Then the number of lines and the file's size are shown
      And each line shows its number

    # Upstream #21466: a line far down a large file is revealed when it is linked to.
    @backlog @desktop @priority-low
    Scenario: A line far down a large file is revealed when it is asked for
      Given an agent's reply links to line 500,000 of "logs/build.log"
      When the user opens the link
      Then line 500,000 is shown and marked

    # Upstream #21466: End reaches the last line of a large file with word wrap on.
    @backlog @desktop @priority-low
    Scenario: End reaches the last line of a large wrapped file
      Given "logs/build.log" is open with word wrap on
      When the user presses End
      Then the last line of the file is shown in full

    # Upstream #21466: a large file whose access was refused can be tried again.
    @backlog @desktop @priority-low
    Scenario: A large file whose access was refused can be tried again
      Given "logs/build.log" is open
      And reading more of it was refused because its access ran out
      When the user chooses Try again
      Then the rest of the file is shown

    # Upstream #21467: images, SQLite databases and archives get previews of their own.
    @backlog @desktop @priority-low
    Scenario: An image in the Files tab shows its size and can be zoomed
      When the user opens "assets/scan.tiff"
      Then its width and height in pixels are shown
      And it can be fitted to the tab, zoomed, or shown at its actual size

    # Upstream #24627: an image outside the project said "Unable to load workspace image."
    @backlog @desktop @mobile
    Scenario: An image outside the project previews in the file panel
      Given the host has the image "/home/sam/screens/bug.png"
      When the user opens "/home/sam/screens/bug.png" in the file panel
      Then the image is shown

    # Upstream #21467: a SQLite database is previewed as its tables.
    @backlog @desktop @priority-low
    Scenario: A SQLite database shows its tables
      When the user opens "data/shop.sqlite"
      Then the rows of one of its tables are shown with their columns
      And the number of rows and columns and the file's size are shown
      And the user can switch to another table

    # Upstream #21467: an archive is previewed as the folders and files in it.
    @backlog @desktop @priority-low
    Scenario: An archive lists what is in it
      When the user opens "data/export.zip"
      Then its folders and files are listed and can be opened like folders
      And the number of entries and the archive's size are shown

    # Upstream #21467: a file that is not the database or archive it claims to be says so.
    @backlog @desktop @priority-low
    Scenario: A file that is not the database or archive it claims to be says so
      When the user opens "data/shop.sqlite" that is not a SQLite database
      Then the user is told the file could not be read

    # Upstream #21469: OpenDocument files, e-books, rich text and notebooks are previewed.
    @backlog @desktop @priority-low
    Scenario Outline: A document is shown rendered
      When the user opens "<path>" rendered
      Then <shown>

      Examples:
        | path                  | shown                                                         |
        | docs/minutes.odt      | its text is shown with the spaces and tabs it holds           |
        | data/figures.ods      | its sheets are shown, without empty styled rows and columns   |
        | docs/review.odp       | its slides are shown                                          |
        | docs/letter.rtf       | its text and tables are shown                                 |
        | notebooks/study.ipynb | its cells and their saved output are shown as they come into view |

    # Upstream #21469: an e-book keeps its reading size from chapter to chapter.
    @backlog @desktop @priority-low
    Scenario: An e-book keeps its reading size from chapter to chapter
      Given "books/handbook.epub" is open rendered
      And the user made its text larger
      When the user moves to the next chapter
      Then the chapter and the position in the book are shown
      And the text stays at the size the user chose

    @desktop
    Scenario: An open file sits beside the file tree
      When the user opens "src/app.ts"
      Then the file viewer takes the height of the Files tab
      And the file tree is a column beside it

    @desktop
    Scenario: The file tree can be hidden while a file is open
      Given the user opened "src/app.ts"
      When the user hides the file explorer
      Then the file viewer takes the whole Files tab
      When the user shows the file explorer
      Then the file tree is a column beside the file
      When the user hides the file explorer
      And the user closes the file
      Then the file tree takes the whole Files tab
      When the user opens "src/app.ts"
      Then the file tree stays hidden while the file is open

    @desktop
    Scenario: A narrow Files tab keeps the file's buttons in the file
      Given the Files tab is as narrow as a phone
      When the user opens "docs/guide.md"
      Then every button above the file is inside the file's column
      And the file tree gives way before the buttons do
      And a tab too narrow to leave the tree room for ten characters of a name at the user's font size shows the file alone

    @desktop @backlog-desktop @priority-low
    Scenario: A font too large for the Files tab keeps the way out of the file
      Given the user's interface font is so large the buttons above the file do not fit the Files tab
      When the user opens "docs/guide.md"
      Then the file explorer toggle and the close button stay on screen
      And the Rendered, Edit and Wrap buttons are in a menu above the file
      When the interface font is small enough again
      Then those buttons are back above the file

    @desktop
    Scenario: The rendered or source choice is remembered on this device
      Given the user chose to see Markdown source
      When the user opens "docs/guide.md"
      Then the Markdown source is shown

    @desktop
    Scenario: Word wrap can be turned on and off
      When the user turns word wrap on for "src/app.ts"
      Then long lines wrap
      When the user turns word wrap off
      Then long lines scroll sideways

    # Upstream #26432: the wrap button of a file or attachment preview changed the Word wrap
    # setting, so one click turned wrapping off in every code block, table and diff.
    @backlog @desktop @priority-high
    Scenario: The wrap button of a file preview changes only that preview
      Given the Word wrap setting is on
      When the user turns word wrap off for "src/app.ts"
      Then the Word wrap setting is still on
      And code blocks, tables and diffs in the conversation still wrap

    @desktop
    Scenario: The path trail lets the user jump to a sibling file
      Given the user is looking at "src/lib/cart.ts"
      When the user picks "app.ts" from the files in "src"
      Then "src/app.ts" opens

    @desktop
    Scenario: A requested line is revealed even when it is past the end of the file
      Given "src/app.ts" has 40 lines
      When the user opens "src/app.ts" at line 90
      Then line 40 is revealed

    @desktop
    Scenario: A file that fails to load can be retried
      Given reading "src/app.ts" fails once
      When the user opens "src/app.ts"
      Then the user is told the file could not be read
      When the user retries
      Then the contents of "src/app.ts" are shown

    @desktop
    Scenario: Closing a file returns to the tree
      When the user opens "src/app.ts"
      And the user closes the file
      Then no file is open and the tree is shown

    @desktop
    Scenario: An open file follows the agent's changes
      Given the user is reading "src/app.ts" with no edits of their own
      When the agent changes "src/app.ts"
      Then the viewer shows the new contents
      And an image the agent rewrites is shown as it is now, not from a cached copy

    @desktop
    Scenario: Media and documents are not read again when the workspace changes
      Given the user is previewing "assets/logo.png"
      When the agent changes another file
      Then "assets/logo.png" is not fetched again

    @desktop
    Scenario: A path that becomes a file is noticed while it is open
      Given the user opened "build" and it is a folder
      When the agent replaces the folder "build" with a file
      Then the viewer shows the file's contents

    @desktop
    Scenario: Opening a file at a line shows its source even when the rendered view is preferred
      Given the user prefers the rendered Markdown view
      When the user opens "docs/guide.md" at line 12
      Then the Markdown source is shown with line 12 in view

    @desktop
    Scenario Outline: A line selection in a file is let go of without a comment
      Given the user selected lines 10 to 12 of "src/cart.ts" and left the comment form closed
      When the user <action>
      Then the lines are no longer selected

      Examples:
        | action                                         |
        | clicks outside the file                        |
        | presses Escape while the file's text is focused |

    @desktop
    Scenario: A comment in progress is not dropped by a click outside the file
      Given the user is writing a comment on lines 10 to 12 of "src/cart.ts"
      When the user clicks outside the file
      Then the comment form and its text are still there

    @desktop
    Scenario Outline: The file tree beside a file is shown only for project files
      Given the user chose to <preference> the file tree
      When the user opens <file>
      Then the file tree is <shown>

      Examples:
        | preference | file                                    | shown   |
        | show       | "src/app.ts"                            | shown   |
        | hide       | "src/app.ts"                            | hidden  |
        | show       | a file outside the project on the host  | hidden  |
        | show       | an attachment                           | hidden  |

    # Upstream #25737: the file tree beside an open file had a fixed width.
    @backlog @desktop @priority-low
    Scenario: The file tree beside a file can be made wider and keeps its width
      Given the user is looking at "src/lib/cart.ts" with the file tree beside it
      When the user widens the file tree, by pointer or keyboard
      Then the file tree is wider, within the room the panel has
      And it opens at that width the next time

    @desktop
    Scenario: A folder in the path trail lists what is in it
      Given the user is looking at "src/lib/cart.ts"
      When the user opens the folder "lib" in the path trail
      Then the files and folders of "lib" are listed, folders first
      And the folder that is open is marked

    @desktop
    Scenario Outline: A folder in the path trail explains why it lists nothing
      Given <state>
      When the user opens the folder "lib" in the path trail
      Then the user is told "<message>"

      Examples:
        | state                                          | message                                                                 |
        | "lib" is empty                                 | This folder is empty.                                                   |
        | "lib" was deleted after the file was opened    | This folder is no longer available.                                     |
        | the project index is partial and has nothing in "lib" | No entries from this folder are available in the partial workspace index. |

    @desktop
    Scenario: A folder in the path trail that fails to load can be retried
      Given listing "lib" fails once
      When the user opens the folder "lib" in the path trail
      Then the user is told the folder could not be loaded
      When the user retries
      Then the files of "lib" are listed

    @desktop
    Scenario Outline: A web page or document can be opened in the preview browser
      Given the environment can serve "<file>" to the preview
      When the user opens "<file>" in the preview browser
      Then "<file>" is shown in the preview browser

      Examples:
        | file              |
        | public/index.html |
        | docs/manual.pdf   |

    @desktop
    Scenario: A file that cannot be opened in the preview browser says so
      Given the environment cannot serve "public/index.html" to the preview
      When the user opens "public/index.html" in the preview browser
      Then the user is told the file could not be opened in the browser with the reason

    @desktop
    Scenario: The preferred editor gives way when it is no longer available
      Given the user's preferred editor is "Zed" and it is no longer installed
      And the environment has the editors "VS Code" and "Sublime Text"
      When the user opens "src/app.ts" in the preferred editor
      Then "VS Code" opens "src/app.ts"
      And "VS Code" is the preferred editor from then on

    @desktop
    Scenario Outline: Revealing a file is named after the host's file manager
      Given the environment's host is <host>
      When the user opens the menu of "src/app.ts"
      Then the reveal action reads "<label>"

      Examples:
        | host                            | label                     |
        | macOS                           | Reveal in Finder          |
        | Windows                         | Reveal in File Explorer   |
        | Linux                           | Reveal in Files           |
        | Linux where reveal runs through Windows (WSL) | Reveal in File Explorer |

    # Upstream #19526: reveal on Windows opens the default file manager.
    @backlog @mc @desktop @priority-low
    Scenario: Revealing a file on Windows uses the default file manager
      Given a Windows computer whose default file manager is not File Explorer
      When the user reveals "src/app.ts"
      Then the default file manager opens with "src/app.ts" selected

    # Upstream #14044: revealing a file on Linux selects it in the file manager
    @backlog @desktop @priority-low
    Scenario: Revealing a file on Linux selects it in the file manager
      Given the environment's host is Linux
      When the user reveals "src/app.ts"
      Then the file manager opens "src" with "app.ts" selected
      And a file manager that cannot select files opens "src" instead

    # Upstream #16955: the file preview's Open in menu reveals the previewed file in the file manager.
    @backlog @desktop
    Scenario: Opening a previewed file in the file manager reveals it there
      Given the user is previewing "docs/notes.md"
      When the user opens it in the host's file manager
      Then the host's file manager shows "docs/notes.md" selected in its folder
      And no app opens "docs/notes.md" itself

    # Upstream #21661: Open in treated a background service on the same machine as remote and fell
    # back to SSH links. A client opens locally whenever the thread's MC is on this computer.
    @desktop @tui
    Scenario: A file opens in the user's editor when the thread runs on this computer
      Given the thread runs on this computer, which has the editor "VS Code"
      When the user opens "src/app.ts" in "VS Code"
      Then "VS Code" opens "src/app.ts" on this computer

    # Upstream #23416: on Linux "zed" can be the OpenZFS event daemon; the Zed editor ships "zeditor".
    @mc @desktop @backlog-desktop @priority-low
    Scenario: Zed on Linux is started as "zeditor" when that is installed
      Given the environment's host is Linux with both "zeditor" and the OpenZFS "zed" on its path
      When the user opens "src/app.ts" in "Zed"
      Then "zeditor" is started for "src/app.ts"
      And "zed" is used only where "zeditor" is not installed

    # Upstream #25228: an MC started before the user logged in has no display to give the editor.
    @mc @desktop @backlog-desktop @priority-low
    Scenario: An editor opens on the Linux desktop of an MC started before login
      Given the environment's host is Linux and its MC started before the user logged in to the desktop
      When the user opens "src/app.ts" in "VS Code"
      Then "VS Code" opens "src/app.ts" on the user's desktop session

    # The client's own MC can be on another machine while its cluster has one here:
    # that member starts the editor, from the editors it has. The desktop's is proved
    # by tests/prop/tst_WorkspaceOpenHereProp.cpp.
    @tui
    Scenario: A file of a cluster member on this computer opens through that member
      Given the client is connected to an MC on another machine, which has the editor "VS Code"
      And the thread runs on a cluster member on this computer, which has the editor "Zed"
      When the user opens "src/app.ts" in "Zed"
      Then "Zed" opens "src/app.ts" on this computer through that member

    @desktop
    Scenario: The thread's workspace opens in the preferred editor from the thread's details
      Given the user has picked "VS Code" as their preferred editor
      When the user opens the thread's workspace in an editor from the thread's details
      Then "VS Code" opens the thread's workspace folder on the environment
      And "VS Code" stays the preferred editor for next time

    # Upstream #19078: remember editor selections before opening folders
    @shared @backlog-desktop @backlog-mobile
    Scenario: Picking an editor in the toolbar sets the preference without opening the folder
      Given the user has picked "VS Code" as their preferred editor
      When the user picks "Zed" in the toolbar's editor picker
      Then "Zed" is the preferred editor
      And no editor opens the workspace

    @desktop
    Scenario: A remote environment's workspace opens in the local editor over SSH
      Given the thread's environment is on another machine reachable over SSH as "devbox"
      When the user opens the thread's workspace in "VS Code"
      Then the local "VS Code" opens the workspace on "devbox" over SSH

    # Upstream #18092: remote editor links dropped the SSH login, so the editor tried the local account.
    @backlog @desktop
    Scenario: A remote workspace opens in the local editor as the environment's SSH user
      Given the thread's environment is reachable over SSH as "deploy" at "devbox"
      When the user opens the thread's workspace in "VS Code", "Zed" or a JetBrains IDE
      Then the editor connects to "devbox" as "deploy"
      And an SSH alias with no user still takes its user from the SSH config

    # Upstream #19898: a previewed file of a remote environment opens as that file in VS Code.
    @backlog @desktop
    Scenario: A remote environment's file opens as that file in the local editor
      Given the user is previewing "src/app.ts" of a remote environment reached over SSH
      When the user opens it in VS Code
      Then VS Code opens "src/app.ts" on the remote host, not only its folder

    # Legacy: apps/desktop/src/ipc/methods/window.ts (probeRemoteEditors); the names
    # are the ones the MC advertises (connections/environments.feature).
    @desktop
    Scenario: Only editors on this computer that can work over SSH are offered for a remote environment
      Given the thread's environment is on another machine reachable over SSH
      And this computer has "VS Code" and "Zed" installed that can open folders over SSH
      And this computer has "Sublime Text" installed which cannot
      When the user looks at the editors offered for the thread's workspace
      Then "VS Code" and "Zed" are offered
      And "Sublime Text" is not among them

    # Upstream #17271: open remote projects in JetBrains IDEs over SSH
    @backlog @desktop @priority-low
    Scenario: A remote environment's workspace opens in a JetBrains IDE over SSH
      Given the thread's environment is on another machine reachable over SSH as "devbox"
      And this computer has "IntelliJ IDEA" and the JetBrains Toolbox App installed
      When the user opens the thread's workspace in "IntelliJ IDEA"
      Then the Toolbox App opens "IntelliJ IDEA" on the workspace on "devbox" over SSH
      And no other kind of JetBrains link is ever opened for the user

    @desktop
    Scenario: A remote environment with no SSH route cannot open an editor
      Given the thread's environment is on another machine with no SSH route
      When the user looks at opening the thread's workspace in an editor
      Then opening is unavailable and the user is told no SSH route is known

    # Another machine's paths name nothing on this computer, and an editor or
    # file manager started on that machine opens where nobody is looking. A
    # cluster member's files open from the folder this machine keeps for it
    # (files-on-another-machine.feature); an MC paired directly or reached
    # through an SSH forward has none here, so the user is told so instead.
    @desktop
    Scenario Outline: An editor or file manager never starts on another machine
      Given the thread's files are on <where>
      When the user <does>
      Then nothing is started on that machine
      And the user is told the files are on another machine and can't be opened here yet

      Examples:
        | where                                              | does                                                                 |
        | an MC on another machine the client is paired with | reveals "src/app.ts" in the file manager                             |
        | an MC reached through an SSH port forward          | follows the path "src/app.ts" in a terminal                          |
        | an MC on another machine the client is paired with | opens the thread's workspace in an editor from the thread's details |
        | an MC reached through an SSH port forward          | opens the thread in their editor                                     |

      @tui
      Examples:
        | where                                              | does                            |
        | an MC on another machine the client is paired with | opens "src/app.ts" in an editor |
        | an MC reached through an SSH port forward          | opens "src/app.ts" in an editor |

    # Upstream #10311: classify workspace previews by literal filenames
    @shared @backlog-desktop @backlog-mobile
    Scenario: An image or browser document is recognised by its file name's own extension
      Given a project file named "photo.png" and another named "report.final.html"
      When the user opens each in the file viewer
      Then the first opens as an image and the second as a browser document
      And a file whose name merely contains a URL-looking query or fragment is not treated as one

    # Upstream #30812: TextEdit ends paragraphs with a backslash, and the preview ran them into one line.
    @backlog @shared @priority-low
    Scenario: A rich text preview keeps paragraphs that end with a backslash
      Given "docs/letter.rtf" was saved by TextEdit with three paragraphs
      When the user opens "docs/letter.rtf"
      Then the preview shows three paragraphs
    # Upstream #33479: on Linux the only "zed" on the path was the OpenZFS event daemon, and Zed was
    # still offered as the default editor and ran the daemon.
    @mc @desktop @backlog-desktop @priority-low
    Scenario: The OpenZFS "zed" daemon is not offered as the Zed editor
      Given the environment's host is Linux with only the OpenZFS "zed" on its path
      When the user looks at the editors to open "src/app.ts" in
      Then "Zed" is not offered
    # Upstream #31868: an office file of one page, sheet, slide or row was counted in the plural.
    @backlog @desktop @priority-low
    Scenario Outline: An office file of one <unit> says "1 <unit>"
      When the user opens "<path>" rendered
      Then its count reads "1 <unit>"

      Examples:
        | path             | unit  |
        | docs/memo.docx   | page  |
        | data/one.xlsx    | sheet |
        | docs/single.pptx | slide |

    # Upstream #29051: Japanese, Chinese and Korean text in Word and PowerPoint files rendered
    # as empty boxes.
    @backlog @desktop @priority-low
    Scenario: Japanese text in an office file is shown
      Given "docs/plan.docx" holds a table of Japanese text in Yu Gothic
      When the user opens "docs/plan.docx" rendered
      Then the Japanese text is shown

    # Upstream #34331: selecting cells across thousands of merged cells crashed the spreadsheet.
    @backlog @desktop @priority-low
    Scenario: A selection across many merged cells is shown and copied
      Given "data/budget.xlsx" has 15,000 merged cell ranges
      When the user selects cells that run into them
      Then the selection grows over the merged ranges it touches
      And it can be copied

    # Upstream #32040: a Word file with a long table showed only its first page, and long
    # documents lost their styles and lists.
    @backlog @desktop @priority-low
    Scenario: A Word file with a long table is shown whole
      Given "docs/report.docx" has a 300-row table followed by more pages
      When the user opens "docs/report.docx" rendered
      Then every page is shown with its table, styles and lists
    # Upstream #34360: opening a file left focus on the breadcrumb or the tree row, so the user
    # could not type in it and find did nothing.
    @backlog @desktop
    Scenario: Opening a file puts the keyboard in it
      When the user opens "src/cart.ts" from quick open, a tab, a link or the file tree
      Then the keyboard is in the file
      And pressing Ctrl+F searches "src/cart.ts"

    # Upstream #37674: after a find with matches, each letter typed in the file moved the keyboard back to the find bar.
    @backlog @desktop @priority-high
    Scenario: Typing in a file with its find bar open stays in the file
      Given the user searched "src/cart.ts" for "total" and the find bar shows matches
      When the user clicks an empty line of "src/cart.ts" and types "xyz"
      Then "xyz" is written on that line
      And the find bar still reads "total"

    # Upstream #37676: the find bar's invisible full width swallowed clicks on the lines beside it.
    @backlog @desktop
    Scenario: Code beside a file's find bar can be clicked
      Given the find bar of "src/cart.ts" is open over the end of its second line
      When the user clicks the start of the second line and types "x"
      Then "x" is written there

    # Upstream #37361: returning to an open file's tab showed the file from its first line.
    @backlog @desktop
    Scenario: A file's tab keeps its place while another file is shown
      Given the user scrolled "src/cart.ts" to line 200 and then opened "src/tax.ts" in a tab of its own
      When the user goes back to the tab of "src/cart.ts"
      Then "src/cart.ts" is shown at line 200

    # Upstream #34578: VS Code split the SSH destination at a "+" in the user name.
    @backlog @desktop @priority-low
    Scenario: A remote workspace opens in VS Code for an SSH user whose name has a plus
      Given the thread's environment is reachable over SSH as "vm+demo" at "devbox"
      When the user opens the thread's workspace in "VS Code"
      Then VS Code connects to "devbox" as "vm+demo"
    # Upstream #34480: opening another project in VS Code replaced the project already open in VS Code.
    @mc
    Scenario: Opening a project workspace in VS Code opens a new VS Code window
      Given Project A is already open in a VS Code window
      When the user opens Project B's workspace in VS Code
      Then VS Code opens Project B in a new window instead of replacing Project A's window

    # Upstream #30738: pressing Mod+A in a rendered Markdown file preview selected the whole app
    # instead of only the rendered file.
    @backlog @desktop @priority-low
    Scenario: Select All inside a rendered Markdown preview selects only the preview
      Given "README.md" is open in rendered Markdown preview
      When the user focuses the preview and presses Mod+A
      Then only the rendered Markdown preview's content is selected and nothing outside it

    # Upstream #27557: browsers on iPad, iPhone and Android could not open vscode:// SSH links.
    # HAL-C2 has no web client; phones and tablets run the native mobile client, which never offers
    # desktop editors.
    @dropped @mobile
    Scenario: Remote SSH workspaces do not offer VS Code on mobile web browsers
      Given a user opens the web client on an iPad, iPhone or Android browser
      And the connected environment advertises an SSH route
      Then "Open in VS Code" is not offered

    # Upstream #34724: file breadcrumbs split POSIX paths on backslashes, breaking folder names
    # that contain a literal backslash.
    @backlog @shared @priority-low
    Scenario: File breadcrumbs keep backslashes inside POSIX folder names
      Given a POSIX project contains a folder named "foo\bar" with file "notes.txt"
      When the user opens "foo\bar/notes.txt" in the file viewer
      Then the breadcrumbs show "foo\bar" as one folder segment rather than splitting on the backslash
      And Windows absolute paths still split on backslashes as usual

    # Upstream #34722: Word (.docx) previews missed embedded metafile/SVG images, fell back poorly on
    # missing glyphs, ignored document list fonts, and dropped picture bullets.
    @backlog @desktop @priority-low
    Scenario: Word previews render embedded images, fallback glyphs, list fonts and picture bullets
      Given "docs/spec.docx" contains embedded images, characters needing fallback fonts, styled lists and picture bullets
      When the user previews "docs/spec.docx"
      Then its embedded images, fallback glyphs, list labels and picture bullets render in the preview
    # Upstream #34992: CSV/TSV and large-text previews displayed "1 rows", "1 columns" and "1 lines".
    @backlog @desktop @priority-low
    Scenario: File previews use singular units for 1 row, 1 column and 1 line
      Given a CSV file with 1 row and 1 column and a large text preview with 1 line
      When the user opens them in the file viewer
      Then the summary reads "1 row", "1 column" and "1 line" instead of plural units
    # Upstream #35448: on mobile, file-type checks stripped from "?" or "#" before reading the
    # extension, breaking audio playback and Markdown Preview for filenames containing "#" or "?".
    @backlog @mobile
    Scenario: Mobile file previews recognise audio and Markdown files with "#" or "?" in their path
      Given a project has "notes/clip#1.wav", "notes/clip?1.wav" and "docs/draft#1.md"
      When the user opens them in the mobile file viewer
      Then the WAV files open in the audio player instead of failing as text files
      And "docs/draft#1.md" offers Markdown Preview and Source actions

    # Upstream #35539: after `tailscale down`, `tailscale status --json` still kept Self.DNSName,
    # so remote "Open in" targets kept advertising the unreachable tailnet host ahead of mDNS.
    @mc
    Scenario: Remote "Open in" targets stop advertising the tailnet name after Tailscale stops
      Given an environment's host has SSH listening and Tailscale stopped with a stale MagicDNS name
      When the MC resolves remote open targets for the environment
      Then the unreachable tailnet hostname is omitted and only reachable targets such as ".local" remain
      And once Tailscale returns to running the tailnet target is advertised again on the next refresh

    # Upstream #31929: notebook error previews no longer show terminal color codes.
    @backlog @desktop @mobile
    Scenario: Notebook tracebacks are readable as plain text
      Given a saved notebook error contains terminal colour codes
      When the user previews the notebook
      Then the traceback keeps its line breaks without showing the colour codes

    # Upstream #32693: PDFs, DOCX, XLSX, and binary media previews reloaded on every unrelated
    # agent workspace event, resetting scroll position and active page or sheet.
    @backlog @desktop
    Scenario: Open document previews keep their page and scroll position across unrelated agent work
      Given the user has a multi-page PDF open in the file viewer scrolled to page 4
      When an agent edits other files in the workspace without changing that PDF
      Then the PDF preview stays on page 4 without reloading
      But when the PDF file itself changes on disk the preview reloads

    # Upstream #35548: read-only spreadsheet previews had fixed column widths and row heights with no drag resize.
    @backlog @desktop
    Scenario: Columns and rows in a spreadsheet preview can be resized by dragging
      Given the user opens a read-only ".xlsx" spreadsheet in the file viewer
      When the user drags a column header border or row header border
      Then a resize guide follows the drag and updates the column width or row height on release
      And pressing Escape during a drag cancels it and restores the previous size

    # Upstream #33903: Select All and Copy in a virtualized read-only file preview only copied the lines currently rendered in the viewport.
    @backlog @desktop
    Scenario: Selecting all and copying in a long read-only file copies the whole file
      Given the user opens a long read-only file in the file viewer and scrolls to the middle
      When the user selects all and copies
      Then the clipboard receives the entire file's contents rather than only the visible lines

    # Upstream #39681: the selection keeps its start also when the button is let go while the lines are changing.
    # Upstream #39574: a selection dragged past the lines on screen stopped growing, and only part of
    # it was copied.
    @backlog @desktop
    Scenario Outline: A selection dragged <direction> through a long file keeps everything between its ends
      Given a file of 1,000 lines is open for editing
      When the user drags a selection from line <start> to line <end>, scrolling as they go, and lets go
      Then every line from 65 to 645 is selected
      And copying copies all of them

      Examples:
        | direction | start | end |
        | down      | 65    | 645 |
        | up        | 645   | 65  |

    # Upstream #33956: Find in a long PDF waited until every page was scanned before jumping to the first match.
    @backlog @desktop
    Scenario: Find in a long PDF jumps to the first match before scanning the rest
      Given the user opens a long multi-page PDF in the file viewer
      When the user searches for text that appears on an early page
      Then the viewer jumps to the first match as soon as it is found
      And the search status continues to show "Searching..." until the full scan finishes with the final count

    # Upstream #39616: with word wrap on, find stopped further from the match the more wrapped lines
    # came before it.
    @backlog @desktop
    Scenario: Find in a long wrapped file brings the match into view
      Given a file of 4,000 lines is open with word wrap on and most of its lines wrap
      When the user finds "maximum" and goes on to the match on line 3,512
      Then line 3,512 is in view with the match marked

    # Upstream #35666: PDF preview only mounted one viewport of pages below the visible bottom instead of two.
    @backlog @desktop @priority-low
    Scenario: PDF preview prerenders pages two viewports below the visible area
      Given the user is reading a multi-page PDF in the file viewer
      When the viewer renders the visible pages
      Then pages up to two full viewports below the visible bottom are prerendered ahead of scrolling

    # Upstream #39105: pages went black while the panel was resized or the zoom changed.
    @backlog @desktop
    Scenario Outline: PDF pages stay visible while their size changes
      Given the user is reading a PDF in the file viewer
      When the user <changes the size>
      Then every page on screen keeps showing its content throughout
      And the pages are sharp again once the size has settled

      Examples:
        | changes the size            |
        | drags the edge of the panel |
        | zooms in several steps      |

    # Upstream #36466: copying a selection or Select All in a virtualised file preview dropped
    # off-screen lines or altered LF/CRLF/CR line endings.
    @backlog @desktop
    Scenario: Copying a file preview selection preserves every selected line and its line endings
      Given a long file is open in the file preview with mixed or CRLF line endings
      When the user selects across scrolled lines or chooses Select All and copies
      Then the clipboard receives the exact selected lines with their original line endings intact

    # Upstream #39057: a selection was lost once both of its ends had scrolled out of sight.
    @backlog @desktop
    Scenario: A selection in a long file survives scrolling away and back
      Given the user selected the first ten lines of a long file in the file preview
      When the user scrolls to the end of the file and back to its start
      Then the same ten lines are still selected
      And copying puts those ten lines on the clipboard

    # Upstream #34569: an HTML file outside the workspace turned blank with "Not Found" in the
    # preview after an agent replaced it atomically with a new inode.
    @backlog @desktop
    Scenario: An edited HTML preview outside the workspace refreshes instead of turning blank
      Given an HTML report outside the workspace is open in the file preview
      When an agent atomically replaces that file on disk and the workspace updates
      Then the preview renews its file URL and displays the updated HTML instead of "Not Found"

    # Upstream #37950: each tool call of an agent reloaded the open HTML file, which flashed white and
    # went back to its top.
    @backlog @desktop
    Scenario: An HTML preview keeps its place and does not flash while the agent works
      Given the user scrolled far down "report.html" in the file viewer
      When an agent runs commands in the workspace that leave "report.html" alone
      Then the preview shows the same part of the page throughout
      And it is never blank
      And when an agent changes "report.html" the new page opens at the same place

    # Upstream #36738: semicolon-separated CSV files were always split on commas, scrambling rows
    # with decimal commas such as "1;2,5".
    @backlog @shared @priority-low
    Scenario: Semicolon-separated CSV files preview as tables with decimal commas intact
      Given a CSV file whose first record has more unquoted semicolons than commas, such as "a;b" and "1;2,5"
      When the user previews the CSV file
      Then the table splits columns on semicolons and keeps "2,5" in a single cell
      And a CSV whose first record ties or has more commas still splits on commas

    # Upstream #36767: RTF previews dropped named spaces, hyphens and joiners, merging adjacent words.
    @backlog @desktop @priority-low
    Scenario: RTF previews preserve named spaces, hyphens and joiners
      Given an RTF file containing named space, hyphen and joiner control words
      When the user previews the RTF file
      Then the rendered preview preserves those characters without merging words

    # Upstream #39846: files written by older Mac programs were refused or read with the wrong
    # letters.
    @backlog @desktop @priority-low
    Scenario: RTF previews read files written in Mac Roman
      Given an RTF file that declares Mac Roman and spells "Café crème" in it
      When the user previews the file
      Then the preview reads "Café crème"

    # Upstream #29802: PDF find did not match curly apostrophes or quotation marks when the user
    # typed straight quotes.
    @backlog @desktop @priority-low
    Scenario: PDF find matches curly quotes when the user searches with straight quotes
      Given a PDF page contains typeset text with curly apostrophes or double quotes such as "don’t"
      When the user searches the PDF for "don't"
      Then the page is matched and the text is highlighted at the right position

    # Upstream #33294: OpenDocument presentation (.odp) previews printed each slide's speaker notes
    # inline as slide text.
    @backlog @desktop @priority-low
    Scenario: OpenDocument presentation previews omit speaker notes
      Given an ".odp" presentation whose slides include speaker notes
      When the user previews the presentation
      Then slide content is shown without printing the speaker notes

    # Upstream #33461: on macOS without Zed.app (as well as Linux), editor discovery still fell
    # back to OpenZFS's "zed" daemon on PATH.
    @mc @desktop @backlog-desktop @priority-low
    Scenario: OpenZFS "zed" is skipped on macOS as well as Linux when Zed is not installed
      Given the environment's host is macOS without Zed.app installed
      And only the OpenZFS "zed" binary sits in an sbin directory or beside "zpool" on PATH
      When the user opens the "Open in" menu for a project
      Then "Zed" is not offered as an editor

  Rule: Editing

    # Upstream #35122: typing in the file editor no longer jumps to the prompt.
    @backlog @desktop @priority-high
    Scenario: Typing in a file after sending a comment stays in the file
      Given the user sent a comment on a line of an open file
      When the user types "QW" in that file
      Then both letters go into the file and the composer stays empty

    @mc
    Scenario: Writing a file creates any missing folders
      When a client writes "src/new/deep.ts" in "shop"
      Then "src/new/deep.ts" exists with the written contents

    # What an agent wrote outside the project (a report in /tmp the thread links to)
    # is edited where it is, on the machine whose MC read it. Only a file that is
    # there already, and that the viewer could read whole as text, is written: the
    # project's MC makes nothing new outside the project.
    @mc
    Scenario: A file on the host outside the project is written back by its full path
      Given the host has the file "/home/sam/notes/todo.txt"
      When a client writes "/home/sam/notes/todo.txt" in "shop"
      Then "/home/sam/notes/todo.txt" has the written contents

    @mc
    Scenario Outline: Only a text file already on the host is written by its full path
      Given the host has <file> at "<path>"
      When a client writes "<path>" in "shop"
      Then the MC answers that "<path>" <reason>
      And nothing at "<path>" changed

      Examples:
        | file                         | path                     | reason                                    |
        | nothing                      | /home/sam/notes/new.txt  | is outside the project and not there yet  |
        | a folder                     | /home/sam/notes          | is not a file                             |
        | a binary file                | /home/sam/notes/db.bin   | is not a text file                        |
        | a text file larger than 1 MB | /home/sam/notes/big.log  | is larger than 1 MB                       |

    # A write by full path reaches any such file on the host, as far as a shell in a
    # terminal does, so it takes the session's terminal access. A session paired
    # without it saves inside the project only.
    @mc
    Scenario: A session without terminal access cannot save a file outside the project
      Given the host has the file "/home/sam/notes/todo.txt"
      And a client paired without terminal access
      When that client writes "/home/sam/notes/todo.txt" in "shop"
      Then the MC answers that client that terminal:operate is required
      And nothing at "/home/sam/notes/todo.txt" changed
      When that client writes "src/app.ts" in "shop"
      Then "src/app.ts" exists with the written contents

    @mc
    Scenario: A session without terminal access cannot pick an outside folder as the project
      Given the host has the file "/home/sam/.bashrc"
      And a client paired without terminal access
      When that client writes ".bashrc" with the project folder "/home/sam"
      Then the MC answers that client that terminal:operate is required
      And nothing at "/home/sam/.bashrc" changed
      When that client writes "src/app.ts" in "shop"
      Then "src/app.ts" exists with the written contents
      Given thread "Work" of project "workshop" works in a worktree outside the project folder
      When that client writes "src/worktree.ts" in the worktree
      Then "src/worktree.ts" exists in the worktree with the written contents

    @mc
    Scenario: A session with terminal access can pick an outside folder as the project
      Given the host has the file "/home/sam/.bashrc"
      And a client paired with terminal access
      When a client writes ".bashrc" with the project folder "/home/sam"
      Then the outside file "/home/sam/.bashrc" has the written contents

    # Upstream #20449 refuses a save in any folder that is not a project, a managed worktree
    # or a non-deleted thread's worktree, whatever the session may do. HAL-C2 lets a session
    # with terminal access save anywhere a shell in its terminal could, and keeps a session
    # without it to its projects and their threads' worktrees (above).
    @dropped @mc
    Scenario: A save in a folder no project or thread knows is refused whatever the session's access
      Given a client paired with terminal access
      When that client writes ".bashrc" with the project folder "/home/sam"
      Then the MC answers that the folder is not a project or a thread's worktree

    @desktop @tui
    Scenario: Edits save themselves shortly after the user stops typing
      Given the user is editing "src/app.ts"
      When the user types a change and pauses
      Then the change is written to "src/app.ts"

    @desktop
    Scenario: Closing the file saves pending edits first
      Given the user typed a change in "src/app.ts" that is not saved yet
      When the user closes the file
      Then the change is written to "src/app.ts"

    @desktop @tui
    Scenario Outline: Some files open read-only
      When the user opens <file>
      Then the file cannot be edited

      Examples:
        | file                                    |
        | a file larger than one megabyte         |

    # The thread's own MC reads and writes it, wherever that MC runs.
    @desktop @tui
    Scenario Outline: A file outside the project the agent left can be edited
      Given the thread is <where>
      And the agent wrote "/tmp/report/menu.csv" outside the project
      When the user opens "/tmp/report/menu.csv" and edits it
      Then the change is written to "/tmp/report/menu.csv" on the thread's machine

      Examples:
        | where                                |
        | on this computer                     |
        | on another machine of the cluster    |

    # The client learns the session's scopes from the MC's refusal, and keeps such
    # files read-only from then on: for that environment on the desktop, for that
    # thread's workspace on the TUI (its files controller knows only the workspace).
    @desktop @tui
    Scenario: A file outside the project turns read-only when the MC refuses to save it
      Given this device was paired without terminal access
      And the agent wrote "/tmp/report/menu.csv" outside the project
      When the user opens "/tmp/report/menu.csv" and edits it
      Then the user is told saving outside the project needs terminal access
      And the file cannot be edited

    # Copying takes the text anywhere, also where no folder on this machine shows the
    # file (files-on-another-machine.feature). The phone layout has no file viewer
    # yet; the tablet's is the desktop's FilesPanel.
    @mobile
    Scenario: The way back leaves a thread's files for the thread
      Given the user is reading "src/app.ts" in the viewer
      When the user steps back from the file
      Then the thread is on screen again, and its files can be opened again

    @shared
    Scenario Outline: The open file's text is copied whole
      Given the user is reading "src/app.ts" in the viewer
      When the user copies the file's text <from>
      Then the whole of "src/app.ts" is on the clipboard
      And the user is told the file's text was copied

      Examples:
        | from                     |
        | from the viewer          |
        | from the command palette |

    # The MC reads a file only up to its first 1 MB, so that is all the viewer has to copy.
    @shared
    Scenario Outline: Copying a file larger than one megabyte copies its first megabyte and says so
      Given "logs/big.log" in "shop" is 3 MB
      And the user is reading "logs/big.log" in the viewer
      When the user copies the file's text <from>
      Then the first megabyte of "logs/big.log" is on the clipboard
      And the user is told only the first 1 MB of "logs/big.log" was copied

      Examples:
        | from                     |
        | from the viewer          |
        | from the command palette |

    # Upstream #25804: a Markdown preview showed YAML frontmatter as a rule and a heading.
    @backlog @desktop @mobile
    Scenario: A Markdown preview starts at the body, after its frontmatter
      Given "SKILL.md" starts with YAML frontmatter and has the unticked task "Ship cart"
      When the user opens "SKILL.md" in the rendered view
      Then the preview starts at the document's body, without the frontmatter
      When the user ticks "Ship cart"
      Then "SKILL.md" records "Ship cart" as done and its frontmatter is unchanged
      And the source view still shows the frontmatter

    @desktop
    Scenario: Ticking a Markdown task writes the file
      Given "TODO.md" has the unticked task "Ship cart"
      When the user ticks "Ship cart" in the rendered view
      Then "TODO.md" records "Ship cart" as done
      When the user unticks "Ship cart"
      Then "TODO.md" records "Ship cart" as open

    # Upstream #27353: a task stayed ticked in the rendered view after its source was unticked or a row above it removed.
    @backlog @desktop @priority-low
    Scenario Outline: The rendered view's ticks follow the file when <change>
      Given "TODO.md" has the ticked task "Done item" above the open task "Pending item" in the rendered view
      When <change> outside the rendered view
      Then every task shown is ticked only if the file has it ticked

      Examples:
        | change                        |
        | "Done item" is removed        |
        | "Done item" is unticked       |

    # Upstream #22339: ticking a task in a preview that showed only the first megabyte saved that part as the whole file.
    @backlog @desktop @mobile @priority-high
    Scenario: A Markdown preview of only part of a file cannot tick its tasks
      Given "TODO.md" is larger than one megabyte and its preview shows only its first part
      When the user opens "TODO.md" in the rendered view
      Then its tasks cannot be ticked or unticked
      And "TODO.md" keeps everything after the part shown

    @desktop @tui
    Scenario: A failed save is reported and the edit is kept
      Given writing "src/app.ts" fails
      When the user edits "src/app.ts"
      Then the user is told the file could not be saved
      And the edit is still in the editor

    # The agents panel takes the file browser's place (tui/agents.feature); a save that
    # failed again on the way would have no editor left to keep the text.
    @tui
    Scenario Outline: The agents panel waits for an edit that is not saved
      Given writing "src/app.ts" fails
      And the user edits "src/app.ts"
      When the user asks for the agents panel <how>
      Then the status says "Save src/app.ts before opening the agents panel."
      And the edit is still in the editor

      Examples:
        | how                      |
        | with Ctrl+X and then a   |
        | from the command palette |

    # Esc writes what is not saved yet and the editor closes once it is written,
    # so a write that fails on the way still has the editor to keep the text.
    @tui
    Scenario: The editor left during its save waits for it
      Given writing "src/app.ts" is held
      And the user edits "src/app.ts"
      When the user presses "Esc"
      And the user asks for the agents panel from the command palette
      Then the status says "Save src/app.ts before opening the agents panel."
      When the held write of "src/app.ts" fails
      Then the user is told the file could not be saved
      And the edit is still in the editor

    @tui
    Scenario: The editor left during its save closes once it is written
      Given writing "src/app.ts" is held
      And the user edits "src/app.ts"
      When the user presses "Esc"
      Then the editor stays open while it saves
      When the held write of "src/app.ts" finishes
      Then the editor closes on the saved file

    # One write to a file at a time: an older write never lands over a newer text.
    @tui
    Scenario: A save made while another is under way is written after it
      Given writing "src/app.ts" is held
      And the user edits "src/app.ts"
      When the user types more and pauses
      And the held write of "src/app.ts" finishes
      Then "src/app.ts" is written again with the newer text, and saved

    # A refused write leaves the edit on screen, read-only: it is not on disk.
    @tui
    Scenario: The agents panel waits for an edit a refused save left on screen
      Given this device was paired without terminal access
      And the agent wrote "/tmp/report/menu.csv" outside the project
      When the user opens "/tmp/report/menu.csv" and edits it
      And the user asks for the agents panel from the command palette
      Then the status says "/tmp/report/menu.csv was not saved: copy the edit or close the file before opening the agents panel."
      And the edit is still on screen

    @desktop
    Scenario: A save that failed is tried again when the file is closed
      Given writing "src/app.ts" failed after an edit
      And writing "src/app.ts" works again
      When the user closes the file
      Then the edit is written to "src/app.ts"

    @desktop
    Scenario: An edit made while a save is under way is saved too
      Given a save of "src/app.ts" is being written
      When the user makes another edit
      Then the file ends up with both edits
      And the file is not shown as saved until the last edit is written

    # Upstream #25768: switching with an edit pending wrote the draft once from each view.
    @backlog @desktop
    Scenario: Switching a Markdown file between its preview and the editor saves a pending edit once
      Given the user edited "README.md" and the edit is not saved yet
      When the user switches "README.md" between the rendered Markdown and the editor
      Then the edit is written to "README.md" once
      And an edit made after the switch is written after it

    @desktop
    Scenario Outline: Edits waiting to be written are saved when the app goes away
      Given a save of "src/app.ts" is being written
      And the user makes another edit
      When the user <goes>
      Then the file ends up with both edits

      Examples:
        | goes                                |
        | closes this window, leaving another |
        | quits the app                       |

    @desktop
    Scenario: A closed window goes once its edits are written
      Given a save of "src/app.ts" is being written
      And the user makes another edit
      When the user closes this window, leaving another
      Then the file ends up with both edits
      And the closed window is gone, with what it kept on this device

    @desktop
    Scenario: Quitting does not wait for ever for an MC that does not answer
      Given a save of "src/app.ts" is being written
      And the user makes another edit
      When the user quits the app and the MC does not answer
      Then the app stops waiting with the write unanswered

    # Legacy: packages/client-runtime/src/state/projectCommands.ts (optimisticFile), apps/web/src/components/files/projectFilesQueryState.ts
    @desktop
    Scenario: A saved edit stays on screen while the file is read again
      Given the user saved an edit to "src/app.ts" while an older read of it was still under way
      When the older read finishes
      Then the viewer keeps showing the saved edit
      And it shows the file as the environment has it once the new read arrives

    @desktop
    Scenario: Ticking a task in a document that changed underneath leaves the file alone
      Given "TODO.md" has the unticked task "Ship cart"
      And the user is looking at the rendered view
      And the agent has since rewritten "TODO.md" so the task moved
      When the user ticks "Ship cart"
      Then "TODO.md" is not changed

    @desktop
    Scenario: Two tasks ticked before the file has been read again are both recorded
      Given "TODO.md" has the unticked task "Ship cart"
      And the user is looking at the rendered view
      When the user ticks "Ship cart" and "Tell everyone" before either read is answered
      Then "TODO.md" records both tasks as done

    @desktop
    Scenario: A task ticked just before an edit does not tick another task
      Given "TODO.md" has the unticked task "Ship cart"
      And the user is looking at the rendered view
      When the user ticks "Ship cart" and adds a task above it before the read is answered
      Then "TODO.md" holds the user's edit and no task was ticked

    # Upstream #35144: changing code font size or family while a file editor stayed open left
    # carets and selections drawn at the old glyph width.
    @backlog @desktop
    Scenario: Carets and selections stay aligned after changing the code font
      Given "package.json" is open for editing
      When the user changes the code font size or family in Appearance and returns to the file
      And clicks a character column or drags a selection in the editor
      Then the caret and selection align with the rendered characters at the new font metrics

    # Upstream #29314: reading and writing workspace files trimmed leading and trailing spaces from filenames.
    @mc
    Scenario: Reading and saving a file whose name has leading or trailing spaces keeps the exact name
      Given a project contains a file named " draft.txt "
      When a client reads and saves " draft.txt "
      Then the MC reads and writes " draft.txt " without trimming its name onto "draft.txt"

    # Upstream #36545: reading a non-UTF-8 workspace file for editing silently decoded invalid
    # bytes to U+FFFD and corrupted the file on autosave.
    @mc
    Scenario: Opening a non-UTF-8 workspace file for editing is refused instead of corrupting it
      Given a workspace file contains bytes that are not valid UTF-8
      When a client requests to read that file for editing
      Then the MC refuses it as a binary file so invalid bytes are never silently replaced with U+FFFD

    # Upstream #36552: saving a UTF-8 file that started with a BOM stripped the BOM, and lenient
    # JSON parsing rejected files with a leading BOM.
    @mc
    Scenario: Saving an edited UTF-8 file preserves its BOM and lenient JSON accepts a leading BOM
      Given a workspace text file and a workspace JSON file each begin with a UTF-8 byte-order mark
      When the user edits and saves the text file and the MC parses the JSON file
      Then the saved text file retains its leading UTF-8 BOM and the JSON file parses cleanly

    # hal-c2#3971: a save wrote into the file itself, so a disk that filled up, or an MC
    # that stopped, half way through left half the new text and nothing of the old.
    @mc
    Scenario: A save that runs out of room leaves the file as it was
      Given the disk "src/app.ts" in "shop" is on fills up halfway through a save
      When a client writes "src/app.ts" in "shop"
      Then the save is refused because there is no space left on the device
      And "src/app.ts" in "shop" holds its old text, with nothing left beside it

    @mc
    Scenario: A file whose save was cut off by the MC being killed holds its old text
      Given the MC was killed halfway through saving "src/app.ts" in "shop"
      When the MC starts again
      Then "src/app.ts" in "shop" holds its old text, with nothing left beside it

    # What a save keeps beside the file is an untracked path of the user's repository, for as
    # long as the save runs.
    @mc
    Scenario: Git takes in nothing of a save that is running
      Given the save of "src/app.ts" in "shop" is halfway through
      When an agent adds everything in "shop" to git
      Then git has "src/app.ts" with its old text, and nothing else from beside it

  Rule: Paths stay inside the project

    @mc
    Scenario Outline: Paths that leave the project are refused
      When a client <action> "<path>" in "shop"
      Then the MC answers that the path is outside the project

      Examples:
        | action | path                 |
        | reads  | ../secrets.txt       |
        | writes | ../secrets.txt       |
        | reads  | link-to-home/.bashrc |

    # Legacy: apps/server/src/workspace/WorkspacePaths.ts (resolveRelativePathWithinRoot)
    @mc
    Scenario Outline: The project's own folder is not a file path
      When a client <action> "<path>" in "shop"
      Then the MC answers that the path is outside the project

      Examples:
        | action | path |
        | reads  | .    |
        | writes | .    |
        | writes | src/.. |

    # Legacy: apps/server/src/workspace/WorkspacePaths.ts (normalizeWorkspaceRoot: not a directory)
    @mc
    Scenario: A project whose folder was replaced by a file reports it
      Given the folder of "shop" was replaced by a file
      When a client lists the files of "shop"
      Then the MC answers that the project folder is not a folder

    @mc
    Scenario: A project whose folder was deleted reports it
      Given the folder of "shop" was deleted
      When a client lists the files of "shop"
      Then the MC answers that the project folder does not exist

    # Upstream #20449: a save never lands in git's own folders, so the file editor cannot rewrite
    # a repository's config or hooks. A bare repository kept inside the project counts too.
    @mc @priority-high
    Scenario Outline: A save into git's own folders is refused
      Given "shop" keeps a bare repository at "vendor/lib.git"
      When a client writes "<path>" in "shop"
      Then the MC refuses the save
      And nothing at "<path>" changed

      Examples:
        | path                  |
        | .git/config           |
        | .git/hooks/pre-commit |
        | vendor/lib.git/config |

    # A link that leads into git's folder is refused like the folder itself.
    @mc @priority-high
    Scenario: A save through a link into git's own folder is refused
      Given "gitdir" in "shop" is a link to its folder ".git"
      When a client writes "gitdir/config" in "shop"
      Then the MC refuses the save
      And nothing at ".git/config" changed

    # Upstream #20449: only git's folders are refused; files that merely start with .git save.
    @mc
    Scenario Outline: A file named like git's own outside its folders still saves
      When a client writes "<path>" in "shop"
      Then "<path>" exists with the written contents

      Examples:
        | path                     |
        | .gitignore               |
        | .github/workflows/ci.yml |
        | site.git/index.html      |

    # Upstream #18819: saves no longer follow a link out of the project, or a link to nothing.
    # Upstream #20449: the deepest existing part of a save's path is resolved, and a link
    # that leads out of the project, or to nothing, is refused.
    # Likely already implemented: apps/server-ex/lib/hal_c2/workspace.ex (inside/3 resolves links with real/1 before a write).
    @mc @priority-high
    Scenario Outline: A save through a link that leaves the project is refused
      Given "<link>" in "shop" is a link to <target>
      When a client writes "<path>" in "shop"
      Then the MC answers that the path is outside the project
      And nothing outside "shop" changed

      Examples:
        | link         | target                     | path                   |
        | link-to-home | the user's home folder     | link-to-home/notes.txt |
        | dangling     | a folder that is not there | dangling/notes.txt     |
        | dangling.txt | a file that is not there   | dangling.txt           |

    # Upstream #18819: a link that stays inside the project still saves through it.
    @mc
    Scenario: A save through a link that stays inside the project is written
      Given "docs" in "shop" is a link to its folder "notes"
      When a client writes "docs/todo.txt" in "shop"
      Then "notes/todo.txt" exists with the written contents

    # Upstream #34530: file metadata lookups could probe the server's own state database or
    # secrets directory when they sat inside a project tree.
    @mc @priority-high
    Scenario: File metadata lookups refuse to disclose the MC's own state files
      Given the MC's secrets directory or state database sits under a path requested for metadata
      When a client asks for metadata on that path
      Then the MC returns nothing for it

    # hal-c2#3163: git named the MC's own state files, and stored and committed them, when
    # the MC's directories sat inside a project's repository.
    @mc @priority-high
    Scenario: Git status, diffs, commits and checkpoints leave out the MC's own state files
      Given the MC keeps its state in a folder of the repository of "shop"
      When a client reviews the changes of "shop" and commits everything
      Then the MC names, shows and commits none of its state files
      And the user's own files of the same names are listed, shown and committed
      And a checkpoint of "shop" holds none of the MC's state files, and restoring it leaves them as they are

    # hal-c2#3833: the checkpoints an MC from before hal-c2#3163 made held those files.
    @mc @priority-high
    Scenario: Checkpoints an older version made lose the MC's own state files
      Given the MC keeps its state in a folder of the repository of "shop"
      And an older version saved the files of a turn in "shop"
      When the updated MC looks through old checkpoints
      Then git finds none of the MC's state files from the checkpoints of "shop"

    @mc @priority-high
    Scenario: A checkpoint that lost the MC's own state files still restores the user's
      Given the MC keeps its state in a folder of the repository of "shop"
      And an older version saved the files of a turn in "shop"
      When the updated MC looks through old checkpoints
      Then restoring the turn brings back the user's own files of the same names

    @mc @priority-high
    Scenario: The user is told once that old checkpoints held the access token
      Given the MC keeps its state in a folder of the repository of "shop"
      And an older version saved the files of a turn in "shop"
      When the updated MC looks through old checkpoints
      Then the thread says once that old checkpoints of "shop" held the access token, and how to replace it

    @mc
    Scenario: Checkpoints an older version made without the MC's state files stay as they are
      Given an older version saved the files of a turn in "shop"
      When the updated MC looks through old checkpoints
      Then the turn in "shop" keeps the checkpoint it had
      And the thread says nothing of old checkpoints

    # hal-c2#3834: an MC run with a scratch home inside a project. Another MC knows it by the
    # marker each MC leaves in its folders when it starts.
    @mc @priority-high
    Scenario: Git status, diffs, commits and checkpoints leave out the state files of another MC
      Given another MC has started with its home in a folder of the repository of "shop"
      When a client reviews the changes of "shop" and commits everything
      Then the MC names, shows and commits none of the other MC's state files
      And the user's own files of the same names are listed, shown and committed
      And the commit says which folder it left out as another MC's
      And a client can neither read the other MC's state files nor find them in a listing of "shop"
      And a checkpoint of "shop" holds none of the other MC's state files, and restoring it leaves them as they are

    # Anyone can write a marker: an agent, or whoever made a repository the user cloned.
    @mc @priority-high
    Scenario Outline: A folder marked as an MC's hides nothing of a project git has files of there
      Given the folder "lib" of "shop" is marked as an MC's, and git tracks <tracked>
      And the user has a new file "lib/new.ts" in "shop"
      When a client reviews the changes of "shop" and commits everything
      Then "lib/new.ts" is listed, shown and committed
      And a client can read "lib/new.ts" in "shop"

      Examples:
        | tracked                |
        | the marker             |
        | another file beside it |

    # hal-c2#3841: git calls the submodule changed, and there is nothing in it to commit.
    @mc @priority-high
    Scenario: A submodule with nothing but the MC's own state files changed is unchanged
      Given the MC keeps its state in a folder of the submodule "vendor/lib" of "shop"
      When a client reviews the changes of "shop" and commits everything
      Then "vendor/lib" is neither listed, shown nor committed
      And a checkpoint of "shop" has "vendor/lib" as it was before the MC's state was there

    @mc @priority-high
    Scenario Outline: A submodule the user changed too is still listed as changed
      Given the MC keeps its state in a folder of the submodule "vendor/lib" of "shop"
      And the submodule "vendor/lib" of "shop" also has <change>
      When a client reviews the changes of "shop"
      Then "vendor/lib" is listed as changed, and reviewed as git diffs it

      Examples:
        | change                     |
        | a file the user edited     |
        | a new file of the user's   |
        | another commit checked out |

  Rule: Viewing attachments

    # Upstream #33125: Back identifies the media it closes to screen reader users.
    @backlog @desktop @priority-low
    Scenario: Back identifies the media it closes to screen reader users
      Given the user has expanded a video from a thread
      When a screen reader announces how to go back
      Then it identifies the video as what will close

    @desktop @mobile
    Scenario Outline: An attachment opens in a viewer for its kind
      Given the user has attached "<file>" to a draft
      When the user opens the attachment from the draft
      Then it is shown as <shown>

      Examples:
        | file        | shown                                       |
        | receipt.png | an image                                    |
        | notes.md    | rendered Markdown that can switch to source |
        | build.log   | text                                        |
        | invoice.pdf | a document the user can page through        |

    @desktop @mobile @backlog-mobile @priority-low
    Scenario Outline: A text attachment is coloured by the language its name says
      Given the user has attached "<file>" to a draft
      When the user opens the attachment from the draft
      Then its text is shown <shown>

      Examples:
        | file      | shown                  |
        | cart.ts   | coloured as TypeScript |
        | notes.txt | plain                  |

    # Upstream #29360: an Office file, archive or SQLite database labelled "binary/octet-stream" or
    # "application/unknown" said "No preview for this file"; only "application/octet-stream" fell back
    # to the file's name.
    @backlog @desktop @priority-low
    Scenario Outline: An attachment of a generic file type is previewed by its name
      Given the user has attached "<file>" of type "<type>" to a draft
      When the user opens the attachment from the draft
      Then it is previewed as the kind its name says

      Examples:
        | file       | type                |
        | plan.docx  | binary/octet-stream |
        | export.zip | application/unknown |
        | shop.sqlite | binary/octet-stream |

    @desktop @mobile
    Scenario: An attachment in a sent message opens in the same viewer
      Given a sent message carries the attachment "invoice.pdf"
      When the user opens the attachment from the conversation
      Then "invoice.pdf" is shown as a document from the environment

    @desktop @mobile
    Scenario: Images in the conversation open large and can be stepped through
      Given a message carries three images
      When the user opens the second image
      Then it is shown large
      And the user can step to the previous and next image

    @desktop
    Scenario: A large image says which of the images it is
      Given a message carries three images
      When the user opens the second image
      Then its name is shown with "(2/3)"

    @desktop
    Scenario: Stepping past the last image comes back to the first
      Given a message carries three images and the user opened the third
      When the user steps to the next image
      Then the first image is shown
      When the user steps to the previous image
      Then the third image is shown

    @desktop
    Scenario: A single image has nothing to step through
      Given a message carries one image
      When the user opens it
      Then no previous or next image is offered
      And the arrow keys do nothing

    @desktop
    Scenario: The arrow keys step through the images
      Given a message carries three images and the user opened the second
      When the user presses the right arrow key
      Then the third image is shown
      When the user presses the left arrow key twice
      Then the first image is shown

    @desktop
    Scenario Outline: A large image is zoomed with the pointer
      Given the user opened an image that fits the window
      When the user <acts>
      Then the image is <result>

      Examples:
        | acts                                          | result                                          |
        | clicks the image                              | zoomed to twice its fitted size                 |
        | clicks the image again                        | back to its fitted size                         |
        | turns the wheel up over a point               | zoomed in around that point                     |
        | turns the wheel down at its fitted size       | left at its fitted size                         |
        | pinches or holds Control and turns the wheel  | zoomed faster than the wheel alone              |

    @desktop
    Scenario: A large image cannot be zoomed beyond eight times its fitted size
      Given the user opened an image that fits the window
      When the user zooms in as far as it will go
      Then the image is eight times its fitted size
      And zooming further changes nothing

    @desktop
    Scenario Outline: A large image is zoomed with the keyboard
      Given the user opened an image with focus on it
      When the user presses <key> in the viewer
      Then the image <result>

      Examples:
        | key           | result                                      |
        | Enter         | zooms to twice its fitted size or returns   |
        | Space         | zooms to twice its fitted size or returns   |
        | plus          | zooms in one step                           |
        | minus         | zooms out one step                          |
        | 0             | returns to its fitted size                  |

    @desktop
    Scenario: A zoomed image is dragged to look around
      Given the user zoomed an opened image
      When the user drags it with the mouse
      Then the part of the image shown moves with the pointer
      And letting go does not zoom the image back out

    @desktop
    Scenario: The arrow keys look around a zoomed image and step through images otherwise
      Given a message carries three images and the user opened the second
      When the user zooms in and presses the right arrow key
      Then the zoomed image moves to show more to its right
      When the user returns the image to its fitted size and presses the right arrow key
      Then the third image is shown

    @desktop
    Scenario: Stepping to another image starts at its fitted size
      Given a message carries three images and the user zoomed the second
      When the user steps to the next image
      Then the third image is shown at its fitted size

    @desktop
    Scenario: The zoom is announced
      Given the user opened an image
      When the user zooms to twice its fitted size
      Then "200% zoom" is announced to assistive technology

    @desktop
    Scenario Outline: A large image or video is closed from where the user is
      Given the user opened an image from the conversation
      When the user <closes>
      Then the viewer closes
      And focus returns to what the user opened it from

      Examples:
        | closes                           |
        | presses Escape in the viewer     |
        | clicks beside the image          |
        | uses the close button            |

    @desktop
    Scenario: Escape closes a menu of the viewer before the viewer
      Given the user opened an image and right-clicked it to open its menu
      When the user presses Escape in the viewer
      Then the viewer's menu closes
      And the image is still open

    @desktop
    Scenario Outline: A large image that cannot be loaded says so
      Given the user opened an image whose picture cannot be loaded and <original>
      Then the viewer says "<message>"

      Examples:
        | original                                      | message                                                   |
        | that has an address on the web                | This image could not be loaded.                           |
        | that has no address on the web                | Image unavailable. The file may have been moved or deleted. |

    @desktop
    Scenario: A large image that cannot be loaded offers its original
      Given the user opened an image whose picture cannot be loaded
      And the image has an address on the web
      Then the viewer offers to open the original

    @desktop
    Scenario: A large video starts playing
      Given a message carries a video
      When the user opens the video
      Then it starts playing in the viewer

    @desktop
    Scenario: The arrow keys belong to a video that has focus
      Given a message carries a video and an image and the user opened the video
      When the user presses the right arrow key with focus on the video
      Then the key is left to the video and the viewer stays on the video

    @desktop
    Scenario: A Snap Shot's text is read in the large view and the picture comes back
      Given the user opened a Snap Shot that has accessibility data
      When the user chooses to show its extracted text
      Then the text takes the picture's place
      When the user chooses to show the screenshot
      Then the picture is shown again

    @desktop
    Scenario Outline: A Snap Shot offers the form of what it captured
      Given the user opened a Snap Shot whose accessibility data is <format>
      Then the control to see it reads "<label>"

      Examples:
        | format | label                    |
        | text   | Show extracted text      |
        | JSON   | Show accessibility JSON  |

    @desktop @mobile
    Scenario: An attachment is shown as it was captured, not as the project's file of that name
      Given the user attached "src/app.ts" and has since changed the project's "src/app.ts"
      When the user opens the attachment
      Then the captured contents are shown

    @desktop
    Scenario: An attachment can be removed from the draft while it is open
      Given the user is viewing an attachment of a draft
      When the user removes it
      Then the viewer closes and the attachment leaves the draft

    @desktop @mobile
    Scenario: An attachment can be saved to this device
      Given the user is viewing an attachment of a sent message
      When the user saves it
      Then the file is downloaded under its own name

    @desktop @mobile
    Scenario Outline: An attachment that cannot be fetched says why and can be retried
      Given <state>
      When the user opens the attachment
      Then the user is told "<message>"
      When the environment is reachable again and the user retries
      Then the attachment is shown

      Examples:
        | state                                         | message                                  |
        | the attachment's environment is unreachable   | Reconnect to the environment and try again. |
        | the environment no longer has the attachment  | The attachment is unavailable.           |

    @desktop
    Scenario: A save goes on after the viewer closes
      Given the user is viewing an attachment of a sent message
      When the user saves it and closes the viewer before it has downloaded
      Then the file is downloaded under its own name

    @desktop
    Scenario: A web page in a draft shows its source
      Given the user has attached "page.html" to a draft
      When the user switches to its source
      Then the source of the draft's page is shown

    @desktop
    Scenario: A draft's attachment that failed to load can be tried again
      Given the user has attached "build.log" to a draft
      And the attachment fails to load
      When the user tries it again
      Then it is shown as text

    @desktop
    Scenario: A failed save of an attachment is reported
      Given the user is viewing an attachment of a sent message
      And the environment cannot be reached
      When the user saves it
      Then the user is told the file could not be saved with the reason

    @desktop
    Scenario: An attachment opened long ago is fetched with fresh access
      Given the user opened an attachment as a rendered page an hour ago
      When the user switches to its source
      Then the source is shown without the user reconnecting

    # Upstream #39815: an open PDF attachment was loaded again after every command.
    @backlog @desktop
    Scenario: An open attachment is not loaded again while the agent works
      Given the user opened the attached "report.pdf" and scrolled to its fourth page
      When the agent finishes a command
      Then the fourth page stays in view and the document is not loaded again

    @desktop
    Scenario: A page that cannot be read as text can still be shown rendered
      Given the attachment "page.html" is not valid text
      When the user switches to its source
      Then the user is told the source could not be loaded
      When the user switches back to the rendered page
      Then the page is shown

    @desktop
    Scenario Outline: Copying an attachment's text
      Given the user is viewing a text attachment that is <size>
      When the user copies it
      Then the copy is <copied>

      Examples:
        | size                    | copied                                        |
        | within the preview limit | all of its text                              |
        | over the preview limit  | only the part shown, and the action says so   |

  Rule: A preview that fails says what it tried

  @shared @backlog-desktop @backlog-mobile
  Scenario: A file that cannot be previewed names the path that was tried
    Given a document links to "devices.md", which does not exist in the project
    When the user opens the link
    Then the preview says the file could not be read
    And it shows the path that was tried and the workspace folder it was looked up in
    And it does not show the platform's raw error

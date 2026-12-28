# Sources:
#   https://github.com/pingdotgg/t3code/pull/36276
#   https://github.com/pingdotgg/t3code/pull/29828
#   apps/web/src/components/Sidebar.tsx (SidebarDraftBlock, SidebarDraftRow: which drafts are
#   listed, the open draft's frozen row, newest first, the row's preview)
#   apps/web/src/composerDraftStore.ts (composerDraftHasUserContent)
#   apps/desktop-qt/src/native/DraftController.cpp (the desktop's drafts: start, open, delete, promote, keep)
#   apps/desktop-qt/src/native/SidebarController.cpp (which drafts the sidebar lists)
#   apps/desktop-qt/src/native/ComposerController.cpp (a draft's first send promotes it; draftPreview)
#   packages/qml/HalC2/Bricks/Sidebar.qml (draft rows and their menu)
#   packages/qml/HalC2/Bricks/ThreadView.qml (the draft's opening line picks its project)
#   apps/web/src/components/chat/DraftHeroHeadline.tsx (the project picker in the headline)
#   apps/desktop-qt/tests/native/tst_Features.cpp (runs these scenarios against a fake MC)
#   navigation/landing.feature owns the draft a window with no thread lands on, which is here
#   from the start: the window opens on a draft in "proj-1".
#   threads/creating.feature owns what a new thread is; this file owns how the desktop keeps
#   its drafts.
#   https://github.com/pingdotgg/t3code/pull/35406

Feature: Drafts on the desktop
  A new thread is a draft until its first message is sent. The desktop keeps its drafts on
  this machine, one per project folder, and opens them. The sidebar lists, at its top, the
  drafts the user has put something in, so an interrupted new thread stays one click away;
  an empty draft is not listed. The draft's text is kept with the draft.

  Background:
    Given the time is "2026-09-23T10:00:00Z"
    And the desktop's MC "mc-a" serves the environment "env-a"
    And the MC has these threads:
      | id | project | title  | createdAt            |
      | t1 | p1      | First  | 2026-09-23T09:50:00Z |
      | t3 | p2      | Third  | 2026-09-23T09:30:00Z |
    And the MC has the project "p1" titled "proj-1"
    And the MC has the project "p2" titled "proj-2"
    And the desktop shell is connected to its MC

  # Upstream #36276: removing a checkout preserves its open draft.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Removing a checkout preserves its open draft
    Given a grouped project has a draft in one of two checkouts
    When the user removes that checkout from the project
    Then the same prompt is ready to send in the remaining checkout

  Rule: A new thread opens its project's draft

    @desktop
    Scenario: Starting a new thread again reopens the same draft
      Given the user starts a new thread in "proj-1"
      And the user opens "env-a:t1" from the sidebar
      When the user starts a new thread in "proj-1"
      Then the window shows the draft
      And the desktop keeps 1 draft

    @desktop
    Scenario: A project that is gone starts nothing
      When the user starts a new thread in "proj-9"
      Then the window shows a new draft in "proj-1"
      And the desktop keeps 1 draft

  Rule: The sidebar lists the drafts the user has put something in

    @desktop
    Scenario: An empty draft is not listed
      Given the user starts a new thread in "proj-2"
      When the user opens "env-a:t1" from the sidebar
      Then the sidebar lists no drafts
      And the desktop keeps 2 drafts

    @desktop
    Scenario: A draft with text is listed by its first line
      Given the user starts a new thread in "proj-2"
      And the user types "  Fix the build  " into the new thread
      When the user opens "env-a:t1" from the sidebar
      Then the sidebar lists the draft reading "Fix the build"

    @desktop
    Scenario: A draft with only an image is listed by its attachments
      Given the user starts a new thread in "proj-2"
      And the user attaches the image "cart.png"
      When the user opens "env-a:t1" from the sidebar
      Then the sidebar lists the draft reading "1 attachment"

    @desktop
    Scenario: A new draft is not listed while the user writes in it
      Given the user starts a new thread in "proj-2"
      When the user types "Fix the build" into the new thread
      Then the sidebar lists no drafts
      And the sidebar marks the draft as open

    @desktop
    Scenario: The open draft keeps the row it had when the user opened it
      Given the user starts a new thread in "proj-2"
      And the user types "Fix the build" into the new thread
      And the user opens "env-a:t1" from the sidebar
      When the user opens the draft from the sidebar
      And the user types "Fix the tests" into the new thread
      Then the sidebar lists the draft reading "Fix the build"
      And the sidebar marks the draft as open

    @desktop
    Scenario: A draft emptied before leaving it is no longer listed
      Given the user starts a new thread in "proj-2"
      And the user types "Fix the build" into the new thread
      And the user opens "env-a:t1" from the sidebar
      And the user opens the draft from the sidebar
      When the user types "" into the new thread
      And the user opens "env-a:t1" from the sidebar
      Then the sidebar lists no drafts

    @desktop
    Scenario: Another window lists a draft as the user writes in it
      Given the user starts a new thread in "proj-2"
      And the user opens a new window
      When the user types "Fix the build" into the new thread
      Then the new window's sidebar lists the draft reading "Fix the build"
      And the sidebar lists no drafts

    # Upstream #35406: sidebar draft previews showed raw "[Assistant quote](t3-citation://...)"
    # markup instead of the cited assistant text.
    @backlog @desktop
    Scenario: A sidebar draft preview expands assistant citations to plain text
      Given a draft in "proj-1" starts with a cited assistant paragraph followed by "Why beside sum?"
      When the user looks at the draft row in the sidebar
      Then the preview and its accessible label show the quoted text and "Why beside sum?" instead of raw citation link markup

  Rule: A draft's opening line moves it to another project

    @desktop
    Scenario: The draft's opening line offers every project
      Given the user starts a new thread in "proj-1"
      When the user opens the draft's projects at 30, 60
      Then the menu offers the projects "proj-1" and "proj-2" with "proj-1" ticked

    @desktop
    Scenario: Moving a draft to another project brings its text along
      Given the user starts a new thread in "proj-1"
      And the user types "Fix the build" into the new thread
      When the user moves the draft to "proj-2"
      Then the window shows a new draft in "proj-2"
      And the new thread still reads "Fix the build"
      And the composer's caret follows "Fix the build"

    @desktop
    Scenario: A moved draft leaves its attachments where they were added
      Given the user starts a new thread in "proj-1"
      And the user types "Fix the build" into the new thread
      And the user attaches the image "cart.png"
      When the user moves the draft to "proj-2"
      Then the sidebar lists the draft reading "1 attachment"
      And the window shows a new draft in "proj-2"
      And the new thread still reads "Fix the build"
      And the composer lists no attachments
      When the user starts a new thread in "proj-1"
      Then the composer lists the attachment "cart.png"

    @desktop
    Scenario: A draft moved onto a project with its own draft opens that draft
      Given the user starts a new thread in "proj-2"
      And the user types "Ship it" into the new thread
      And the user starts a new thread in "proj-1"
      And the user types "Fix the build" into the new thread
      When the user moves the draft to "proj-2"
      Then the window shows a new draft in "proj-2"
      And the new thread still reads "Ship it"
      And the desktop keeps 2 drafts

  Rule: A draft ends when it is sent or deleted

    @desktop
    Scenario: The draft becomes its thread when the MC creates it
      Given the user starts a new thread in "proj-1"
      When the MC creates the draft's thread
      Then the window shows the draft's thread
      And the sidebar lists no drafts

    @desktop
    Scenario: The draft's menu offers to delete it
      Given the user starts a new thread in "proj-1"
      When the user opens the draft's menu at 30, 60
      Then a menu opens at 30, 60 with:
        | id     | label        |
        | delete | Delete draft |

    @desktop
    Scenario: Deleting the open draft lands on a new thread
      Given the user starts a new thread in "proj-2"
      And the user opens the draft's menu at 30, 60
      When the user picks "delete"
      Then the menu closes
      And the window shows a new draft in "proj-1"
      And the desktop keeps 1 draft

    @desktop
    Scenario: Dismissing the draft's menu keeps the draft
      Given the user starts a new thread in "proj-1"
      And the user opens the draft's menu at 30, 60
      When the user dismisses the menu
      Then the menu closes
      And the desktop keeps the draft

    @desktop
    Scenario: A draft whose project the MC removes goes with it
      Given the user starts a new thread in "proj-1"
      When the MC removes the project "p1"
      Then the window shows a new draft in "proj-2"
      And the desktop keeps 1 draft

  Rule: Drafts stay on this machine

    @desktop
    Scenario: Drafts are still there after a restart
      Given the user starts a new thread in "proj-1"
      And the user types "Fix the build" into the new thread
      When the desktop quits and starts again
      And the desktop shell is connected to its MC
      Then the window shows the draft
      And the sidebar lists the draft reading "Fix the build"
      And the composer offers the new thread's text "Fix the build"

    # Upstream #29828: drafts saved by an older version kept model picks in a form the loader
    # could not read, so loading failed and the next edit wrote empty drafts over every draft.
    @backlog @desktop @priority-high
    Scenario: A draft whose saved model pick cannot be read keeps its text
      Given the desktop saved the draft "Fix the build" in "proj-1" with a model pick in a form it no longer reads
      When the desktop quits and starts again
      Then the sidebar lists the draft reading "Fix the build"
      And only the model pick it could not read is forgotten
      And the user's other drafts are still there

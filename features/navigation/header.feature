# Sources:
#   https://github.com/pingdotgg/t3code/pull/19721
#   https://github.com/pingdotgg/t3code/pull/21167
#   https://github.com/pingdotgg/t3code/pull/16666
#   apps/desktop-qt/src/native/WorkspaceController.cpp (the header and context strip from the MC)
#   apps/desktop-qt/src/native/ShellStore.cpp (the thread and project rows it reads)
#   apps/desktop-qt/src/native/DraftController.cpp (the draft a window with no thread lands on)
#   packages/qml/HalC2/Bricks/Workspace.qml (the header: title, rename, editor, actions)
#   packages/qml/HalC2/Bricks/Composer.qml (the context strip: checkout, machine, branch)
#   apps/web/src/hooks/useRenameThread.ts
#   apps/web/src/components/BranchToolbar.logic.ts (mode, branch and machine rules)
#   apps/desktop-qt/src/ShellBridge.cpp (openExternal: the system browser)
#   apps/desktop-qt/tests/native/tst_Features.cpp (runs these scenarios against a fake MC)
#   navigation/layout.feature owns the header's place in the window; threads/titles.feature,
#   source-control/refs-and-branches.feature and files/project-scripts-and-actions.feature own
#   what its controls do.
#   https://github.com/pingdotgg/t3code/pull/35045

Feature: The thread's header on the desktop
  The header over a thread and the strip under its composer come from the MC: the thread and
  its project are the MC's rows, the branch its checkout's status, the editors its machine's.
  A thread on another machine of the cluster has its header too.

  Background:
    Given a connected environment with a thread in the git project "shop" on the branch "feature/tax"

  @desktop
  Scenario: The header opens the checkout's pull request in the browser
    Given the checkout's pull request is "https://github.com/acme/shop/pull/7"
    When the user opens the pull request from the header
    Then the browser opens "https://github.com/acme/shop/pull/7"

  @backlog @desktop
  Scenario: A child thread's header leads back to its parent
    Given the thread was started by the thread "Plan checkout"
    When the user chooses "Plan checkout" in the thread's header
    Then "Plan checkout" opens
    And when the header is short of room the parent is shortened to an ellipsis that still opens it and shows its full title on hover

  # Upstream #19721: a thread started with No project says so in its header.
  @backlog @desktop @priority-low
  Scenario: A thread started without a project says "No project" in its header
    Given the user started a thread with "No project"
    When the folder behind it is given a name
    Then the thread's header still says "No project"

  @desktop
  Scenario: Leaving the thread lands on a new draft in the most recent project
    When the user leaves the thread
    Then the header shows a new thread in "shop"

  @desktop
  Scenario: Opening the thread without picking uses the first editor the machine has
    Given the environment has the editors "VS Code" and "Zed"
    When the user opens the thread in their editor
    Then "VS Code" opens "/work/shop"

  @desktop
  Scenario: Renaming from the thread list starts editing the title in the header
    Given the MC has the thread "t2" titled "Cart totals" in "shop"
    When the user picks Rename for "env-a:t2" in the thread list
    And the user goes to "env-a:t2"
    Then the header starts editing the title of "env-a:t2"

  @desktop
  Scenario: A new thread can run on another machine's checkout of the project
    Given the MC is clustered with "mc-b", which serves "env-b"
    And "env-b" has a checkout of "shop" at "/srv/shop"
    And the user is writing the first message of a new thread in "shop"
    Then "env-b" is offered to run the new thread on
    When the user runs the new thread on "env-b"
    Then the new thread will start on "env-b" in "/srv/shop"
    When the user runs the new thread on "env-a"
    Then the new thread will start on "env-a" in "/work/shop"

  @desktop
  Scenario: A thread on another machine of the cluster has its header
    Given the MC is clustered with "mc-c", which serves "env-c"
    And "env-c" has the thread "t7" titled "Deploy" in "ops" on the branch "main"
    When the user goes to "env-c:t7"
    Then the header shows the thread "Deploy" in "ops" on "main"

  @desktop
  Scenario: The header of a thread on another machine lists this computer's editors
    Given the environment has the editors "VS Code" and "Zed"
    And the MC is clustered with "mc-c", which serves "env-c"
    And "env-c" has the editors "Cursor" and "Zed"
    And "env-c" has the thread "t7" titled "Deploy" in "ops" on the branch "main"
    When the user goes to "env-c:t7"
    Then the header lists the editors "VS Code" and "Zed"

  @desktop
  Scenario: The header of a thread on another machine says so while that machine is offline
    Given the MC is clustered with "mc-c", which serves "env-c"
    And "env-c" has the thread "t7" titled "Deploy" in "ops" on the branch "main"
    And the user goes to "env-c:t7"
    When "env-c" becomes unreachable
    Then the header says the thread is offline
    And the header shows the thread "Deploy" in "ops" on "main"
    When "env-c" is reachable again
    Then the header no longer says the thread is offline

  @desktop @backlog-desktop @priority-low
  Scenario Outline: Icon-only buttons name themselves on hover
    When the user hovers the <button> button
    Then a tooltip reads <name>

    Examples:
      | button               | name                    |
      | new thread in project | "New thread in project" |
      | terminal toggle      | "Show terminal"         |
      | thread details       | "Show thread details"   |
      | panel                | "Open panel"            |
      | sidebar settings     | "Settings"              |
      | sidebar pull requests | "Pull requests"        |
      | sidebar usage        | "Usage"                 |
      | row snooze           | "Snooze"                |
      | row settle           | "Settle"                |
      | Open menu            | "More Open options"     |

  # Upstream #21167: composer host and workspace tooltips show their shortcuts
  @backlog @desktop @priority-low
  Scenario: The machine and workspace pickers name their shortcuts on hover
    When the user points at the composer's machine picker or its workspace picker
    Then its tooltip names the keyboard shortcut that opens it, as the model picker's does

  # Upstream #35045: icon-only controls in the thread header and Thread details card showed no
  # tooltip on hover; Git quick action, Git action options, Open in editor, Choose editor and
  # Script actions now name themselves on hover.
  @backlog @desktop @priority-low
  Scenario Outline: Icon-only controls in the header and Thread details card show their name on hover
    Given a thread is open in a project with an editor and project scripts configured
    When the user hovers over the "<control>" icon button
    Then a tooltip shows "<control>"

    Examples:
      | control            |
      | Git quick action   |
      | Git action options |
      | Open in editor     |
      | Choose editor      |
      | Script actions     |

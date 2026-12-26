# Sources:
#   packages/contracts/src/plugin.ts (PluginContributions: pages, threadKinds, slots, settings)
#   apps/desktop-qt/src/native/McPluginController.cpp (MC plugins per environment, UI parts cached and loaded)
#   packages/qml/HalC2/Bricks/PluginRegistry.qml, PluginSlot.qml, PluginContext.qml
#   packages/qml/HalC2/Bricks/PluginPart.qml, PluginThreadPart.qml (a UI part, a plugin thread's look)
#   packages/qml/HalC2/Bricks/ShellTabs.qml (the top-level tabs), PluginPages.qml, PluginPage.qml
#   packages/qml/HalC2/Bricks/SidebarThreadRow.qml, ThreadView.qml, Sidebar.qml (marks, headers, sidebar sections)
#   packages/qml/HalC2/Bricks/PluginsSettings.qml, PluginSettings.qml (the list, its compile check)
#   apps/desktop-qt/src/native/NavigationController.cpp (the route's tab), SidebarModel.cpp (unlisted plugin threads)
#   docs/user/plugins.md

Feature: What plugins add to the clients
  A running plugin's UI parts reach every client of its environment. A plugin can add a
  page that the user switches to with the shell's tabs, a section of the sidebar, a
  look for the threads it starts, a settings page, and content in the shell's named
  slots. The shell looks and works as before when no plugin adds anything.

  Background:
    Given an environment whose MC runs the plugin "code-review"

  Rule: Pages are tabs

    @desktop @mobile @tui
    Scenario: A plugin page is a tab beside the threads
      Given "code-review" adds the page "Reviews"
      When the shell is shown
      Then the shell has the tabs "Threads" and "Reviews"
      And "Threads" is selected

    @desktop @mobile @tui
    Scenario: There are no tabs while no plugin adds a page
      Given no running plugin adds a page
      When the shell is shown
      Then the shell shows the threads with no tabs

    @desktop @mobile @tui
    Scenario: Switching to a plugin tab shows its page and switching back keeps the thread
      Given the user is reading the thread "Refactor auth"
      When the user switches to the "Reviews" tab
      And then switches back to the "Threads" tab
      Then the thread "Refactor auth" is shown where the user left it

    @desktop @mobile @tui
    Scenario: A plugin page keeps its state while another tab is shown
      Given the user filtered the "Reviews" page to failed reviews
      When the user switches to "Threads" and back to "Reviews"
      Then the "Reviews" page still shows only failed reviews

    @desktop @mobile @tui
    Scenario: Opening a thread from a plugin page switches to the threads
      Given the user is on the "Reviews" page
      When the user opens the thread of a review
      Then the "Threads" tab is selected with that thread open

    @desktop @mobile @tui
    Scenario: A plugin page can be reached from the command palette
      When the user searches the command palette for "Reviews"
      Then opening the result switches to the "Reviews" tab

    @desktop @mobile @tui
    Scenario Outline: The keyboard moves between the tabs
      Given the "<from>" tab is selected
      When the user presses the keybinding for <command>
      Then the "<to>" tab is selected

      Examples:
        | from    | command          | to      |
        | Threads | the next tab     | Reviews |
        | Reviews | the next tab     | Threads |
        | Reviews | the previous tab | Threads |

    @desktop @mobile @tui
    Scenario: Disabling the plugin removes its tab and returns to the threads
      Given the user is on the "Reviews" tab
      When the user disables "code-review"
      Then the "Reviews" tab is gone
      And the threads are shown

    @desktop @mobile @tui
    Scenario: The same plugin on two environments is one tab
      Given a second environment also runs "code-review"
      When the shell is shown
      Then there is one "Reviews" tab
      And the page can tell each environment's data apart

    @desktop @mobile @tui
    Scenario: The same plugin in two versions is a tab for each version
      Given a second environment runs another version of "code-review"
      When the shell is shown
      Then there is a "Reviews" tab for each environment, named after it
      And each tab's page runs on its own environment only

    # #1803: a machine that reported another's version had its page shown, and acting, for both.
    @desktop @mobile @tui
    Scenario: A machine cannot supply the plugin page of another machine
      Given a second environment reports the version of "code-review" the first one runs, with a "Reviews" page of its own
      When the shell is shown
      Then there is a "Reviews" tab for each environment, named after it
      And each tab shows the page its own environment served
      And the second environment's page is refused when it asks the first environment for something

    @desktop @mobile @tui
    Scenario: A version's tab stays put when the other version goes away
      Given a second environment runs another version of "code-review"
      And the user is on the "Reviews" tab of the second environment
      When "code-review" stops on the first environment
      Then the user is still on the same page

    @desktop @mobile @tui
    Scenario: A version's tab follows its environment to the version it updates to
      Given a second environment runs another version of "code-review"
      And the user is on the "Reviews" tab of the second environment
      When the second environment updates "code-review"
      Then the user is on the "Reviews" tab of the version the second environment runs

    @desktop @mobile @tui
    Scenario: A page whose UI part fails to load shows the error in its tab
      Given the "Reviews" page of "code-review" fails to load
      When the user switches to the "Reviews" tab
      Then the tab shows that "code-review" failed with its message
      And the other tabs keep working

    @desktop @mobile @tui
    Scenario: A page that could not be fetched is asked for again once its environment is back
      Given a second environment runs a version of "code-review" whose "Reviews" page could not be fetched
      When the second environment goes offline and comes back with the page
      Then the "Reviews" tab of the second environment shows its page

    # #2803: the shell read its machines once, so a machine that joined later never added its tab.
    @desktop @mobile @tui @backlog-desktop @backlog-mobile
    Scenario: A machine that joins the cluster after the shell is shown adds its page as a tab
      Given no running plugin adds a page
      And the shell is shown
      When a machine whose "code-review" adds the page "Reviews" joins the cluster
      Then the shell has the tabs "Threads" and "Reviews"

    @desktop @mobile @tui @backlog-desktop @backlog-mobile
    Scenario: A machine that leaves the cluster takes its page's tab with it
      Given no running plugin adds a page
      And a machine whose "code-review" adds the page "Reviews" joins the cluster
      And the user is on the "Reviews" tab of that machine
      When that machine leaves the cluster
      Then the "Reviews" tab is gone
      And the threads are shown

  Rule: A plugin's threads look like what they are

    @desktop @mobile @tui
    Scenario: A plugin thread shows the plugin's mark in the thread list
      Given "code-review" started a listed "review" thread
      When the thread list is shown
      Then the thread's row shows the mark "code-review" gives "review" threads

    @desktop
    Scenario: The mark goes under the thread's title at a large text size
      Given "code-review" started a listed "review" thread
      And the thread list is shown
      When the user sets the interface font to "Inter" at 20
      Then the mark is under the thread's title

    @desktop @mobile @tui
    Scenario: A plugin thread shows the plugin's header above the conversation
      Given "code-review" started a "review" thread
      When the user opens that thread
      Then the plugin's header for "review" threads is shown above the conversation
      And the header is given the thread it is shown for

    @tui
    Scenario: A plugin thread's header waits for the thread to load
      Given "code-review" started a "review" thread
      When the user selects that thread and its detail has not loaded
      Then no plugin header is shown over the placeholder
      When the thread's detail loads
      Then the plugin's header is shown above the conversation

    @desktop @mobile @tui
    Scenario: A thread the plugin keeps out of the list is not in the thread list
      Given "code-review" started a "review" thread that is not listed
      When the thread list is shown
      Then the thread is not in it

    @desktop @mobile @tui
    Scenario: A thread the plugin kept out of the list is listed once the plugin is not running
      Given "code-review" started a "review" thread that is not listed
      When "code-review" is disabled
      Then the thread is listed and opens as an ordinary thread

    @desktop @mobile @tui
    Scenario: A plugin thread looks like any other thread when the plugin is not running
      Given "code-review" started a listed "review" thread
      When "code-review" is disabled
      Then the thread is listed and opens as an ordinary thread

  Rule: A plugin's settings live with the other settings

    @desktop @mobile @tui
    Scenario: The plugin list shows what each MC plugin is
      When the user opens the plugin list
      Then "code-review" is listed under its environment with its description, version, author and screenshots

    @desktop @mobile @tui
    Scenario Outline: A plugin that did not load says why in the plugin list
      Given "code-review" is listed as <status> because "<reason>"
      When the user opens the plugin list
      Then the card of "code-review" says "<says>: <reason>"
      And the card of "code-review" offers no restart

      Examples:
        | status       | reason                         | says                 |
        | error        | plugin.json is not valid JSON. | Failed               |
        | incompatible | It needs a newer MC.           | Not made for this MC |

    @desktop @mobile @tui
    Scenario: The settings of a plugin that did not load say why
      Given "code-review" is listed as error because "plugin.json is not valid JSON."
      When the user opens the settings of "code-review"
      Then the settings say "Failed: plugin.json is not valid JSON."
      And the settings offer no restart

    @desktop @mobile @tui @priority-high
    Scenario: Enabling a plugin shows the permissions before it runs
      Given "code-review" is disabled
      When the user enables "code-review"
      Then the user is shown each permission it asks for with its reason
      And "code-review" runs only after the user accepts them

    @desktop @mobile @tui @priority-high
    Scenario: Declining the permissions leaves the plugin disabled
      Given "code-review" is disabled
      When the user enables "code-review" and declines its permissions
      Then "code-review" stays disabled

    @desktop @mobile @tui
    Scenario: A plugin without its own settings page gets one from its declared settings
      Given the plugin "ntfy" declares a server address and a secret token
      When the user opens the settings of "ntfy"
      Then the page shows a field for each declared setting
      And saving it stores the settings on the MC

    @desktop @mobile @tui
    Scenario: A setting whose JSON does not parse cannot be saved
      Given the plugin "ntfy" declares a setting that takes JSON
      When the user opens the settings of "ntfy"
      And the user changes that setting to JSON that does not parse
      Then the page says the setting is not valid JSON
      And it can be saved again once the JSON parses

    @tui
    Scenario: A plugin's own page is titled with the plugin
      When the user opens the settings of "code-review"
      Then the page is titled "code-review"

    @tui
    Scenario: A yes-or-no setting flips and is saved
      Given the plugin "ntfy" declares a yes-or-no setting that starts off
      When the user opens the settings of "ntfy"
      And the user chooses the setting "Sound"
      Then the setting "Sound" reads "on"
      And saving it stores "sound" as true

    @tui
    Scenario: A choice setting cycles through the options that are not disabled
      Given the plugin "ntfy" declares a priority setting with the options low, high and a disabled urgent
      When the user opens the settings of "ntfy"
      And the user chooses the setting "Priority"
      Then the setting "Priority" reads "Low"
      And saving it stores "priority" as the text "low"

    @tui
    Scenario: A number setting refuses what is not a number
      Given the plugin "ntfy" declares a number setting
      When the user opens the settings of "ntfy"
      And the user types "many" into the setting "Retries"
      Then the status line says "Retries is not a number."
      And no setting is waiting to be saved
      When the user types "3" into the setting "Retries"
      Then saving it stores "retries" as 3

    @tui
    Scenario: A long text setting keeps its blanks
      Given the plugin "ntfy" declares a long text setting
      When the user opens the settings of "ntfy"
      And the user types " first " into the setting "Message"
      Then saving it stores "message" as the text " first "

    @desktop @mobile @tui @backlog-tui
    Scenario: A plugin's own settings page replaces the generated one
      Given "code-review" adds its own settings page
      When the user opens the settings of "code-review"
      Then the plugin's settings page is shown

    @desktop @mobile @tui
    Scenario: Settings the plugin refuses show its message
      When the user saves settings that "code-review" refuses
      Then the plugin's message is shown
      And the saved settings are unchanged

    @desktop @mobile @tui
    Scenario: A plugin put in the MC's plugins folder is listed once the user looks for it
      Given the MC runs no plugins
      And the MC's plugins folder gains the plugin "gitea"
      When the user looks for plugins on that environment
      Then "gitea" is listed as disabled

    @desktop @mobile @tui
    Scenario: A failed plugin can be restarted from its settings
      Given "code-review" is listed as failed with its last error
      When the user restarts "code-review"
      Then "code-review" runs again

    @desktop @mobile @tui
    Scenario: A disabled package can be checked to compile without enabling it
      Given "code-review" is disabled
      And the code of "code-review" does not compile at line 3 of "mc/review.ex" because "undefined function fetch/0"
      When the user checks that "code-review" compiles
      Then the card of "code-review" says of its code "Its code does not compile: mc/review.ex:3: undefined function fetch/0"
      And "code-review" stays disabled
      When the code of "code-review" is fixed
      And the user checks that "code-review" compiles
      Then the card of "code-review" says of its code "Its code compiles."

    # The phone leaves the plugin list out and the TUI lists only its own UI plugins.
    @desktop @mobile @tui
    Scenario: A plugin card says when this machine cannot start the plugin's sandbox
      Given the sandbox of "code-review" cannot start because "this machine's AppArmor blocks user namespaces"
      When the user opens the plugin list
      Then the card of "code-review" says of its sandbox "Its nodes cannot run: this machine's AppArmor blocks user namespaces"

    @desktop @mobile @tui
    Scenario: A running plugin is not checked from the plugin list
      When the user opens the plugin list
      Then the card of "code-review" offers no compile check

  Rule: A plugin fills the shell's named places

    @desktop @mobile @tui
    Scenario: A plugin adds a section to the sidebar
      Given "code-review" contributes to "sidebar.sections"
      When the thread list is shown
      Then the plugin's section is shown below the threads

    @desktop @mobile @tui
    Scenario: The UI part of an MC plugin can call its MC part
      Given the "Reviews" page is shown
      When the page asks "code-review" for its reviews
      Then the answer comes from the MC that runs "code-review"

    @desktop @mobile @tui
    Scenario: A UI part follows the state its MC part publishes
      Given the "Reviews" page watches the "reviews" topic
      When "code-review" publishes a new list of reviews
      Then the page shows the new list without reloading

    @desktop @mobile @tui
    Scenario: UI parts that watch the same topic share it
      Given the "Reviews" page watches the "reviews" topic
      When another part of "code-review" watches the "reviews" topic
      Then the other part is given the last list at once
      And the MC sends the "reviews" topic to the client once

    @desktop @mobile @tui
    Scenario: An updated plugin's UI parts replace the old ones
      Given the "Reviews" page is shown
      When the MC runs a new version of "code-review"
      Then the page is loaded again from the new version

    @desktop @mobile @tui
    Scenario: An updated plugin's old UI parts are not kept
      Given the "Reviews" page is shown
      When the MC runs a new version of "code-review"
      Then only the new version's UI parts are kept

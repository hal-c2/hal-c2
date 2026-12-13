# Sources:
#   apps/desktop-ljos/qml/Main.qml (a ShellLoader: the user's shell.ljos or shell.qml, else DefaultShell built ahead)
#   ljos-ui docs/DIALECT.md §4.23 (`.ljos` is Ljós's API, `.qml` Qt's QML; a run reads the `.ljos` of the two)
#   apps/desktop-ljos/shell/src/runtime.rs (the user's shell, its error and its fallback, from the ShellLoader)
#   apps/desktop-ljos/shell/src/main.rs (the shell's QML built ahead, the user's files over it while it runs)
#   apps/desktop-ljos/shell/build.rs, src/assets.rs (the fonts, pictures and models beside the QML, built in)
#   apps/desktop-ljos/shell/tests/features (runs these scenarios against a fake MC)
#   Shared domain: navigation/layout.feature has the user's shell layout on every desktop.

Feature: The desktop's shell layout follows the user's file while it runs
  The HAL-C2 home may hold the user's own shell layout (`shell.qml`, or `shell.ljos` in Ljós's
  API). The desktop shows it in
  place of the built-in layout, and follows the file while it runs: a saved change is applied to
  the window with what the window holds kept, a change that does not load leaves the layout shown
  and says why, and removing the file gives the window back to the built-in layout, working as it
  does at start. The built-in layout is built with the app, with the fonts, pictures and models
  it loads, so a start without the user's file compiles no QML and finds every file it loads.

  Background:
    Given the desktop's MC "mc-a" serves the environment "env-a"
    And the MC has these threads:
      | id | project | title |
      | t1 | p1      | One   |
    And the MC has the project "p1" titled "proj-1"

  Rule: The user's shell layout follows its file while the app runs

    @desktop
    Scenario: A shell layout change applies without restarting, with what the window holds kept
      Given the app is using the user's own shell layout
      And the user has typed "half a thought" without sending it
      And the user has scrolled down to read further
      When the user saves a change to their shell layout
      Then the window shows the change
      And what the user typed still reads "half a thought"
      And the user is still as far down as they had read
      And the window was not opened again

    @desktop
    Scenario: A shell layout change that does not load leaves the layout shown and says why
      Given the app is using the user's own shell layout
      When the user saves a change to their shell layout that does not load
      Then the window still shows the user's layout as it was
      And the shell layout's error is shown to the user
      When the user saves a change to their shell layout that loads
      Then the window shows the change
      And no shell layout error is shown to the user

    @desktop
    Scenario: Removing the user's shell layout gives the window back to the built-in one, working
      Given the app is using the user's own shell layout
      And the user has saved changes to it 5 times
      When the user removes their shell layout
      Then the built-in layout is used
      And the sidebar lists the threads of the MC
      And the window was not opened again
      And no script error was logged

  Rule: The user's shell layout may be written in Ljós's API

    # Waits for the desktop's Ljós pin to move to a rev that compiles `.ljos` (#2400). The app
    # already names `shell.ljos` before `shell.qml` and gives the loader that one.
    @backlog @desktop @blocked
    Scenario: A shell layout in Ljós's API is shown in place of the built-in one
      Given the user's shell layout is written in Ljós's API
      When the app starts
      Then the window shows the user's layout
      And no shell layout error is shown to the user

    # Waits for the same pin (#2400).
    @backlog @desktop @blocked
    Scenario: A shell layout in Ljós's API is used before one in QML beside it
      Given the user has a shell layout in QML
      And the user's shell layout is written in Ljós's API beside it
      When the app starts
      Then the window shows the layout written in Ljós's API

  Rule: The built-in layout is built with the app

    @desktop
    Scenario: The released app starts its built-in layout without compiling it
      Given the HAL-C2 home has no shell layout of the user's
      When the released app starts
      Then the built-in layout is used
      And no QML was compiled while it started

    @desktop
    Scenario: The released app finds every file its built-in layout loads
      Given the HAL-C2 home has no shell layout of the user's
      When the released app starts
      Then the built-in layout is used
      And every file the built-in layout loads besides its QML is there

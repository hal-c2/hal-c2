# Sources:
#   apps/desktop-ljos/shell/src/platform_window.rs (the window's backdrop and transparency)
#   apps/desktop-ljos/shell/src/theme.rs (theme.json's window flags)
#   Apple Human Interface Guidelines, "Accessibility": Reduce Transparency replaces translucent
#     materials with solid ones
#   Proved today by apps/desktop-ljos/shell/src/platform_window.rs's unit test and
#   apps/desktop-ljos/shell/tests/hub/backdrop_prop.rs; no Gherkin step sets the pref yet.

@desktop @backlog-desktop
Feature: Reduce Transparency makes the window solid
  A shell theme can ask for a see-through window with the system's glass or blur behind it.
  When the user turns on Reduce Transparency (macOS) or turns transparency effects off
  (Windows), the window is drawn solid, and it turns see-through again when they turn it back on.

  Scenario: Reduce Transparency takes the window's backdrop away and gives it back
    Given a shell theme that asks for a transparent window with Liquid Glass behind it
    When the user turns on Reduce Transparency
    Then the window is opaque and has no backdrop
    When the user turns Reduce Transparency off
    Then the window is transparent with Liquid Glass behind it again

  Scenario: A theme loaded while Reduce Transparency is on stays solid
    Given the user has Reduce Transparency on
    When the shell theme changes to one that asks for a blurred, transparent window
    Then the window is opaque and has no backdrop

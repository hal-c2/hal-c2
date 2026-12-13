# Sources:
#   apps/desktop-ljos/shell/src/controllers/theme/mod.rs (Themes: the standard look and the system accent)
#   apps/desktop-ljos/shell/src/controllers/theme/color.rs (with_accent)
#   Apple Human Interface Guidelines, "Color": apps follow the accent colour the user picks
#   Proved today by apps/desktop-ljos/shell/tests/hub/theme.rs (the system's accent) and
#   theme_prop.rs; no Gherkin step sets the system's accent yet.

@desktop @backlog-desktop
Feature: The desktop takes the accent picked for the system on a Mac
  On macOS the user picks an accent colour for the whole system in System Settings ▸ Appearance.
  The standard look draws its accent in it, so HAL-C2 matches the other apps. A theme the user
  chose keeps the colours it was made in.

  Scenario: The standard look follows the system's accent
    Given the desktop runs on macOS with the standard look
    When the user picks orange as the system's accent
    Then the accent, focus rings and message actions are drawn in orange
    And text on the accent is solved for orange
    When the system turns dark
    Then they are drawn in the system's dark orange
    When the user picks no accent again
    Then the standard look's own accent comes back

  Scenario: A chosen theme keeps its own accent
    Given the desktop runs on macOS and the user picked orange as the system's accent
    When the user chooses the Grove theme
    Then the accent is Grove's own
    And a theme.json that names an accent is drawn in that accent

  Scenario: Off macOS the standard look keeps its own accent
    Given the desktop runs on Linux or Windows with the standard look
    When the system names an accent
    Then the standard look's own accent is drawn

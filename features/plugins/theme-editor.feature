# Sources:
#   plugins/theme-editor/plugin.json (bundled, on by default, no permissions, no MC code)
#   plugins/theme-editor/ui/ThemeEditorOverlay.qml (the editor in the window.overlays slot)
#   packages/qml/HalC2/Bricks/ShellWindow.qml (the window.overlays slot)
#   packages/qml/HalC2/Bricks/AppearanceSettings.qml (picking in core, editing behind the plugin)
#   apps/desktop-ljos/shell/src/controllers/theme/mod.rs (themeEditor.toggle follows the plugin's window part)
#   apps/desktop-ljos/shell/src/controllers/mc_plugin.rs (slot_ready, filesError, a restart fetches again)
#   packages/qml/HalC2/Bricks/PluginSettings.qml (a part that did not load, and Restart)
#   apps/mobile-qt/src/native/ThemeController.cpp (the same on the phone)
#   apps/server-ex/priv/bundled-plugins.txt (theme-editor ships with every MC)
#   docs/user/theme-editor.md
#
# The editor's own behaviour is in navigation/theme-editor.feature. This file is
# the move itself: the plugin is bundled and on, and core works without it.
# Themes a user made are this device's (its `customThemes`), never the MC's
# settings, so there is no settings migration to run: the plugin is on by
# default because the editor was in core for everyone, and the themes stay
# where they always were, still drawn with the plugin off.
# The terminal client never had the editor, so there are no @tui scenarios.

@plugin-theme-editor
Feature: The Theme editor plugin
  Creating and editing themes is a bundled plugin. Picking a theme, the themes
  that ship with HAL-C2, the ones an environment publishes and every other
  appearance setting stay in core, so the app draws with the user's own themes
  whether the plugin runs or not.

  Rule: It ships on, and can be turned off

    @mc
    Scenario: The Theme editor ships with the MC and runs asking for nothing
      Given an MC with a plugins directory
      And the MC ships the Theme editor plugin
      When the MC starts
      Then "theme-editor" is listed as bundled
      And "theme-editor" is running
      And "theme-editor" was granted nothing

    @mc
    Scenario: Turning the Theme editor off keeps it off
      Given an MC with a plugins directory
      And the MC ships the Theme editor plugin
      And the MC has started
      When the user disables "theme-editor"
      Then "theme-editor" stays disabled
      And "theme-editor" stays disabled when the MC restarts
      When the user turns "theme-editor" on accepting what it asks for
      Then "theme-editor" is running

  Rule: Core works with the plugin absent

    @desktop
    Scenario: Without the plugin, themes are still picked and drawn, but not edited
      Given the user made the theme "Aurora"
      And no environment runs the Theme editor plugin
      When the user is in Settings → Appearance
      Then "Aurora" can be picked and the app draws with it
      And Appearance offers no way to create, edit, duplicate, import, export or remove a theme
      And the command palette has no "Toggle theme editor"

    @desktop
    Scenario: Turning the plugin on brings the editor back with the user's themes
      Given the user made the theme "Aurora"
      And the Theme editor plugin is not running
      When the Theme editor plugin starts running
      And the user is in Settings → Appearance
      Then "Aurora" can be edited
      And the command palette has "Toggle theme editor"

    # Running is not enough: the editor is the plugin's window part, so a part
    # the MC could not give leaves nothing to toggle. The plugin's settings
    # say why and a restart asks for the part again. The phone does the same
    # (apps/mobile-qt/tests/native/tst_ThemeEditorPartRegression.cpp); its
    # feature runner does not run this file yet.
    @desktop @mobile @backlog-mobile
    Scenario: The editor is offered once its part has loaded, not while the plugin only runs
      Given the Theme editor plugin runs but the MC cannot give its window part
      Then the command palette has no "Toggle theme editor"
      When the user opens the settings of "theme-editor"
      Then the settings say a part of it did not load
      When the MC can give the Theme editor's window part again
      And the user restarts "theme-editor"
      Then the command palette has "Toggle theme editor"

    # Stopping the plugin takes its part away without closing the import
    # dialog in it: core forgets the dialog was open, so a restart does not
    # bring it back.
    @desktop
    Scenario: Stopping the plugin closes the theme import dialog for good
      Given the Theme editor plugin starts running
      And the user opened the theme import dialog
      When "theme-editor" is disabled
      And the Theme editor plugin is turned back on
      Then the theme import dialog is closed

    # The phone draws the same Appearance page and editor (shared QML); its
    # feature runner does not run this file yet.
    @backlog-mobile @mobile
    Scenario: On the phone the editor follows the plugin as it does on the desktop
      Given no environment runs the Theme editor plugin
      When the user is in Settings → Appearance
      Then Appearance offers no way to create, edit, duplicate, import, export or remove a theme
      When the Theme editor plugin starts running
      Then a theme can be edited

  Rule: A plugin can lay a part over the whole window

    # Its colour picker over the app is proved by the picking scenarios in
    # navigation/theme-editor.feature, which draw this part through this slot
    # in the real ShellWindow.
    @desktop
    Scenario: A part in the window overlays slot covers the window
      Given the Theme editor plugin starts running
      When the user toggles the theme editor
      Then the editor is drawn over the window

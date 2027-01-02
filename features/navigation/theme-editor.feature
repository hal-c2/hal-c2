# Sources:
#   https://github.com/pingdotgg/t3code/pull/39493
#   https://github.com/pingdotgg/t3code/pull/38132
#   https://github.com/pingdotgg/t3code/pull/38139
#   https://github.com/pingdotgg/t3code/pull/38134
#   https://github.com/pingdotgg/t3code/pull/37493
#   https://github.com/pingdotgg/t3code/pull/38021
#   https://github.com/pingdotgg/t3code/pull/37982
#   https://github.com/pingdotgg/t3code/pull/30330
#   https://github.com/pingdotgg/t3code/pull/25130
#   https://github.com/pingdotgg/t3code/pull/23223
#   https://github.com/pingdotgg/t3code/pull/27472
#   https://github.com/pingdotgg/t3code/pull/25375
#   https://github.com/pingdotgg/t3code/pull/23162
#   https://github.com/pingdotgg/t3code/pull/18827
#   https://github.com/pingdotgg/t3code/pull/21924
#   docs/user/appearance.md (Custom themes)
#   apps/web/src/components/settings/ThemeSettings.tsx
#   apps/web/src/components/settings/ThemeImportDialog.tsx
#   apps/web/src/components/settings/ThemeSearchSection.tsx
#   apps/web/src/components/settings/ThemeEditorPanel.tsx
#   apps/web/src/components/settings/ThemeEditorHost.tsx
#   apps/web/src/components/settings/themeEditorStore.ts
#   apps/web/src/components/settings/themeInspector.ts
#   apps/web/src/components/settings/ThemeColorPicker.tsx
#   apps/web/src/components/ui/color-picker.tsx (keyboard nudging of hue, saturation and brightness)
#   apps/web/src/themePalette.ts (theme file validation, stored theme library)
#   apps/web/src/vscodeThemeImport.ts
#   apps/web/src/openVsxThemes.ts
#   packages/shared/src/keybindings.ts (themeEditor.toggle)
#   https://github.com/pingdotgg/t3code/pull/14499
#   https://github.com/pingdotgg/t3code/pull/14498
#   https://github.com/pingdotgg/t3code/pull/25076
#   https://github.com/pingdotgg/t3code/pull/23465
#   https://github.com/pingdotgg/t3code/pull/23136
#   plugins/theme-editor/plugin.json (the bundled plugin, on by default, asking for nothing)
#   plugins/theme-editor/ui/ThemeEditorOverlay.qml (the editor, its colour picker, the import dialog)
#   docs/user/theme-editor.md

@plugin-theme-editor
Feature: Custom themes
  Users create, import, edit, share and remove their own themes, and can pick a color
  straight off the app to change it. Editing themes is the Theme editor plugin's;
  picking a theme and drawing with it are HAL-C2's own and are in
  navigation/appearance.feature.

  Background:
    Given the Theme editor plugin is running
    And the user is in Settings › Appearance

  # Upstream #25130: Esc closes the theme editor, not Settings.
  @desktop @priority-low
  Scenario: Escape closes the theme editor and leaves Settings open
    Given the user is editing a theme name in Settings
    When the user presses Escape
    Then the theme editor closes and Settings stays open

  @priority-low
  Rule: Creating and editing

    @desktop
    Scenario: A new theme starts from the active theme
      Given the active theme is "Nord"
      When the user creates a theme
      Then the theme editor opens with Nord's colors

    @desktop
    Scenario: Two colors are enough to make a theme
      Given the theme editor is open
      When the user sets the canvas and accent colors
      Then the rest of the palette is derived from them

    @desktop
    Scenario: The advanced view edits every color by family
      Given the theme editor is open
      When the user shows the advanced colors
      Then colors are grouped as Foundation, Brand & content, Context and Status
      And the user can filter them by name

    @desktop
    Scenario: The theme editor is as tall as what it shows
      Given the theme editor is open
      Then the editor ends just under its last control
      When the user shows the advanced colors
      Then the editor grows for the list of colors

    @desktop
    Scenario: Saving an edited theme applies it
      Given the user changed colors in the theme editor
      When the user saves the changes
      Then the app uses the edited theme

    @desktop
    Scenario: The theme editor survives navigation
      Given the theme editor is open with unsaved changes
      When the user opens a thread
      Then the theme editor is still open with the changes

    @desktop
    Scenario: The theme editor shortcut toggles it
      Given the theme editor is open
      When the user presses the theme editor shortcut
      Then the theme editor is closed

    @desktop
    Scenario: Opening the theme editor moves the keyboard into it
      Given the message field has the keyboard
      When the user opens the theme editor
      Then what the user types goes into the theme's name, not the message
      And Escape closes the theme editor and gives the keyboard back

    @desktop
    Scenario: A press outside the theme editor closes it
      Given the message field has the keyboard
      And the user opens the theme editor
      When the user presses in the message field
      Then the theme editor closes and the message field keeps what is typed there

    # Escape, Cancel and Save let the changes go; a stray press outside must not.
    @desktop
    Scenario: A press outside the theme editor keeps what was changed
      Given the message field has the keyboard
      And the user opens the theme editor
      And the user renames the theme in the editor
      When the user presses in the message field
      And the theme editor is toggled open again
      Then the editor still holds the new name

    @desktop
    Scenario: The theme import dialog takes the keyboard
      Given the message field has the keyboard
      When the user opens the theme import dialog
      Then what the user types goes into the pasted JSON, not the message
      And Escape closes the theme import dialog

    @desktop
    Scenario: The theme dialogs are drawn in the current theme
      Given the appearance is Light
      When the user opens the theme editor and the import dialog
      Then both are drawn on the theme's dialog surface with text that can be read

    @desktop
    Scenario: Picking a color from the app
      Given the theme editor is open
      When the user inspects the app and picks the sidebar
      Then the editor shows the color used there and how many places use it
      And the keyboard is back in the theme editor

    # Upstream #25130: Escape cancels inspection without leaving Settings.
    @desktop
    Scenario: Escape cancels picking a color
      Given the user is inspecting the app for a color
      When the user presses Escape
      Then nothing is picked
      And the keyboard is back in the theme editor

    # Upstream #27472: Escape closed a color chooser but kept the color dragged or typed in it.
    @backlog @desktop
    Scenario Outline: Escape in a color chooser puts the colors back
      Given the user opened the color chooser for the accent color in the <view> view
      And dragged the hue
      When the user <closes>
      Then <result>

      Examples:
        | view     | closes                     | result                                                     |
        | simple   | presses Escape             | the accent and the palette made from it are as they were    |
        | advanced | presses Escape             | the accent is as it was                                    |
        | simple   | clicks outside the chooser | the new accent is kept                                     |

    # Legacy: apps/web/src/components/settings/ThemeColorPicker.tsx (ThemeColorField)
    @backlog @desktop
    Scenario: A color typed in the field that is not a color is flagged
      Given the advanced colors are shown
      When the user types "not-a-color" as the accent color
      Then the accent field is marked invalid

    # Legacy: apps/web/src/components/settings/ThemeColorPicker.tsx (ThemeColorPickerPanel)
    @backlog @desktop
    Scenario Outline: The color chooser takes a hex or RGB value only when it is complete
      Given the user opened the color chooser for the accent color
      When the user types "<typed>" in the <field> value
      Then the accent color <result>

      Examples:
        | field | typed         | result                  |
        | hex   | #12ab9        | does not change         |
        | hex   | #12AB9C       | becomes #12ab9c         |
        | RGB   | 18, 171       | does not change         |
        | RGB   | 18, 171, 300  | does not change         |
        | RGB   | 18, 171, 156  | becomes #12ab9c         |
        | RGB   | 18 171 156    | becomes #12ab9c         |

    # Legacy: apps/web/src/components/settings/ThemeColorPicker.tsx (alphaSuffix)
    @backlog @desktop
    Scenario: Choosing a color keeps the transparency of the color it replaces
      Given the toolbar border color is "#ffffff40"
      When the user drags the color chooser to another color
      Then the toolbar border keeps its transparency of 25%
      And the chooser shows the opaque color it is editing

    # Upstream #23136: typing a hex value made a translucent color opaque, while dragging or typing
    # RGB kept its transparency.
    @backlog @desktop
    Scenario: Typing a hex value keeps the transparency of the color it replaces
      Given the toolbar border color is "#22ccff80"
      When the user types "#ff0000" as its hex value in the color chooser
      Then the toolbar border color is "#ff000080"

    # Legacy: apps/web/src/components/ui/color-picker.tsx (hue slider keys; the provider accent
    # chooser in settings uses the same picker)
    @backlog @desktop
    Scenario Outline: The arrow keys nudge the hue in the color chooser
      Given the user opened the color chooser for the accent color
      And the hue is <from> degrees
      When the user presses <keys> on the hue
      Then the hue is <to> degrees

      Examples:
        | from | keys                      | to  |
        | 120  | the right arrow           | 121 |
        | 120  | Shift and the right arrow | 130 |
        | 120  | the left arrow            | 119 |
        | 355  | Shift and the right arrow | 5   |
        | 5    | Shift and the left arrow  | 355 |

    # Upstream #23465: Home and End did nothing on the hue.
    @backlog @desktop @priority-low
    Scenario Outline: Home and End take the hue to its ends
      Given the user opened the color chooser for the accent color
      And the hue is 180 degrees
      When the user presses <key> on the hue
      Then the hue is <to> degrees

      Examples:
        | key  | to  |
        | Home | 0   |
        | End  | 360 |

    # Legacy: apps/web/src/components/ui/color-picker.tsx (saturation and brightness: Tab moves
    # between the two values; the arrows, Shift and Home/End act on the one that has focus)
    @backlog @desktop
    Scenario Outline: The keys nudge the focused saturation or brightness in the color chooser
      Given the user opened the color chooser for the accent color
      And <value> is at 50% and has the keyboard focus
      When the user presses <keys>
      Then <value> is <result>

      Examples:
        | value      | keys                       | result |
        | saturation | the right arrow            | 52%    |
        | saturation | Shift and the up arrow     | 60%    |
        | brightness | the left arrow             | 48%    |
        | brightness | Shift and the down arrow   | 40%    |
        | saturation | Home                       | 0%     |
        | brightness | End                        | 100%   |

    @backlog @desktop
    Scenario: Nudging saturation or brightness stops at the ends
      Given the user opened the color chooser for the accent color
      And saturation is at 100% and has the keyboard focus
      When the user presses the right arrow
      Then saturation is still 100%

    # Legacy: apps/web/src/components/settings/ThemeColorPicker.tsx (usage toggle)
    @backlog @desktop
    Scenario: A color's name shows and hides where it is used
      Given the advanced colors are shown
      When the user chooses the name of the accent color
      Then the places in the app that use the accent color are highlighted
      When the user chooses the name again
      Then the highlight is removed

    @desktop
    Scenario: Duplicating a theme
      When the user duplicates "Nord"
      Then an editable copy of "Nord" is added

    @desktop
    Scenario: Duplicating the standard theme
      When the user duplicates the standard theme
      Then an editable copy of the standard theme as drawn now is added and becomes the theme in use

    @desktop
    Scenario: A saved theme with the standard theme's id does not stand in for it
      Given a saved theme has the standard theme's id
      When the user duplicates the standard theme
      Then the copy of the standard theme draws the standard colors, not the saved theme's

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (seedName `${label} copy`)
    @backlog @desktop
    Scenario: A duplicated theme is named after the original
      When the user duplicates "Nord"
      Then the theme editor opens with the name "Nord copy"

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (built-in and environment cards pass no edit, export or remove)
    @desktop
    Scenario Outline: Built-in and published themes can only be used or duplicated
      Given the theme "<theme>" is <kind>
      Then "<theme>" offers duplicating
      And "<theme>" offers no editing, exporting or removing

      Examples:
        | theme     | kind                          |
        | HAL-C2    | the standard theme            |
        | Ocean     | a theme that ships with HAL-C2 |
        | nightfall | published by the environment  |

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (activeThemeForAppearance, initialAppearance)
    @desktop
    Scenario: A new theme starts from the theme shown for the appearance being edited
      Given "Solarized" is the light theme and "Nord" is the dark theme
      And the appearance is Dark
      When the user creates a theme
      Then the theme editor opens with Nord's colors

    @backlog @desktop
    Scenario: A theme cannot be saved without a name
      Given the theme editor is open with an empty name
      When the user saves the theme
      Then the user is told "Name your theme first."
      And the theme editor stays open

    @backlog @desktop
    Scenario: The whole app previews the draft while the editor is open
      Given the theme editor is open
      When the user changes the accent color
      Then the app is drawn with the draft colors
      When the user closes the editor without saving
      Then the app is drawn with the stored theme again

    # Upstream #18827: code highlighting kept the saved appearance while a draft of the other one
    # was previewed.
    @backlog @desktop @priority-low
    Scenario: Code is highlighted for the draft's appearance while it is previewed
      Given the appearance is Dark
      And the theme editor previews a light draft
      Then code in the timeline and the diff is highlighted in light colors
      When the user closes the editor without saving
      Then code is highlighted in dark colors again

    # Upstream #38132: a published theme's wallpaper vanished from the editor's preview when the network
    # came back.
    @backlog @desktop @priority-low
    Scenario: A theme's background picture stays in the editor's preview when the network returns
      Given the user is editing a copy of a theme that has a background picture
      When the network drops and comes back
      Then the preview still shows the picture

    @backlog @desktop
    Scenario: A theme not made in the guided view opens with its colors untouched
      Given "Nord" was imported from a file
      When the user edits "Nord"
      Then the advanced colors are shown
      And none of its colors are regenerated until the user chooses to

    @backlog @desktop
    Scenario Outline: Saving a theme says whether the changes are live
      Given "My Theme" is <state>
      When the user saves changes to "My Theme"
      Then the user is told "My Theme saved" and "<description>"

      Examples:
        | state                      | description                  |
        | the theme in use           | Your changes are now active. |
        | installed but not in use   | Your changes are saved.      |

    @backlog @desktop
    Scenario: Creating a theme makes it the active theme
      When the user creates "Aurora" and saves it
      Then the user is told "Aurora created" and "It's now active."

    @backlog @desktop
    Scenario: Naming a new theme after an installed one adds its other appearance
      Given "Dusk" is installed with only a light palette
      When the user creates a dark theme named "Dusk" and saves it
      Then "Dusk" has both a light and a dark palette
      And the user is told "Dusk updated" and "Its dark palette was added."

    @backlog @desktop
    Scenario Outline: A name that already has the chosen appearance is refused
      Given "Dusk" is installed with <palettes>
      When the user creates a <chosen> theme named "Dusk"
      Then <result>

      Examples:
        | palettes                  | chosen | result                                                              |
        | only a dark palette       | dark   | the dark appearance is unavailable because "Dusk" already has it    |
        | a light and a dark palette | light  | saving is refused with "“Dusk” already has light and dark palettes. Pick another name." |

    @backlog @desktop
    Scenario: Typing an installed name moves the draft to its free appearance
      Given "Dusk" is installed with only a light palette
      And the editor draft is a new light theme
      When the user types the name "Dusk"
      Then the draft's appearance becomes dark

    @backlog @desktop
    Scenario: Renaming a theme onto another folds the two together
      Given "Dusk" is installed with only a light palette
      And "Dusk Night" is installed with only a dark palette
      When the user renames "Dusk Night" to "Dusk" and saves it
      Then "Dusk" has both a light and a dark palette
      And "Dusk Night" is gone

    @backlog @desktop
    Scenario: Renaming onto a theme that has the same appearance is refused
      Given "Dusk" is installed with only a dark palette
      And "Dusk Night" is installed with only a dark palette
      When the user renames "Dusk Night" to "Dusk" and saves it
      Then the user is told "“Dusk” already has a dark palette. Pick another name."
      And both themes are unchanged

    # Upstream #23162: names with no Latin letters or digits, like "夜" and "朝", all got the id
    # "custom-theme", so the second offered to add a palette to the first.
    @desktop @priority-low
    Scenario: Themes named without Latin letters stay apart
      Given "夜" is installed with only a dark palette
      When the user creates a dark theme named "朝" and saves it
      Then "夜" and "朝" are both installed
      And saving "夜" again keeps it the same theme

    @backlog @desktop
    Scenario: An appearance a theme never had cannot be edited into it
      Given "Dusk" is installed with only a light palette
      When the user edits "Dusk" and hovers over the unavailable dark appearance
      Then the user is told "“Dusk” has no dark palette. Create a theme with the same name to add one."

    @backlog @desktop
    Scenario: A save that cannot be stored is reported and can be retried
      Given the theme library cannot be written
      When the user saves a new theme
      Then the user is told "Could not save your theme" and "Browser storage is unavailable, so the change was not kept."
      And no half-saved theme is left behind

    @backlog @desktop
    Scenario: A saved theme that cannot be made active is rolled back
      Given the theme was stored but selecting it fails
      When the user saves a new theme
      Then the editor says "Theme saved, but it could not be made active. Try again."
      And saving again works instead of failing on the name

    @desktop
    Scenario: Filtering colors with no match says so
      Given the advanced colors are shown
      When the user filters the colors for a name nothing matches
      Then the editor says "No matches."

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (THEME_EDITOR_ROLE_GROUPS)
    @backlog @desktop
    Scenario Outline: Each group of advanced colors lists its own colors
      Given the advanced colors are shown
      When the user looks at the "<group>" colors
      Then they are <colors>

      Examples:
        | group           | colors                                                                                  |
        | Foundation      | Background, Surface, Raised surface, Overlay, Text, Muted text, Border and Input        |
        | Brand & content | Subtle surface, Highlight surface, Accent, Action, Message surface and Code surface     |
        | Context         | Sidebar background, Sidebar controls, Sidebar selection and Terminal background         |
        | Status          | Error and Warning                                                                       |

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (renderColorFields, family roles)
    @backlog @desktop
    Scenario: Filtering colors also finds the colors a family carries
      Given the advanced colors are shown
      When the user filters the colors for "toolbar"
      Then the "Background" color is listed
      And the colors that have nothing to do with the toolbar are not

    # Legacy: apps/web/src/themePalette.ts (updateThemeColorFamily)
    @backlog @desktop
    Scenario Outline: Changing one advanced color carries the colors that belong with it
      Given the advanced colors are shown
      When the user changes the "<color>" color
      Then <followers> follow it

      Examples:
        | color      | followers                                              |
        | Background | the toolbar and window chrome colors                   |
        | Error      | the error text and error background colors             |
        | Warning    | the warning text and warning background colors         |
        | Accent     | the focus ring, update and terminal cursor colors      |

    # Legacy: apps/web/src/themePalette.ts (updateThemeColorFamily, readableThemeForeground)
    @backlog @desktop
    Scenario: Text that sits on a changed color stays readable
      Given the advanced colors are shown
      When the user changes the "Error" color to one that is hard to read against the background
      Then the error text color is adjusted until it can be read on the error background

    @backlog @desktop
    Scenario: The theme editor can be minimised and brought back
      Given the theme editor is open with unsaved changes
      When the user minimises the editor
      Then only its header remains
      When the user expands it again
      Then the changes are still there

    # Upstream #25076: growing the window back left the editor at the edge it was pushed to.
    @backlog @desktop
    Scenario: The theme editor stays reachable when the window shrinks
      Given the user moved and resized the theme editor
      When the window becomes smaller than the editor's position
      Then the editor is moved back inside the window so its header can still be grabbed
      When the window grows back to its size
      Then the editor is back where the user left it, at the size the user gave it

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (resize grip, MIN_WIDTH, MIN_HEIGHT)
    @backlog @desktop
    Scenario: The theme editor can be resized within the window but not made tiny
      Given the theme editor is open
      When the user drags the editor's corner toward the top left
      Then the editor stops shrinking at a small but usable size
      When the user drags the corner past the window's edge
      Then the editor grows no further than the window

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (submit button label, disabled while the name is blank)
    @backlog @desktop
    Scenario Outline: The save choice says what saving will do
      Given the theme editor is open <situation>
      Then the save choice reads "<label>"

      Examples:
        | situation                                                   | label                |
        | to create a theme with a new name                           | Create theme         |
        | to edit a theme                                             | Save changes         |
        | to create a dark theme named after an installed light theme | Add dark palette     |
        | to rename "Dusk Night" to the name of installed "Dusk"      | Merge into “Dusk”    |

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (Button disabled={!name.trim()})
    @desktop
    Scenario: Saving is unavailable while the name is blank
      Given the theme editor is open
      When the user clears the theme name or types only spaces
      Then saving the theme cannot be chosen

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (renderNameField onChange clears error)
    @backlog @desktop
    Scenario: Retyping the name clears the error under it
      Given saving was refused because the name is taken
      When the user changes the name
      Then the refusal is no longer shown

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (header status line, usageCount)
    @backlog @desktop
    Scenario Outline: The editor header says which color is selected and how often it is used
      Given the theme editor is open
      When <selection>
      Then the header reads "<header>"

      Examples:
        | selection                                   | header                            |
        | no color is selected                        | Select a color below              |
        | the user starts inspecting the app          | Select an element · Esc to cancel |
        | a color used in one place is selected       | <its name> · 1 use                |
        | a color used in twelve places is selected   | <its name> · 12 uses              |

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (selectThemeRole)
    @backlog @desktop
    Scenario: Picking an element whose color the guided view does not offer opens the advanced colors
      Given the theme editor shows only the two guided colors
      When the user inspects the app and picks the toolbar
      Then the advanced colors are shown with the toolbar's color selected
      And the color filter is empty

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (handleAdvancedChange, getManagedEditorColors)
    @backlog @desktop
    Scenario: Going back to the guided view rebuilds the palette from its two colors
      Given the user changed an advanced color in the theme editor
      When the user turns the advanced colors off
      Then the rest of the palette is derived again from the background and accent colors
      And a theme with both appearances is rebuilt for both appearances

    # Legacy: apps/web/src/components/settings/ThemeEditorPanel.tsx (simpleColorsDirtyByAppearance)
    @backlog @desktop
    Scenario: Saving in the guided view only rebuilds the appearance that was changed
      Given a guided theme has a light and a dark palette
      When the user changes the light accent color and saves
      Then the light palette is rebuilt from its two colors
      And the dark palette is saved exactly as it was shown

  @priority-low
  Rule: Adding themes

    @backlog @desktop
    Scenario: Searching the extension marketplace for themes
      When the user searches for themes to add
      Then suggestions such as Dracula, Catppuccin, Nord and Tokyo Night are offered

    @backlog @desktop
    Scenario Outline: Sorting marketplace results
      When the user sorts theme results by <order>
      Then the results are ordered by <order>

      Examples:
        | order           |
        | Most downloaded |
        | Best rated      |

    @backlog @desktop
    Scenario: Installing a marketplace theme makes it active
      When the user installs "Dracula" from the marketplace
      Then the user is told "Dracula added" and "It's now active."

    @backlog @desktop
    Scenario: A single-appearance theme becomes that appearance's theme
      When the user installs a dark-only theme "Midnight"
      Then the user is told "It's now your dark theme."

    @backlog @desktop
    Scenario: An installed marketplace theme can be updated
      Given "Dracula" is installed and a newer version exists
      Then "Dracula" offers an update

    @desktop
    Scenario Outline: Importing theme files
      When the user imports <files>
      Then <result>

      Examples:
        | files                        | result                          |
        | one HAL-C2 theme file       | the theme is added              |
        | one VS Code theme file       | the theme is added              |
        | three theme files at once    | the user is told "3 themes added" |

    # Upstream #21924: a theme error colour too dim to read became white, so destructive
    # buttons and the stop button drew white on white.
    @backlog @desktop @priority-low
    Scenario: An imported VS Code theme keeps the hue of its status colours
      When the user imports a VS Code theme whose error red reads 2.7:1 on its background
      Then the theme's error colour is still a red
      And it reads at least 4.5:1 on that background
      And a status colour that already read 4.5:1 is kept as it was

    @desktop
    Scenario: Pasting theme JSON
      When the user pastes a theme's JSON
      Then the theme is added

    @desktop
    Scenario: An oversized theme file is refused
      When the user imports a theme file larger than 256 KB
      Then the file is refused with the size limit explained

    # Upstream #30330: a file just under 1 MB was said to be "1024 KB".
    @desktop @backlog @priority-low
    Scenario: A refused theme file just under 1 MB is sized in megabytes
      When the user imports a theme file of 1,048,100 bytes
      Then the file is refused, saying it is 1.00 MB and the limit is 256 KB

    @desktop
    Scenario: An unreadable theme file suggests pasting
      When the user imports a theme file that cannot be read
      Then the user is told "Could not read that file. Paste the JSON below instead."

    @desktop
    Scenario Outline: Importing a theme that is already installed
      Given "Nord" is installed
      When the user imports "Nord" again and chooses <choice>
      Then <result>

      Examples:
        | choice          | result                                  |
        | Update existing | the installed "Nord" is replaced        |
        | Keep both       | a copy named "Nord (2)" is added        |
        | Cancel          | nothing changes                          |
    # Upstream #23223: a file that failed in the same batch hid the already-installed prompt,
    # so the newer copy was dropped without a word.
    @desktop
    Scenario: A failed file in a batch does not hide a theme that is already installed
      Given "Dusk" is installed
      When the user imports "Dawn.json", a changed "Dusk.json" and a file that cannot be read, together
      Then "Dawn" is added
      And the user is told why the unreadable file failed
      And the user is asked to update "Dusk" or keep both
      And the dialog stays open


    @desktop
    Scenario Outline: Importing a theme file that breaks the rules explains why
      When the user imports a theme file that <problem>
      Then the user is told "<message>"
      And nothing is added

      Examples:
        | problem                                       | message                                                              |
        | is not a JSON object                          | Theme files must contain a JSON object.                              |
        | has a different version than the app reads    | This theme file uses an unsupported version. Expected 1.             |
        | has no name or one over 48 characters         | Theme files need a name (48 characters or fewer).                    |
        | has an appearance other than light or dark    | Theme files need an appearance of "light" or "dark".                 |
        | has no colors                                 | Add at least one color role to the theme file.                       |
        | has an id with capitals or spaces             | Theme ids may only contain lowercase letters, numbers, and hyphens.  |
        | takes the id of the standard theme            | The theme id "hal-c2" is reserved.                                   |
        | has a variant that repeats the base appearance | Theme variants must not repeat the base appearance "dark".           |
        | names a color the app does not have           | "background" is not a supported theme color role.                    |
        | uses a color that is not a literal CSS color  | The color for "accent" must be a literal CSS color such as oklch(0.62 0.2 280). |

      @backlog
      Examples:
        | problem                                       | message                                                              |
        | takes the id of a built-in theme              | The theme id "default" is reserved.                                  |

    @desktop
    Scenario Outline: Theme files accept the usual CSS color notations
      When the user imports a theme file whose accent is "<notation>"
      Then the theme is added with that accent

      Examples:
        | notation                       |
        | #abcd                          |
        | oklch(62% 0.2 280deg / 50%)    |
        | rebeccapurple                  |
        | rgb(10 20 30 / 50%)            |
        | hsl(350 80% 50%)               |
        | color(display-p3 0.8 0.2 0.3)  |
        | transparent                    |

    @desktop
    Scenario: A theme file only needs to list the colors it changes
      When the user imports a theme file with a name, an appearance and one color
      Then every other color comes from the built-in palette of that appearance

    # Upstream #37982: an imported theme's own canvas and accent were ignored for the built-in palette,
    # though the same file published from the themes folder used them.
    @backlog @desktop
    Scenario: An imported theme file that names its canvas and accent takes its other colors from them
      When the user imports a dark theme file with a teal canvas, an orange accent and a sidebar color
      Then the theme's canvas is teal and its accent orange
      And every color the file leaves out is derived from those two, as when the MC publishes the file

    @desktop
    Scenario: A theme file can carry its other appearance
      When the user imports a theme file that has light colors and a dark variant
      Then one theme is added that has both a light and a dark palette

    @desktop
    Scenario Outline: A VS Code theme's appearance follows its declared type
      When the user imports a VS Code theme whose type is <type>
      Then the theme is a <appearance> theme

      Examples:
        | type                         | appearance                                  |
        | light                        | light                                       |
        | hc-light                     | light                                       |
        | dark                         | dark                                        |
        | hc-black                     | dark                                        |
        | missing                      | light or dark by how bright its editor background is |

    @desktop
    Scenario: A VS Code theme without an editor background is refused
      When the user imports a VS Code theme that has no editor background color
      Then the user is told 'That VS Code theme has no "editor.background" color, so there is nothing to build a palette from.'

    # Upstream #25375: VS Code's own Solarized themes were refused for their comments and
    # trailing commas.
    @backlog @desktop
    Scenario Outline: A VS Code theme with comments or trailing commas is imported
      When the user adds a VS Code theme that has comments and trailing commas by <way>
      Then the theme is added

      Examples:
        | way                                          |
        | pasting it                                   |
        | importing its file                           |
        | importing its file with another one at once  |

    # Upstream #25375
    @backlog @desktop @priority-low
    Scenario: A HAL-C2 theme file still has to be strict JSON
      When the user imports a HAL-C2 theme file that has a trailing comma
      Then the theme is not added

    @desktop
    Scenario: A VS Code theme fills the colors it leaves out
      When the user imports a VS Code theme that only sets the editor background and a few other colors
      Then the surfaces and accent come from the theme
      And every color it omits gets a readable derived value

    @desktop
    Scenario: A VS Code color that would be unreadable is not used
      When the user imports a VS Code theme whose foreground cannot be read on its own background
      Then the imported theme uses a readable text color instead

    @desktop
    Scenario: A VS Code theme's translucent colors are flattened onto the surface they sit on
      When the user imports a VS Code theme that uses colors with transparency
      Then the imported colors are opaque and match what the surface shows

    @desktop
    Scenario Outline: A VS Code theme's name is tidied
      When the user imports a VS Code theme with <source>
      Then the theme is named "<name>"

      Examples:
        | source                                  | name                       |
        | a display name                          | the display name           |
        | only a file-style name "solar-dusk"     | Solar Dusk                 |
        | no name at all                          | VS Code theme              |
        | a name longer than 48 characters        | the first 48 characters    |

    # Upstream #39493: of three themes whose long names began alike, two were taken for the first and
    # not added.
    @backlog @desktop @priority-low
    Scenario: VS Code themes with the same long name are all added
      Given no theme is installed
      When the user imports three different VS Code themes that share one name of 48 characters together
      Then three themes are added
      And the second and third names are shortened to end in "2" and "3"

    @backlog @desktop
    Scenario: Light and dark VS Code files of one family become one theme
      When the user imports "Dusk Light.json" and "Dusk Dark.json" together
      Then one "Dusk" theme is added with a light and a dark palette

    @backlog @desktop
    Scenario: A family that cannot be paired safely stays separate
      When the user imports two light files and one dark file of the same family
      Then each file is added as its own theme

    @backlog @desktop
    Scenario: Same-named VS Code variants are told apart by their file names
      When the user imports two VS Code themes that are both named "Dusk"
      Then each is labelled from its file name
      And a number is appended only when the file names are the same too

    # Upstream #38134: a light and a dark file imported together became one theme without their CSS.
    # Upstream #38139: same-named themes renamed by a batch import lost their CSS too.
    # Dropped: the clients are QML and a terminal, and none of them can apply CSS (#3981).
    @dropped @desktop
    Scenario: Theme files imported together keep their custom CSS
      When the user imports two theme files together that share the same custom CSS
      Then the themes added, whether paired into one or renamed apart, still carry it

    @desktop
    Scenario: A batch import reports the files that failed and adds the rest
      When the user imports three theme files and one of them is invalid
      Then the other two themes are added without becoming active
      And the user is told which file failed and why

    @desktop
    Scenario: Files in a batch that are too large are named
      When the user imports several files and "huge.json" is larger than 256 KB
      Then the user is told "huge.json: too large"
      And the other files are still added

    @backlog @desktop
    Scenario: Theme files can be dropped on the add-theme dialog
      When the user drops HAL-C2 or VS Code .json files on the dialog
      Then the files are imported

    @backlog @desktop
    Scenario: The file picker starts in the VS Code extensions folder
      Given VS Code is installed on this computer
      When the user chooses a theme file to import
      Then the file picker starts in VS Code's extensions folder

    @backlog @desktop
    Scenario: A theme that was added but could not be selected is undone
      Given the theme library accepts the theme but selecting it fails
      When the user adds a pasted theme
      Then the user is told "Theme added, but it could not be selected. Try again."
      And adding it again does not fail because the theme already exists

    @backlog @desktop
    Scenario: Keeping both copies of a theme names the copy after its file
      Given "Nord" is installed
      When the user imports a file named "nord-night.json" whose theme is called "Nord"
      And the user chooses Keep both
      Then the copy is named "Nord Night"

    # Upstream #37493: keeping both on an import conflict dropped the imported theme's custom CSS.
    # Dropped: the clients are QML and a terminal, and none of them can apply CSS (#3981).
    @dropped @desktop
    Scenario: Keeping both copies of a theme keeps the imported one's custom CSS
      Given "Nord" is installed
      When the user imports another theme named "Nord" that carries custom CSS and chooses Keep both
      Then the copy carries the custom CSS

    # Legacy: apps/web/src/components/settings/ThemeImportDialog.tsx (readThemeFile fills the editor, handleSubmit)
    @backlog @desktop
    Scenario: A single theme file is shown for review before it is added
      When the user chooses one theme file to import
      Then the file's name and its JSON are shown in the dialog
      And the theme is not added until the user chooses Add theme

    # Legacy: apps/web/src/components/settings/ThemeImportDialog.tsx (Button disabled={!json.trim() || isReading})
    @backlog @desktop
    Scenario: Adding is unavailable while there is nothing to add or a file is still being read
      Given the add-theme dialog is open
      Then adding the theme cannot be chosen while the JSON is empty
      When the user chooses a large theme file
      Then adding the theme cannot be chosen until the file has been read

    # Legacy: apps/web/src/components/settings/ThemeImportDialog.tsx (handleSubmit describeOversizedThemeFile)
    @desktop
    Scenario: Pasted JSON is held to the same size limit as a file
      When the user pastes more than 256 KB of text and chooses Add theme
      Then the user is told the pasted text is too large and the limit is 256 KB
      And nothing is added

    # Legacy: apps/web/src/components/settings/ThemeImportDialog.tsx (conflicts view, Back)
    @backlog @desktop
    Scenario: An installed theme can be sent back to the import view
      Given "Nord" is installed
      And the user imported "Nord" again and was told it is already installed
      When the user chooses Back
      Then the pasted or chosen JSON is shown again for editing

    # Legacy: apps/web/src/components/settings/ThemeImportDialog.tsx (resolveConflicts, conflicts list)
    @desktop
    Scenario: Already installed themes in a batch are listed and decided together
      Given "Nord" and "Dusk" are installed
      When the user imports "Nord", "Dusk" and a new theme "Aurora" together
      Then "Aurora" is added at once
      And the user is told "Nord, Dusk" are already installed
      When the user chooses Update existing
      Then both installed themes are replaced and the user is told "2 themes updated"

    # Legacy: apps/web/src/components/settings/ThemeImportDialog.tsx (resolveConflicts, existingTheme.collection)
    @desktop
    Scenario: Updating an installed theme keeps it in its collection
      Given "Dracula Soft" is installed as part of the "Dracula" collection
      When the user imports "Dracula Soft" again and chooses Update existing
      Then "Dracula Soft" is replaced and is still part of the "Dracula" collection

    # Legacy: apps/web/src/components/settings/ThemeImportDialog.tsx (useEffect on open resets the dialog)
    @desktop
    Scenario: The add-theme dialog opens empty every time
      Given the user closed the add-theme dialog with JSON and an error showing
      When the user opens the add-theme dialog again
      Then no JSON, file name or error is shown

    @backlog @desktop
    Scenario Outline: The marketplace only offers themes whose license allows it
      Given the marketplace has a theme under the <license> license
      When the user searches for themes
      Then the theme is <outcome>

      Examples:
        | license      | outcome       |
        | MIT          | offered       |
        | Apache-2.0   | offered       |
        | BSD-3-Clause | offered       |
        | MPL-2.0      | offered       |
        | proprietary  | not offered   |
        | unknown      | not offered   |

    @backlog @desktop
    Scenario: Marketplace results are limited to the first few
      When the user searches for a broad term such as "dark"
      Then at most 8 themes are shown

    @backlog @desktop
    Scenario: Typing in the theme search searches after a short pause
      When the user types a search without pressing Enter
      Then the search runs after a short pause
      When the user presses Enter
      Then the search runs immediately

    @backlog @desktop
    Scenario: A search with no supported themes suggests broadening it
      When the user searches for something with no supported open-source themes
      Then the user is told "No supported open-source themes found" and "Try a broader search."

    @backlog @desktop
    Scenario Outline: A marketplace problem is explained and nothing is installed
      When <event> while the user searches or installs a marketplace theme
      Then the user is told "<message>"

      Examples:
        | event                                          | message                                                         |
        | the marketplace cannot be reached              | Open VSX search is unavailable right now.                       |
        | the marketplace takes more than 10 seconds     | Open VSX took too long to respond.                              |
        | the downloaded package fails its checksum      | That Open VSX theme failed its integrity check.                 |
        | the package is not the theme that was selected | That extension package does not match the selected Open VSX theme. |
        | the package's license differs from the listing | That extension does not match its advertised license.           |
        | the package has no color themes                | That extension does not contain color themes.                   |
        | the package has more than 40 color themes      | That extension contains too many color themes to import safely. |
        | one of its themes is not safe to read          | One or more color themes in that extension could not be imported safely. |
        | none of its themes are compatible              | That extension has no compatible color themes.                  |

    @backlog @desktop
    Scenario Outline: An oversized or suspicious package is refused before it is unpacked
      When the user installs a marketplace theme whose package <problem>
      Then the install is refused and nothing is added

      Examples:
        | problem                                |
        | is larger than 20 MB                   |
        | holds more than 5,000 files            |
        | would unpack to more than 100 MB       |
        | compresses suspiciously well           |
        | has a theme file larger than 256 KB    |

    @backlog @desktop
    Scenario: Marketplace downloads only come from the marketplace
      When a marketplace listing points at a download outside its own host
      Then the theme is not installed

    @backlog @desktop
    Scenario: Cancelling a marketplace install stops the download
      Given a marketplace theme is downloading
      When the user closes the dialog
      Then the download and import work stop

    # Upstream #38021: leaving Appearance mid-download still installed the theme.
    @backlog @desktop
    Scenario: Leaving Appearance cancels a marketplace install
      Given a marketplace theme is downloading
      When the user goes back or to another settings page
      Then the download stops
      And the theme is not in the library when the user returns

    @backlog @desktop
    Scenario: Updating a marketplace theme asks first
      Given "Dracula" is installed and a newer version exists
      When the user chooses to update "Dracula"
      Then the user is asked to confirm that its installed variants are replaced, including any local edits
      And that variants no longer in the extension are removed
      When the user cancels
      Then "Dracula" is unchanged

    @backlog @desktop
    Scenario: An update that raced with a local change is not applied
      Given "Dracula" is being updated from the marketplace
      When the installed variants change while the package downloads
      Then the update is refused with "Your installed themes changed while this package was downloading. Try again."

    @backlog @desktop
    Scenario: A marketplace theme with no description gets a generic one
      When the marketplace lists a theme with no description
      Then it is described as "A community color theme for your editor."

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (SORT_OPTIONS, default downloadCount)
    @backlog @desktop
    Scenario Outline: Marketplace results can also be ordered by recency and relevance
      Given marketplace results are shown
      When the user sorts theme results by <order>
      Then the results are ordered by <order>

      Examples:
        | order         |
        | Newest        |
        | Most relevant |

    @backlog @desktop
    Scenario: Marketplace results start with the most downloaded
      When the user searches for themes
      Then the results are ordered by Most downloaded

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (result card)
    @backlog @desktop
    Scenario: A marketplace result says who made it and how popular it is
      When the user searches for themes
      Then each result shows the theme's name, its publisher and its download count
      And a link to the theme's source is offered where the listing has one

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (suggestion chips)
    @backlog @desktop
    Scenario: Choosing a suggested search runs it
      When the user chooses the suggestion "Nord"
      Then the search box holds "Nord" and its results are shown

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (installingId disables the controls)
    @backlog @desktop
    Scenario: Only one marketplace theme installs at a time
      Given a marketplace theme is installing
      Then the other results cannot be installed or updated
      And the suggested searches and the sort order cannot be changed

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (isInstalled action label)
    @backlog @desktop
    Scenario: An installed marketplace theme offers an update rather than an install
      Given "Dracula" is installed from the marketplace
      When the user searches for "Dracula"
      Then its result offers to update it instead of installing it

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (query effect clears results)
    @backlog @desktop
    Scenario: Clearing the search box clears the results and any problem shown
      Given marketplace results or a marketplace problem are shown
      When the user empties the search box
      Then no results and no problem are shown

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (onKeyDown isComposing)
    @backlog @desktop
    Scenario: Confirming a typed character composition does not start a search
      Given the user is composing text with an input method in the theme search
      When the user presses Enter to confirm the composition
      Then no search starts until the user presses Enter again

    # Legacy: apps/web/src/components/settings/ThemeSearchSection.tsx (open effect resets state)
    @backlog @desktop
    Scenario: The add-theme dialog forgets the last marketplace search
      Given the user searched the marketplace and closed the add-theme dialog
      When the user opens it again
      Then the search box is empty and no results are shown
      And the sort order is back to Most downloaded

    # Upstream #14498: imported themes keep switches and focus rings visible
    @backlog @shared
    Scenario: An imported theme keeps switches and focus rings visible
      Given an imported theme whose input border or focus colour is transparent
      When it is applied
      Then switches, input borders and focus rings stay distinguishable

  @priority-low
  Rule: Sharing and removing

    @desktop
    Scenario: Exporting a theme
      When the user exports "My Theme"
      Then a JSON theme file is saved that can be imported elsewhere

    @desktop
    Scenario: Removing a theme asks first
      When the user removes "My Theme"
      Then the user is asked "Remove “My Theme”?"
      When the user confirms
      Then "My Theme" is gone

    @desktop
    Scenario: Removing some variants of a theme collection
      Given an installed collection with four variants
      When the user removes two selected variants
      Then only those two variants are gone

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (themeIdsToRemove, canRemoveCollection)
    @backlog @desktop
    Scenario: Removing from a collection starts with nothing selected
      Given an installed collection "Dusk" with four variants
      When the user removes themes from "Dusk"
      Then the user is asked "Remove themes from “Dusk”?"
      And no variant is selected and removing is not possible yet
      When the user selects two variants
      Then the removal choice reads "Remove selected (2)"
      And the user is told the variants can be restored by importing the extension again

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (AlertDialogDescription)
    @desktop
    Scenario: Removing a single theme says it can be imported again
      When the user removes "My Theme"
      Then the user is told it can be brought back anytime by importing its JSON file

    @desktop
    Scenario: A removal that fails is reported
      Given the theme cannot be removed
      When the user removes it
      Then the user is told "Couldn’t remove theme"

    @desktop
    Scenario: Removing the theme in use moves the selection off it first
      Given "My Theme" is the active theme
      When the user removes "My Theme" and confirms
      Then the app uses the standard theme
      And the appearance mode is unchanged

    @desktop
    Scenario: Removing a theme that owns only one appearance leaves the other alone
      Given "Solarized" is the light theme and "Nord" is the dark theme
      When the user removes "Nord" and confirms
      Then the dark appearance falls back to the base theme
      And "Solarized" is still the light theme

    @backlog @desktop
    Scenario: A removal that cannot move the selection keeps the theme installed
      Given "My Theme" is the active theme
      And the theme choice cannot be saved
      When the user removes "My Theme" and confirms
      Then the user is told "Couldn’t save theme selection"
      And "My Theme" is still installed
      And the removal dialog stays open

  Rule: Keeping installed themes safe

    @backlog @desktop
    Scenario: A theme library that cannot be read is never overwritten
      Given the stored themes cannot be read
      When the user installs, edits or removes a theme
      Then the change is refused
      And the stored themes are left as they were

    @desktop
    Scenario: One broken stored theme does not hide the others
      Given the stored themes include one entry that is malformed
      When the app lists the installed themes
      Then every valid theme is listed
      And the malformed entry is not written back over the others

    @desktop
    Scenario: A stored theme cannot take the id of a built-in theme
      Given a stored theme reuses the id of a built-in theme
      When the app lists the installed themes
      Then that stored theme is not listed

    @backlog @desktop
    Scenario: A theme chosen under an old id still resolves
      Given the stored theme choice names a theme by its old id
      When HAL-C2 starts
      Then the renamed theme is used

  # Upstream #14499: Dark+ and Light+ import under non-reserved ids instead of colliding with built-ins
  @backlog @shared @priority-low
  Scenario: Dark+ and Light+ import from VS Code
    Given the VS Code themes "Dark+" and "Light+"
    When the user imports them
    Then each imports under a non-reserved id and keeps its own label
    And they are not paired into one dual-mode theme

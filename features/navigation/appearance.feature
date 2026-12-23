# Sources:
#   https://github.com/pingdotgg/t3code/pull/28081
#   https://github.com/pingdotgg/t3code/pull/33795
#   https://github.com/pingdotgg/t3code/pull/22795
#   https://github.com/pingdotgg/t3code/pull/31318
#   https://github.com/pingdotgg/t3code/pull/24209
#   https://github.com/pingdotgg/t3code/pull/22100
#   https://github.com/pingdotgg/t3code/pull/24193
#   https://github.com/pingdotgg/t3code/pull/18814
#   https://github.com/pingdotgg/t3code/pull/9814
#   https://github.com/pingdotgg/t3code/pull/18288
#   https://github.com/pingdotgg/t3code/pull/26138
#   https://github.com/pingdotgg/t3code/pull/8011
#   https://github.com/pingdotgg/t3code/pull/15642
#   https://github.com/pingdotgg/t3code/pull/11594
#   https://github.com/pingdotgg/t3code/pull/27936
#   https://github.com/pingdotgg/t3code/pull/26559
#   docs/user/appearance.md (appearance, composer context, motion)
#   apps/web/src/components/settings/ThemeSettings.tsx (mode tiles, light and dark pairing)
#   apps/web/src/components/settings/SettingsPanels.tsx (AppearanceSettingsPanel: interface, motion, fonts)
#   apps/web/src/appearanceFonts.ts, apps/web/src/appearanceContrast.ts (font stacks, size limits, contrast)
#   apps/web/src/components/settings/PanelAnimationsPreview.tsx, SettingsFontPreviews.tsx (the previews beside the motion and font settings)
#   apps/web/src/components/settings/FontFamilyPicker.tsx
#   apps/web/src/components/CommandPalette.logic.ts (appearance.cycle, change theme)
#   packages/shared/src/keybindings.ts (theme.select, appearance.cycle)
#   apps/desktop-qt/src/native/ThemeController.cpp (the desktop's appearance, following the system, clearing a choice)
#   apps/desktop-qt/src/native/LayoutController.cpp (panels snap)
#   Settings panel: Settings › Appearance
#   apps/web/src/branding.ts, apps/web/src/branding.logic.ts (stage label, display name, Nightly server version pattern)
#   apps/web/src/components/SidebarStageBackdrop.tsx (environment stage pill label)
#   apps/web/index.html (the inline boot script: stored theme and appearance before the app mounts)
#   https://github.com/pingdotgg/t3code/pull/35442
#   https://github.com/pingdotgg/t3code/pull/35922
#   https://github.com/pingdotgg/t3code/pull/26888
#   https://github.com/pingdotgg/t3code/pull/28947

Feature: Appearance
  The user picks a theme, follows the system appearance or pins light or dark, and tunes
  contrast, fonts and motion. Appearance preferences belong to the device.

  Background:
    Given the user is using HAL-C2 on the desktop

  # Upstream #28081: theme changes no longer stop at windows without a title bar overlay.
  @backlog @desktop @priority-low
  Scenario: Theme changes reach every open window
    Given the desktop has a separate preview window open
    When the user changes from light to dark appearance
    Then every open window adopts the dark appearance

  Rule: Light, dark and system

    @desktop
    Scenario Outline: Choosing an appearance mode
      When the user chooses the <mode> appearance
      Then the app is drawn <result>

      Examples:
        | mode   | result                                  |
        | System | in the operating system's appearance    |
        | Light  | light                                   |
        | Dark   | dark                                    |

    # Upstream #24193: on Linux the System appearance missed live light and dark changes until restart.
    @desktop
    Scenario: System appearance follows the operating system as it changes
      Given the user chose the System appearance
      When the operating system switches to dark
      Then the app is drawn dark

    @desktop
    Scenario Outline: The appearance shortcut cycles through the modes
      Given the appearance is <from>
      When the user presses the appearance shortcut
      Then the appearance is <to>
      And the user is told "Appearance: <to>"

      Examples:
        | from   | to     |
        | System | Light  |
        | Light  | Dark   |
        | Dark   | System |

    @desktop
    Scenario: Holding the appearance shortcut does not spin through modes
      Given the appearance is System
      When the user holds the appearance shortcut down
      Then the appearance is Light

    @backlog @desktop
    Scenario: Appearance preferences stay on this device
      Given the user chose the Dark appearance on the desktop
      When the user opens HAL-C2 in a browser signed in to the same environment
      Then the browser keeps its own appearance

    # Legacy: apps/web/index.html (the inline boot script reads the stored theme before the app mounts)
    # Uncertain: a Qt window may paint from its stored settings by construction; kept so the ledger names the behaviour.
    @backlog @desktop
    Scenario: The first thing the window shows already uses the chosen theme and appearance
      Given the user chose the Dark appearance and a theme of their own
      When the user starts the desktop app
      Then the window is drawn in that theme from its first frame

    # Legacy: apps/web/index.html (an unknown stored theme is treated as "system")
    @backlog @desktop
    Scenario: A stored theme that no longer exists makes the window follow the system appearance
      Given the stored theme is one the app does not know
      When the user starts the desktop app
      Then the window follows the system's light or dark appearance

    @desktop
    Scenario Outline: Text fields can be made out in light and dark
      When the user chooses the <appearance> appearance
      Then a text field's outline has a contrast of at least 3 to 1 with what is around it
      And its hint has a contrast of at least 4.5 to 1

      Examples:
        | appearance |
        | Light      |
        | Dark       |

  Rule: Themes

    @desktop
    Scenario: Choosing a theme
      When the user chooses the "Nord" theme in Settings › Appearance
      Then the app uses "Nord"

    @desktop
    Scenario: Settings › Appearance marks the theme in use, the standard theme included
      Given the theme choice is "grove"
      When the user looks at the themes in Settings › Appearance
      Then only "grove" is marked as the theme in use, with a picture of the app in its colors for each appearance
      When the user picks the standard theme there
      Then the app uses the standard theme
      And only the standard theme is marked as the theme in use

    @desktop
    Scenario: The theme shortcut opens the theme picker without leaving the thread
      When the user presses the theme shortcut
      Then the theme picker opens over the thread
      And the current theme is marked "Current"

    @desktop
    Scenario: Different themes for light and dark
      When the user picks "Solarized" for light and "Nord" for dark
      And the appearance is Light
      Then the app uses "Solarized"
      When the appearance becomes Dark
      Then the app uses "Nord"

    @desktop
    Scenario: A theme with only one appearance fills only that half
      Given "Midnight" only has a dark palette
      When the user chooses "Midnight"
      Then "Midnight" is the dark theme
      And the light theme is unchanged

    @desktop
    Scenario: A theme choice that cannot be saved is reported
      Given the theme choice cannot be saved
      When the user chooses a theme
      Then the user is told "Couldn't save theme selection"

    @desktop
    Scenario: Clearing the theme choice returns to the standard theme
      Given the theme choice is "grove"
      When the theme choice is cleared
      Then the app uses the standard theme

    @desktop
    Scenario: Clearing one appearance's theme returns it to the theme choice
      Given the theme choice is "iris"
      And the theme choice is "ocean" for dark
      When the dark theme choice is cleared
      And the appearance choice becomes Dark
      Then the app uses "iris"

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (pickedModesFor, assignHalf)
    @desktop
    Scenario: A fresh install shows the standard theme as chosen for both appearances
      Given the user has never chosen a theme
      When the user opens Settings › Appearance
      Then the standard theme is marked as the light theme and as the dark theme

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (assignHalf with a null card)
    @desktop
    Scenario: Putting the standard theme on one appearance keeps the other appearance's theme
      Given the theme choice is "iris" for both appearances
      When the user picks the standard theme for dark
      Then the app uses the standard theme in dark
      And the app still uses "iris" in light

    # Legacy: apps/web/src/themePalette.ts (resolveThemeAppearance, resolveDesktopTheme)
    @desktop @priority-low
    Scenario Outline: A theme that has only one appearance is drawn in that appearance
      Given "Midnight" only has a dark palette and is the theme choice
      And the appearance is <mode>
      And the operating system is light
      Then the app is drawn dark

      Examples:
        | mode   |
        | System |
        | Light  |

    # Legacy: apps/web/src/themePalette.ts (parseThemeHalves)
    @desktop
    Scenario: A light or dark theme choice that names a theme that is gone is ignored
      Given the theme choice is "iris" and "nightfall" is chosen for dark
      When "nightfall" is no longer installed or published
      And the appearance becomes Dark
      Then the app uses "iris"

    # Legacy: apps/web/src/hooks/useSettings.ts (resolveEnvironmentIdentificationMode)
    @backlog @desktop @priority-low
    Scenario: A theme the user made shows the version pill where a built-in theme shows artwork
      Given environment identification is set to "Artwork"
      And the environment is a Nightly build
      When the user chooses a theme they imported or created
      Then the app shows a Nightly version pill
      And the setting still reads "Artwork"

    # Upstream #27936: the setting kept showing "Artwork" with no word that the theme overrode it.
    @backlog @desktop @priority-low
    Scenario: The artwork setting explains when the theme hides artwork
      Given environment identification is set to "Artwork"
      And the user chose a theme they imported or created
      When the user looks at the environment identification setting
      Then it explains that the current theme hides environment artwork
      When the user chooses a built-in theme
      Then the app shows the environment's artwork again

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (CustomThemeCollectionCard, variantNavigation)
    @backlog @desktop @priority-low
    Scenario: A theme collection offers its variants separately for light and dark
      Given the installed collection "Dusk" has the variants "Dusk Soft", "Dusk Bold" and "Dusk Night"
      When the user looks at the "Dusk" card
      Then the light variants and the dark variants can be chosen separately
      When the user picks "Dusk Bold" for light
      Then "Dusk Bold" is the light theme
      And the dark theme is unchanged

    # Legacy: apps/web/src/components/settings/ThemeSettings.tsx (selectCollectionDefaults)
    @backlog @desktop @priority-low
    Scenario: Choosing a theme collection uses its first light and first dark variants
      Given the installed collection "Dusk" has several light and dark variants
      When the user chooses the "Dusk" card
      Then the first light variant becomes the light theme
      And the first dark variant becomes the dark theme

    # Upstream #26888: sent user messages overrode the active theme's messageForeground color with the global foreground color.
    @backlog @desktop @priority-low
    Scenario: Sent user messages use the active theme's message foreground color
      Given the active theme sets a distinct "messageForeground" color
      When the user views a sent user message in the timeline
      Then the message text renders in the theme's "messageForeground" color rather than the global foreground color

    # Upstream #31318: legacy theme alias lookup read inherited Object.prototype properties such
    # as "constructor", preventing a published environment theme with that ID from being selected.
    @backlog @desktop @priority-low
    Scenario: Published environment themes whose IDs match JavaScript property names stay selectable
      Given the MC publishes an environment theme whose ID is "constructor"
      When the user selects that theme in Appearance settings and reloads
      Then the published "constructor" theme is applied and restored instead of falling back to the default palette

  Rule: Layouts

    @desktop
    Scenario: The layouts are shown as pictures with what each is
      When the user looks at the layouts in Settings › Appearance
      Then each layout has a picture and a line on what it is
      And the "Built-in" layout is said to be "In use"

    @desktop
    Scenario: A layout is tried before it is kept
      Given the user looks at the layouts in Settings › Appearance
      When the user presses "Try" on the "Minimal" layout
      Then the "Minimal" layout is said to be "Trying it"
      And the "Built-in" layout is said to be "What you had"
      And the "Minimal" layout offers "Keep" and "Back to what I had"
      When the user presses "Keep" on the "Minimal" layout
      Then the "Minimal" layout is said to be "In use"
      And the "Built-in" layout offers "Try"

    @desktop
    Scenario: Going back from a layout leaves the one the user had
      Given the user looks at the layouts in Settings › Appearance
      When the user presses "Try" on the "Terminal" layout
      And the user presses "Back to what I had" on the "Terminal" layout
      Then the "Built-in" layout is said to be "In use"
      And the "Terminal" layout offers "Try"

    @desktop
    Scenario: The layouts are in the command palette
      Given the HAL-C2 home has no shell layout of the user's
      And the released app starts
      When the user runs "Change layout" from the palette
      Then the palette shows the "Change layout" submenu
      When the user chooses "Minimal"
      Then the user sees an "info" toast "Trying the Minimal layout"
      And the toast "Trying the Minimal layout" offers "Keep" and "Back to what I had"

  Rule: Interface

    @desktop
    Scenario Outline: Interface sliders change the look
      When the user sets <setting> to <value>
      Then <effect>

      Examples:
        | setting       | value | effect                                           |
        | glass opacity | 50    | toasts and floating buttons are more see-through |

      # Contrast runs from 50 to 200 (packages/contracts settings.ts), so 20 is not a
      # value the row can take, and below 100 it softens rather than sharpens.
      @backlog @priority-low
      Examples: Not drawn by the desktop yet
        | setting       | value | effect                                   |
        | contrast      | 20    | text and borders stand out more          |

    @backlog @desktop @priority-low
    Scenario Outline: Interface sliders keep to their range
      When the user drags <setting> to its <end>
      Then <setting> is <value>

      Examples:
        | setting          | end     | value  |
        | contrast         | minimum | 50%    |
        | contrast         | maximum | 200%   |
        | glass opacity    | minimum | 40%    |
        | glass opacity    | maximum | 100%   |
        | panel animations | minimum | 0 ms   |
        | panel animations | maximum | 400 ms |

    # Upstream #11594. Mobile has no fixed-width chat column, so the setting is desktop-only.
    @backlog @desktop
    Scenario Outline: The chat column follows the chat width setting
      When the user chooses <width> as the chat width
      Then the chat timeline and composer use <columns>

      Examples:
        | width       | columns             |
        | Comfortable | the standard column |
        | Wide        | a wider column      |
        | Full        | the full window     |

    @backlog @desktop
    Scenario: Restore defaults puts the chat width back to Comfortable
      Given the chat width is Full
      When the user restores the default settings
      Then the chat width is Comfortable

    @desktop
    Scenario Outline: The environment can be identified at a glance
      When the user sets environment identification to "<mode>"
      And the environment is a Nightly build
      Then <outcome>

      Examples:
        | mode         | outcome                                        |
        | Artwork      | the app shows the Nightly artwork              |
        | Version pill | the app shows a Nightly version pill           |
        | None         | the app shows no environment marker            |

    @backlog @desktop @priority-low
    Scenario Outline: The environment's version decides whether it is a Nightly build
      Given the app's own stage is "Alpha"
      And the primary environment runs version "<version>"
      When the user looks at which stage the app shows
      Then the app shows the "<stage>" stage

      Examples:
        | version                   | stage   |
        | 1.4.0-nightly.20260901.3  | Nightly |
        | 1.4.0-preview.20260901.3  | Nightly |
        | 1.4.0                     | Alpha   |
        | 1.4.0-nightly.3           | Alpha   |

    @desktop
    Scenario Outline: A development build is identified as Dev
      Given the app's own stage is "Dev"
      When the user sets environment identification to "<mode>"
      Then <outcome>

      Examples:
        | mode         | outcome                                 |
        | Artwork      | the app shows "DEV" by the wordmark     |
        | Version pill | the app shows a Dev version pill        |
        | None         | the app shows no environment marker     |

    # Upstream #26138: on a release build the setting was hidden, so no artwork could be turned on.
    @backlog @desktop @priority-low
    Scenario Outline: Any build can show the Nightly or Dev artwork
      Given the app is a <build> build
      When the user sets environment identification to "<mode>"
      Then the app shows the <art> artwork

      Examples:
        | build   | mode            | art     |
        | release | Nightly artwork | Nightly |
        | release | Dev artwork     | Dev     |
        | Dev     | Nightly artwork | Nightly |

    # Upstream #26138
    @backlog @desktop @priority-low
    Scenario: A release build shows no environment marker until the user picks one
      Given the app is a release build and the user has not set environment identification
      Then the app shows no environment marker

    # A rice's sidebar can leave off the brand band (Sidebar.showBrand); the
    # stage moves above the list then.
    @desktop @mobile @backlog-mobile @priority-low
    Scenario Outline: A shell without the brand band still shows which build it is
      Given the app's own stage is "Dev"
      And the user's shell leaves off the sidebar's brand band
      When the user sets environment identification to "<mode>"
      Then <outcome>

      Examples:
        | mode         | outcome                                    |
        | Artwork      | the sidebar shows a "Dev" pill above the list |
        | Version pill | the sidebar shows a "Dev" pill above the list |
        | None         | the sidebar shows no stage above the list  |

    # Upstream #24209: the sidebar logo was announced as "Go to threads" though it opens the new
    # task screen, and its name left out the brand the user sees.
    @backlog @desktop @priority-low
    Scenario: The sidebar's logo is announced by the brand it shows
      When a screen reader or voice control reaches the sidebar's logo
      Then it is named "HAL-C2 home"
      And activating it opens the new task screen

    @desktop
    Scenario Outline: The app's name carries its stage unless it is the latest release
      Given the app's stage is "<stage>"
      When the user looks at the app's name
      Then the app's name reads "<name>"

      Examples:
        | stage   | name              |
        | Latest  | HAL-C2            |
        | Nightly | HAL-C2 (Nightly)  |
        | Dev     | HAL-C2 (Dev)      |

      # The desktop has no Alpha stage of its own yet.
      @backlog @priority-low
      Examples: Not yet on the desktop
        | stage   | name              |
        | Alpha   | HAL-C2 (Alpha)    |

    # The hosted web app's channel is a browser-tab concern (apps/web/src/branding.ts,
    # VITE_HOSTED_APP_CHANNEL); the Qt desktop has no hosted build.
    @dropped @desktop
    Scenario: A hosted app is labelled with the release channel it was built for
      Given the hosted app was built for the "nightly" channel
      When the user looks at the app's stage
      Then the app shows the "Nightly" stage

    @desktop
    Scenario Outline: Diff colors can be changed
      When the user sets diff colors to "<scheme>"
      Then added and removed lines are shown in <colors>

      Examples:
        | scheme        | colors          |
        | Red & green   | green and red   |
        | Blue & orange | blue and orange |

    # Upstream #18288: diff counts follow the selected colour palette
    @backlog @desktop @priority-low
    Scenario: Added and removed line counts use the chosen diff colors
      Given the user has chosen other diff colors
      When the user looks at a thread's changes and at a file change's details
      Then the added and removed line counts use the chosen colors

    @desktop
    Scenario: Composer context stays visible after the first message
      Given the user turned on composer context
      When the user sends the first message in a new thread
      Then branch and worktree controls stay visible below the composer

    @desktop
    Scenario: Composer context retreats by default
      Given composer context is off
      When the user sends the first message in a new thread
      Then branch and worktree controls are hidden

    @desktop
    Scenario Outline: An appearance setting can be put back to its default
      Given the user changed <setting>
      When the user resets <setting>
      Then <setting> is back to its default

      Examples:
        | setting                    |
        | contrast                   |
        | glass opacity              |
        | environment identification |
        | diff colors                |
        | composer context           |
        | panel animations           |
        | font smoothing             |
        | word wrapping              |

    # Upstream #28947: raising the appearance contrast setting did not strengthen diff row, gutter and word-emphasis contrast.
    @backlog @desktop @priority-low
    Scenario: Raising interface contrast strengthens diff colors without hurting readability
      Given the user opens diffs in the thread Changes view or pull request Code tab
      When the user raises the appearance contrast setting
      Then added and removed diff rows, gutters and dark-mode word highlights gain stronger contrast while syntax text stays readable

  Rule: Motion

    # Upstream #33795: audio and server spinners respect reduced motion.
    @backlog @desktop @mobile @priority-low
    Scenario: Audio loading and server shutdown respect reduced motion
      Given reduced motion is enabled
      When audio is loading while a server is stopping
      Then both operations show their progress without animation

    @desktop
    Scenario: Panels open and close immediately by default
      When the user toggles the sidebar
      Then the sidebar appears without animation

    @desktop
    Scenario: Panel animations can be slowed down
      When the user sets panel animations to 200 ms
      And the user toggles the right panel
      Then the right panel slides open over 200 ms

    @desktop
    Scenario: Panel animations respect reduced motion
      Given the operating system asks for reduced motion
      And panel animations are set to 200 ms
      When the user toggles the right panel
      Then the right panel opens immediately
    # Upstream #22100: the merge and stop controls of a thread spun with raw icons that ignored reduced motion.
    @backlog @desktop @priority-low
    Scenario: A thread's merge and stop controls do not spin with reduced motion or out of sight
      Given the operating system asks for reduced motion
      When the user merges a thread back or stops it
      Then its control shows that it is busy without spinning
      And without reduced motion it spins only while it is in view


    @desktop
    Scenario: Switching threads never replays panel transitions
      Given panel animations are set to 200 ms
      When the user switches to a thread with a different panel layout
      Then the panels snap to that thread's layout

    # Legacy: apps/web/src/components/settings/PanelAnimationsPreview.tsx
    @backlog @desktop @priority-low
    Scenario: The motion setting previews its duration and can be replayed
      Given panel animations are set to 200 ms
      When the user looks at the panel animation setting
      Then a small preview opens and closes its panels over 200 ms
      When the user activates the preview
      Then the preview plays again
      And the preview does not animate when the operating system asks for reduced motion

    # Upstream #18814: some status dots kept pulsing with Reduce Motion on.
    @backlog @desktop
    Scenario: Status dots stay still when the system asks for reduced motion
      Given the operating system asks for reduced motion
      When a thread is working and the connection is reconnecting
      Then the thread's and the connection's status dots show without pulsing

    # Upstream #35442: in a narrow window, the mobile-style sidebar sheet animated over 200 ms
    # even when panel animation duration was 0 ms or reduced motion was requested.
    @backlog @desktop @priority-low
    Scenario: The narrow-window sidebar sheet obeys disabled panel animations
      Given the window is narrow enough to show the sidebar as an overlay sheet
      And panel animation duration is 0 ms or the system asks for reduced motion
      When the user opens or closes the sidebar sheet
      Then the sheet appears and disappears immediately without fading or sliding
      But when panel animations are enabled, navigating from a sheet item still animates it closed

  Rule: Fonts and text

    @desktop
    Scenario Outline: Font preferences change their part of the app
      When the user sets the <font> font to "<family>" at <size>
      Then <area> uses "<family>" at <size>

      Examples:
        | font      | family         | size | area                                      |
        | interface | Inter          | 14   | everything outside code and the terminal  |
        | prompt    | Inter          | 15   | the composer                              |
        | code      | JetBrains Mono | 13   | code blocks and diffs                     |
        | terminal  | JetBrains Mono | 12   | the terminal                              |

    @desktop
    Scenario Outline: Controls grow with larger text
      Given a button, a text field and the settings navigation are on screen
      When <larger text>
      Then their text is larger and none of it is cut off

      Examples:
        | larger text                                    |
        | the user sets the interface font size to 20    |
        | the system asks for text twice as large        |

    @desktop
    Scenario Outline: A settings page fits a small window at twice the text size
      Given the <page> settings are on screen in a small window
      When the system asks for text twice as large
      Then nothing on the page runs past its right edge

      Examples:
        | page           |
        | General        |
        | Keybindings    |
        | Integrations   |
        | Source Control |
        | Cluster        |
        | Diagnostics    |

    @desktop
    Scenario: A new interface font reaches the text already on screen
      Given a label that names no font is on screen
      When the user sets the interface font to "Inter" at 14
      Then the label is written in "Inter"

    # Upstream #8011: the file trees held a fixed size; at the default interface size they read
    # three quarters of it.
    @backlog @desktop @priority-low
    Scenario: File trees grow and shrink with the interface font size
      Given the Files tree and a diff's file tree are open
      When the user sets the interface font size from 16 to 20
      Then the names in both trees grow from 12 to 15

    @desktop
    Scenario: A font preference can be reset to the system font
      Given the user set the interface font to "Inter"
      When the user resets the interface font
      Then the interface uses the system default font

    # Upstream #9814: filtering the font picker keeps the keyboard highlight on the matches.
    @backlog @desktop @priority-low
    Scenario: A filtered font list can be picked from the keyboard
      Given the user opens the interface font picker
      When the user types "Jet"
      Then the first matching font is highlighted
      And pressing Enter applies it and closes the picker

    # Legacy: apps/web/src/components/settings/SettingsFontPreviews.tsx
    @backlog @desktop
    Scenario Outline: Each font setting previews the surface it changes
      When the user looks at the <font> font setting
      Then a preview shows <preview> in the chosen family and size
      And changing the family or size updates the preview at once

      Examples:
        | font      | preview                                         |
        | prompt    | a prompt with a skill and file links, editable  |
        | code      | a small diff                                    |
        | terminal  | a terminal sample                               |

    @desktop
    Scenario: Font smoothing is offered only on macOS
      Given the user is on Linux
      Then font smoothing is not offered

    @desktop
    Scenario: Word wrap applies to code
      When the user turns on word wrap
      Then long lines in code blocks, tables, diffs and file previews wrap instead of scrolling

    @backlog @desktop
    Scenario: Typography starts as one interface font and one monospace font
      When the user opens the typography settings
      Then the user sees an interface font and a monospace font
      And the prompt follows the interface font
      And the terminal follows the monospace font

    # Upstream #26559: with separate fonts off, the prompt kept its own hidden 14px size.
    @backlog @desktop
    Scenario: The prompt grows with the interface font size until fonts are set apart
      Given advanced typography is off
      When the user sets the interface font size from 16 to 20
      Then the prompt's text grows with the interface's
      And with advanced typography on, the prompt keeps its own font and size

    @backlog @desktop
    Scenario: Advanced typography separates the prompt and terminal fonts
      Given the user set the monospace font to "JetBrains Mono"
      When the user turns on advanced typography
      Then the prompt, code and terminal fonts and sizes can be set one by one
      And leaving the terminal font empty uses the terminal's default instead of the code font

    @backlog @desktop @priority-low
    Scenario: The advanced typography choice stays on this device
      Given the user turned on advanced typography
      When the user restarts HAL-C2
      Then advanced typography is still on

    @backlog @desktop @priority-low
    Scenario: Jumping to an advanced font setting from search shows it
      Given advanced typography is off
      When the user opens the terminal font from settings search
      Then advanced typography turns on
      And the terminal font setting is shown

    @backlog @desktop
    Scenario Outline: Font sizes stay within a range that keeps the layout intact
      When the user sets the <font> font size to <value>
      Then the <font> font size is <result>

      Examples:
        | font      | value | result |
        | interface | 8     | 12     |
        | interface | 30    | 20     |
        | prompt    | 8     | 12     |
        | prompt    | 30    | 20     |
        | code      | 4     | 10     |
        | code      | 30    | 18     |
        | terminal  | 4     | 8      |
        | terminal  | 30    | 20     |

    @backlog @desktop
    Scenario: A font that is not installed is flagged and not applied
      Given the interface font is "Inter"
      When the user types "Nonexistent Sans" as the interface font and pauses
      Then the field is marked as not found
      And the interface keeps using "Inter"

    @backlog @desktop
    Scenario: A font is only applied once typing pauses
      When the user types a font name letter by letter
      Then the interface does not reflow with each letter
      And the font is applied after a short pause or when the field loses focus

    # Legacy: apps/web/src/components/settings/SettingsPanels.tsx (font family field: Enter, Escape, maxLength)
    @backlog @desktop
    Scenario: Enter applies a typed font at once
      Given the interface font is "Inter"
      When the user types "Helvetica" as the interface font and presses Enter
      Then the interface uses "Helvetica" without waiting for the pause

    @backlog @desktop
    Scenario: Escape throws away a font name that was not applied yet
      Given the interface font is "Inter"
      When the user types "Helv" in the interface font field and presses Escape
      Then the field shows "Inter" again
      And the interface keeps using "Inter"
      And the settings page stays open

    @backlog @desktop
    Scenario: A font name is limited to 200 characters
      When the user types a font name longer than 200 characters in the interface font field
      Then the field keeps only the first 200 characters

    @backlog @desktop
    Scenario: Clearing a font name returns to the default
      Given the interface font is "Inter"
      When the user clears the interface font field
      Then the interface uses the default font

    @backlog @desktop
    Scenario: The terminal only accepts a fixed-width font
      When the user sets the terminal font to a proportional font such as "Inter"
      Then the font is not applied
      And the terminal keeps its current font

    @backlog @desktop
    Scenario: A font list is tried in order and falls back to the default
      When the user sets the interface font to "Inter, Helvetica"
      Then text is drawn in "Inter", then "Helvetica", then the default font for any missing characters

    @backlog @desktop
    Scenario: The default font is named for this computer
      Given no interface font is set
      When the user opens the interface font setting
      Then it shows which font the default resolves to on this computer

    @backlog @desktop
    Scenario: Fonts can be picked from the installed list
      Given the computer lets HAL-C2 list installed fonts
      When the user opens the code font setting
      Then only fixed-width installed fonts are offered
      And the user can search them
      And a search with no match says "No fonts found."

    @backlog @desktop @priority-low
    Scenario: Without a font list the user types the font name
      Given the computer does not let HAL-C2 list installed fonts
      When the user opens the interface font setting
      Then a plain field accepts a font family name

  @backlog @desktop @priority-low
  Scenario: Only the chosen font family is validated
    Given the user can list every installed font family
    When they pick one
    Then only that family is checked as monospace
    And a proportional pick is refused and the previous font stays

    # Upstream #35922: changing the Word wrap default in Settings did not update already-open
    # code blocks, diffs, or pull request code views until reopened.
    @backlog @desktop
    Scenario: Open code blocks and diffs follow a changed word wrap default while keeping local overrides
      Given a thread code block and a diff view are open using the default word wrap setting
      And another open diff view has an explicit local word wrap override
      When the user changes the Word wrap setting in Appearance
      Then the open views using the default update immediately to match the new setting
      And the view with a local override keeps its chosen wrap state

    # Upstream #22795: in short windows, the font picker kept a fixed inner height so its list
    # clipped fonts at the bottom and hid top entries when scrolling back up.
    @backlog @desktop @priority-low
    Scenario: The font picker scrolls to every font in a short window
      Given the Settings window is shorter than the full font list
      When the user opens the font picker and scrolls to the bottom and back to the top
      Then every font from the default entry to the last entry is reachable without clipping

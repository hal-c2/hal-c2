# Sources:
#   https://github.com/pingdotgg/t3code/pull/39217
#   https://github.com/pingdotgg/t3code/pull/39126
#   https://github.com/pingdotgg/t3code/pull/37781
#   https://github.com/pingdotgg/t3code/pull/36724
#   https://github.com/pingdotgg/t3code/pull/36680
#   https://github.com/pingdotgg/t3code/pull/38150
#   https://github.com/pingdotgg/t3code/pull/39296
#   https://github.com/pingdotgg/t3code/pull/37843
#   https://github.com/pingdotgg/t3code/pull/37981
#   https://github.com/pingdotgg/t3code/pull/36696
#   https://github.com/pingdotgg/t3code/pull/36656
#   https://github.com/pingdotgg/t3code/pull/26324
#   docs/user/appearance.md (Environment themes, Publish a theme)
#   https://github.com/pingdotgg/t3code/pull/32405
#   apps/server-ex/lib/hal_c2/environment_themes.ex
#   apps/tui/src/host/features/appearance.ts (the terminal client follows the default)
#   apps/server-ex/lib/hal_c2/settings.ex (notify_themes)
#   apps/server-ex/lib/hal_c2/web/protocol.ex (config.themes)
#   apps/server/src/cli/theme.ts (hal-c2 theme set, clear, show)
#   apps/server/src/environmentTheme.ts (published theme limits: count, size, total size)
#   docs/internals/desktop-qt.md (theme.json ricing contract)
#   apps/desktop-qt/src/ThemeStore.cpp
#   apps/desktop-qt/src/native/ThemeController.cpp (follows the themes its own MC publishes)
#   https://github.com/pingdotgg/t3code/pull/34700
#   https://github.com/pingdotgg/t3code/pull/35247
#   https://github.com/pingdotgg/t3code/pull/36042

Feature: Environment themes and the desktop shell theme
  A machine can publish themes for the clients it serves, and set a default that connected
  clients switch to. The desktop shell also follows a theme file that theme managers write.

  # Upstream #36696: theme CSS checks allow url() inside a quoted data: address.
  # HAL-C2 publishes theme colours for QML and has no web stylesheet.
  @dropped @mc
  Scenario: A theme stylesheet can embed a gradient reference in an SVG
    When a theme contains a quoted SVG data address with "url(%23g)" inside
    Then the stylesheet is accepted without allowing remote resources

  Rule: Publishing themes from the MC

    @mc
    Scenario: A theme file in the themes folder is published
      Given the MC's themes folder is empty
      When "nightfall.json" with a dark palette is written into the themes folder
      Then within a few seconds the MC publishes a theme with the id "nightfall"

    # Upstream #32405: a theme file saved as "UTF-8 with BOM", as Windows PowerShell 5 writes it, was
    # skipped by the watcher and refused by "theme set", though the MC's other JSON files read fine.
    @mc @priority-low
    Scenario: A theme file that starts with a byte-order mark is published
      When "notepad.json", a valid theme saved with a UTF-8 byte-order mark, is written into the themes folder
      Then within a few seconds the MC publishes a theme with the id "notepad"
      And "hal-c2 theme set" publishes the same file

    @mc
    Scenario: Clients watching the MC receive the new set
      Given a client is watching the MC's configuration
      When a theme file is added to the themes folder
      Then the client receives the updated list of published themes

    @mc
    Scenario: Updating a theme file republishes its colors
      Given the MC publishes "nightfall"
      When the user changes the accent in "nightfall.json"
      Then the published "nightfall" has the new accent

    @mc
    Scenario: Removing a theme file stops publishing it
      Given the MC publishes "nightfall"
      When "nightfall.json" is deleted
      Then "nightfall" is no longer published

    @mc
    Scenario: The short format names only canvas and accent
      When a theme file gives only a name, an appearance, a canvas and an accent
      Then the theme is published

    @mc
    Scenario Outline: Unusable theme files are skipped without an error
      When a theme file that is <problem> is written into the themes folder
      Then it is not published
      And the other themes are still published

      Examples:
        | problem                              |
        | not valid JSON                       |
        | without any colors                   |
        | larger than 32 KB                    |
        | a symbolic link                      |
        | named system.json                    |
        | named after a built-in theme         |
        | named with capital letters           |

    @mc
    Scenario: Only a bounded number of themes is published
      When 40 valid theme files are written into the themes folder
      Then at most 32 themes are published

    @mc
    Scenario: Published themes are bounded in total size
      When valid theme files of 30 KB each are written into the themes folder
      Then the published themes together stay within 192 KB
      And the files that do not fit are not published

    # Upstream #37781: the limit on theme CSS is 100,000 characters, and published themes together may take 2 MiB.
    # Upstream #36656: theme CSS raised its cap from 20,000 to 50,000 characters and derived the
    # per-file (316,384 bytes) and total published theme size limits from that cap.
    # Dropped: the clients are QML and a terminal, and none of them can apply CSS (#3981).
    @dropped @mc @priority-low
    Scenario: A published theme may include up to 100,000 characters of custom CSS
      Given a theme definition carries up to 100,000 characters of custom CSS
      When the MC validates and publishes that theme
      Then the theme is accepted within the expanded per-file and total published size caps
      And a theme whose custom CSS exceeds 100,000 characters is rejected

    # Upstream #39217: valid CSS was refused when a string held an escaped quote or "/*".
    # Dropped: the clients are QML and a terminal, and none of them can apply CSS (#3981).
    @dropped @mc @priority-low
    Scenario: Theme CSS that only quotes an import is accepted
      Given a theme whose CSS holds the text "@import" inside a string with an escaped quote
      When the MC validates and publishes that theme
      Then the theme is accepted

    # Upstream #36680: a theme could hold no picture larger than about 37 KB. Upstream shows it with CSS; here the clients draw it.
    @backlog @mc @desktop @priority-low
    Scenario: A picture beside a theme file is that theme's background
      Given the themes folder holds "nightfall.json" and the 4K picture "nightfall.jpg"
      When the user chooses "nightfall"
      Then the conversation is drawn over that picture at its full size
      And the picture is fetched apart from the theme, which is published as quickly as one without it
      And a JPEG, PNG or WebP of up to 16 MB is taken, and a link to a file elsewhere is not

    # Upstream #39296: theme CSS whose text held an escaped quotation mark was thrown away.
    # Dropped: the clients are QML and a terminal, and none of them can apply CSS (#3981).
    @dropped @mc @priority-low
    Scenario: A theme's custom CSS keeps text with escaped quotation marks
      Given a theme's custom CSS adds the text "Theme preview: \"ready\""
      When a client applies that theme
      Then the text is shown with its quotation marks
      And an address outside the theme is still refused

  Rule: Following published themes

    # Upstream #26324: with no environment of its own, the desktop ignored themes from this machine's
    # service. HAL-C2's desktop always pairs with an MC, and follows the themes that MC publishes.
    @desktop
    Scenario: Selecting a published theme follows its updates
      Given the user selected the published theme "nightfall"
      When the server updates "nightfall"
      Then the app shows the updated colors

    # Upstream #36680: replacing or deleting the picture shows at once.
    @backlog @mc @desktop @priority-low
    Scenario: A theme's background picture follows its file
      Given the user chose the published theme "nightfall", which has a background picture
      When the picture beside "nightfall" is replaced
      Then the app shows the new picture without a restart
      When the picture is deleted or the user chooses another theme
      Then the app shows no background picture

    @desktop
    Scenario: Duplicating a published theme makes an independent copy
      Given the server publishes "nightfall"
      When the user duplicates "nightfall"
      Then the user has an editable copy that does not change when the server updates "nightfall"

    @desktop
    Scenario: A saved custom theme with the same id wins
      Given the user saved a custom theme with the id "nightfall"
      And the server publishes "nightfall"
      Then the app uses the user's saved "nightfall"

    # Upstream #37981: a saved theme was drawn over the background picture of a published one with its id.
    @backlog @desktop @priority-low
    Scenario: A saved theme does not take the background picture of a published one
      Given the user saved a custom theme with the id "nightfall" that has no background picture
      And the server publishes "nightfall" with one
      When the user chooses the saved "nightfall"
      Then no background picture is shown

    @desktop
    Scenario: A theme that stops being published falls back to the standard theme
      Given the user selected the published theme "nightfall"
      When the server stops publishing "nightfall"
      Then the app uses the standard theme

    @desktop
    Scenario: A published theme stays chosen across a reconnect
      Given the user selected the published theme "nightfall"
      When the MC drops the connection
      And the desktop reconnects to the MC
      Then the app uses the published "nightfall"

    @desktop
    Scenario: Extra connections do not impose their themes
      Given the user connected a second environment that publishes "sunrise"
      Then "sunrise" is not offered

    # Upstream #36042: launching the app with a published environment theme selected flashed the
    # default palette until the server reconnected and re-published the theme.
    @backlog @desktop
    Scenario: A selected published environment theme paints from the first frame on launch
      Given the user previously selected a published environment theme "nightfall"
      When the desktop app launches again before the MC finishes reconnecting
      Then the first painted frame already uses the cached "nightfall" theme palette

    # Upstream #37843: a theme's background picture that failed to download once stayed missing.
    @backlog @desktop @priority-low
    Scenario: A theme's background picture that failed to download is tried again
      Given the user chose a published theme with a background picture, and downloading the picture failed
      Then the download is tried again after 1, 2, 4 and 8 seconds
      And once more whenever the connection comes back, until the picture is shown
      But choosing another theme stops the tries

    # Upstream #35247: agents can read available themes and styling guidance, publish or switch
    # environment themes and switch light/dark/system mode. Upstream's themes also carry custom styling
    # (CSS), which no HAL-C2 client can apply (#3981).
    @backlog @mc @desktop
    Scenario: An agent reads themes, applies a new theme, and switches light or dark mode
      Given an agent has environment settings permission on the MC
      When the agent reads the server's themes and styling guide
      And applies a new theme with palette colors or switches to dark mode
      Then the theme is published on the MC and connected clients switch to it immediately

    # Upstream #36724: an agent could switch to any theme but not back to the one HAL-C2 comes with.
    @backlog @mc @desktop
    Scenario: An agent switches back to the theme HAL-C2 comes with
      Given an agent applied a theme of its own, "agent-look"
      When the agent reads the server's themes
      Then the theme HAL-C2 comes with is listed among them
      When the agent applies it
      Then connected clients switch to it

    # Upstream #38150: "@import" written inside a string is text, not a load.
    # Upstream #35247: theme custom styling dropped remote URLs, @import, and image-set loads so an
    # imported theme or prompt-injected agent cannot exfiltrate screen state to another host.
    # Dropped: the clients are QML and a terminal, and none of them can apply CSS (#3981).
    @dropped @desktop @priority-high
    Scenario: Theme custom styling rejects remote resource loads
      Given a theme includes custom styling rules referencing remote URLs or external imports
      When a client applies that theme
      Then any rule that could load a remote resource is dropped while safe inline styling still applies

  Rule: A default theme set on the server

    @mc
    Scenario: Setting a default switches connected clients
      Given two clients are connected
      When the server operator runs "hal-c2 theme set nightfall"
      Then both clients switch to "nightfall"

    @mc
    Scenario: An offline client applies the default when it reconnects
      Given a client is offline
      When the server operator runs "hal-c2 theme set nightfall"
      And the client reconnects
      Then the client switches to "nightfall"

    @mc
    Scenario: A client applies a default only once
      Given the server default is "nightfall" and the client applied it
      When the user chooses "Nord"
      And the client reconnects
      Then the client keeps "Nord"

    @mc
    Scenario: Setting the same default again reapplies it
      Given the server default is "nightfall" and the user switched to "Nord"
      When the server operator runs "hal-c2 theme set nightfall" again
      Then the client switches to "nightfall"

    @mc
    Scenario: Clearing the default leaves current themes alone
      Given the server default is "nightfall"
      When the server operator runs "hal-c2 theme clear"
      Then no default is set
      And every client keeps its current theme

    @tui
    Scenario: The terminal client switches when the default is set while it is connected
      Given the terminal client is connected and its environment publishes "nightfall"
      When the environment's default theme is set to "nightfall"
      Then the terminal client is painted in "nightfall"

    @tui
    Scenario: The terminal client applies a default set while it was offline
      Given the terminal client is connected and its environment publishes "nightfall"
      And the terminal client loses its connection
      When the environment's default theme is set to "nightfall"
      And the terminal client reconnects
      Then the terminal client is painted in "nightfall"

    @tui
    Scenario: The terminal client keeps the user's later pick until the default is set again
      Given the terminal client is connected and its environment publishes "nightfall"
      And the environment's default theme is set to "nightfall"
      When the user switches the terminal client to "Gruvbox dark"
      And the terminal client is restarted
      Then the terminal client keeps "Gruvbox dark"
      When the environment's default theme is set to "nightfall"
      Then the terminal client is painted in "nightfall"
      When the terminal client is restarted
      Then the terminal client is painted in "nightfall"

    @mc
    Scenario: Showing the default and published themes
      # A default is set first so the listing has something to show.
      Given the server default is "nightfall"
      When the server operator runs "hal-c2 theme show"
      Then the default theme and every published theme are listed

    @mc @priority-low
    Scenario: Setting a theme from a file publishes it and makes it the default
      Given the file "~/themes/nightfall.json" holds a valid theme
      When the server operator runs "hal-c2 theme set ~/themes/nightfall.json"
      Then the MC publishes a theme with the id "nightfall"
      And connected clients switch to "nightfall"

    @mc @priority-low
    Scenario: A theme file can be published under another id
      Given the file "~/themes/draft.json" holds a valid theme
      When the server operator runs "hal-c2 theme set ~/themes/draft.json --id nightfall"
      Then the MC publishes a theme with the id "nightfall"
      And "nightfall" is the default

    @mc @priority-low
    Scenario: Setting an id that is not published lists the published ones
      Given the themes "nightfall" and "dawn" are published
      When the server operator runs "hal-c2 theme set midnight"
      Then the command fails saying "midnight" is not published
      And it lists "nightfall" and "dawn"
      And it says a theme is published by passing a theme file instead of an id
      And no default is set

    @mc @priority-low
    Scenario: A path that does not exist is an error, not a theme id
      When the server operator runs "hal-c2 theme set ~/themes/missing.json"
      Then the command fails saying the file does not exist
      And no default is set

    @mc @priority-low
    Scenario Outline: A theme file the MC would not publish is refused by the command
      Given the file "~/themes/nightfall.json" is <problem>
      When the server operator runs "hal-c2 theme set ~/themes/nightfall.json"
      Then the command fails and says why
      And nothing is published
      And no default is set

      Examples:
        | problem                                   |
        | not valid JSON                            |
        | without any colors                        |
        | larger than 32 KB                         |
        | a named pipe instead of a regular file    |
        | named with capital letters                |
        | named after a built-in theme              |

    @mc @priority-low
    Scenario: A theme file reached through a symbolic link is published from its target
      Given "~/themes/current.json" is a symbolic link to a valid theme file
      When the server operator runs "hal-c2 theme set ~/themes/current.json --id nightfall"
      Then the MC publishes "nightfall" with the target's colors

    @mc @priority-low
    Scenario: Publishing again replaces the earlier file, and a failure keeps the earlier one
      Given the theme "nightfall" is published
      And the MC's settings cannot be written
      When the server operator runs "hal-c2 theme set ~/themes/nightfall.json" with new colors
      Then the command fails
      And "nightfall" is still published with its earlier colors

    # Upstream #39126: a folder with the theme's file name was moved away and its files went with it.
    @backlog @mc @priority-low
    Scenario: A folder with the theme's file name is left alone
      Given the themes folder holds a folder named "nightfall.json" with the file "notes.txt" in it
      When the server operator runs "hal-c2 theme set ~/themes/nightfall.json"
      Then the command fails saying a folder is in the way
      And "notes.txt" is still where it was
      And no default is set

    @mc @priority-low
    Scenario: Setting a theme keeps the rest of the settings file
      Given the MC's settings file holds a key this version does not know
      When the server operator runs "hal-c2 theme set nightfall"
      Then the settings file still holds that key
      And it names "nightfall" as the default theme

    @mc @priority-low
    Scenario: A settings file that cannot be read stops the command
      Given the MC's settings file is not valid JSON
      When the server operator runs "hal-c2 theme set nightfall"
      Then the command fails saying the settings cannot be read
      And the settings file is left exactly as it was

    @mc @priority-low
    Scenario Outline: Showing the default theme says when nothing is set or published
      Given <state>
      When the server operator runs "hal-c2 theme show"
      Then the output says <result>

      Examples:
        | state                           | result                                           |
        | no default theme is set         | the environment theme is not set                 |
        | no theme is published           | none is published and where to put one           |

    # Upstream #34700: running the theme CLI with no --base-dir or home override always wrote to
    # userdata even when only a default-home dev server was running.
    @mc @priority-low
    Scenario: The theme command updates a running dev server in the default home
      Given no explicit base directory is given and no userdata server is running
      And a dev server is running with a live process in dev/server-runtime.json
      When the server operator runs "hal-c2 theme set nightfall"
      Then the theme is applied to the running dev server

  Rule: The desktop shell theme file

    @desktop
    Scenario: Editing the shell theme file recolors the app live
      Given the desktop shell is running
      When a theme manager writes a new canvas color into the shell theme file
      Then the app uses the new canvas color

    # A shell theme names its fonts as a CSS list. The list is tried in order, so a system font
    # named before an installed family wins: macOS's -apple-system stack drew in Helvetica Neue.
    @desktop
    Scenario: A shell theme's font list stops at the system font
      Given the desktop shell is running
      And a label that names no font is on screen
      And the shell theme names a font this computer has as its interface font
      And the label is written in that font
      When the shell theme names its interface font as "No Such Face, system-ui" and then that font
      Then the interface is drawn in the system font

    @desktop
    Scenario: A malformed shell theme file keeps the last good theme
      Given the desktop shell is using a shell theme
      When the shell theme file is saved with a syntax error
      Then the app keeps the previous colors
      And the error is available to the user's shell layout

    @desktop
    Scenario: Deleting the shell theme file returns to the app's own theme
      Given the desktop shell is using a shell theme
      When the shell theme file is deleted
      Then the app uses its own selected theme again

    @desktop
    Scenario: A shell theme can override one appearance
      Given the shell theme has a light variant with a different canvas
      When the appearance is Light
      Then the light variant's canvas is used

    @desktop
    Scenario: A shell theme never changes saved preferences
      Given the desktop shell is using a shell theme
      Then the user's saved theme choice is unchanged

    @desktop
    Scenario: Settings › Appearance says a shell theme file is in charge
      Given the desktop shell is using a shell theme
      Then Settings › Appearance names the shell theme file and where it is
      And says its colors are drawn over the theme chosen there

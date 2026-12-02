# Sources:
#   plugins/browser-import/plugin.json (the browserProfiles:writeCookies permission, the page)
#   plugins/browser-import/mc/browser_import.ex (finding browsers on the MC's machine, importing)
#   plugins/browser-import/mc/sources.ex (where each browser keeps its profiles and cookies)
#   plugins/browser-import/mc/firefox.ex (reading a Firefox-family cookie store)
#   plugins/browser-import/ui/BrowserImportPage.qml (choosing a browser, a profile and where they go)
#   apps/server-ex/lib/hal_c2/plugins/host.ex (Host.browser_profiles/3)
#   apps/server-ex/lib/hal_c2/browser_profiles.ex (the profiles the cookies are written into)
#   features/settings/browser-import.feature (what importing offers and how it can fail, surface by surface)
#   docs/user/browser-import.md
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/browser-import.feature

@plugin-browser-import @priority-low
Feature: The Browser import plugin
  Importing cookies from a browser already installed on the machine is the Browser
  import plugin's, not core's: it finds the browsers on the MC's machine and their
  profiles, reads a profile's cookies, and writes them into a HAL-C2 browser profile
  through the host (`browserProfiles:writeCookies`). Browser profiles themselves stay
  core, so with the plugin absent or off the profiles and their cookies are as they
  were; only importing goes. The plugin is off until the user turns it on: importing
  was always something the user chose, never a default.

  @mc
  Scenario: The plugin finds the browsers installed on this machine
    Given Firefox is installed on the MC's machine with the profile "default" holding cookies
    And Chrome is not installed
    When the plugin is asked which browsers can be imported from
    Then Firefox is offered with its profile "default"
    And Chrome is not offered

  @mc
  Scenario: Importing from Firefox writes its cookies into the chosen profile
    Given Firefox is installed on the MC's machine with a secure cookie "session" for ".example.com"
    And the browser profile "Work"
    When the plugin imports Firefox's cookies into "Work"
    Then it reports 1 cookie imported and none skipped
    And the profile "Work" holds that cookie
    And Firefox's own cookie store is unchanged

  @mc
  Scenario: Firefox containers are left out and not counted as skipped
    Given Firefox holds a cookie of the default container and one of a container
    And the browser profile "Work"
    When the plugin imports Firefox's cookies into "Work"
    Then it reports 1 cookie imported and none skipped
    And the profile "Work" holds only the default container's cookie

  @mc
  Scenario: An import from a browser that is no longer there says so
    Given the browser profile "Work"
    When the plugin imports cookies from "chrome" into "Work"
    Then it reports that browser is no longer available to import from

  @mc
  Scenario: Without the plugin, browser profiles are as they were
    Given the browser profile "Work" with cookies
    And the Browser import plugin is not installed
    Then the profile "Work" is still there with its cookies

  # Blocked on the bundled-plugin upgrade migration (feat/plugins-bundled): the plugin
  # ships as a bundled package there, and its migration is what turns a plugin on for
  # a user who had used the core feature.
  @mc @backlog @blocked
  Scenario: A user who imported before finds the plugin on after upgrading
    Given a user who imported cookies while importing was core
    When the MC is upgraded to the version where importing is the plugin's
    Then the Browser import plugin is on, granted only to write cookies into a profile
    And a user who never imported finds it off

  @desktop @backlog
  Scenario: Browser profile settings lead to the plugin while it is off
    Given the Browser import plugin is off
    When the user opens the browser profiles in Integrations settings
    Then "Import cookies… (turn on the Browser import plugin)" is offered
    And choosing it takes the user to the plugin in Plugins settings

  @desktop @backlog
  Scenario: With the plugin on, importing starts from the browser profiles
    Given the Browser import plugin is on
    When the user opens the browser profiles in Integrations settings
    And chooses to import cookies
    Then the plugin's import page opens, for the environment the user is connected to

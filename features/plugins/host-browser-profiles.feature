# Sources:
#   apps/server-ex/lib/hal_c2/plugins/host.ex (Host.browser_profiles/3, gated by browserProfiles:writeCookies)
#   apps/server-ex/lib/hal_c2/browser_profiles.ex (the resolved profiles and their cookie jars)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (permission ids and their labels)
#   packages/contracts/src/plugin.ts (PluginPermissionId)
#   packages/contracts/src/browserProfile.ts (BrowserProfile, resolveBrowserProfiles)
#   packages/contracts/src/settings.ts (browserProfiles, browserDefaultProfileId)
#   docs/user/plugins.md
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/host-browser-profiles.feature

Feature: Cookies a plugin writes into a browser profile
  Browser profiles are core: named identities for the in-app preview browser, kept in
  the user's settings. A plugin that brings cookies over from somewhere of its own, a
  browser the user already uses, say, writes them into a profile through the host. It
  needs `browserProfiles:writeCookies`. The MC keeps each profile's cookies as a
  secret of its own, never in the settings document, and no plugin reads a profile's
  cookies back: writing is the whole of it. A cookie that is written again, same
  name, domain and path, replaces the one there. Core works with every such plugin
  absent: the profiles stay, only the writing goes.

  Background:
    Given an MC with the browser profile "Work" beside the built-in profiles

  @mc
  Scenario: A plugin lists the profiles cookies can go into
    Given a plugin granted "browserProfiles:writeCookies"
    When it lists the browser profiles
    Then it is told the profiles "Default" and "Work", and that "Work" is the default
    And incognito is listed as incognito, so it knows cookies cannot be kept there

  @mc
  Scenario: A plugin writes cookies into a profile
    Given a plugin granted "browserProfiles:writeCookies"
    When it writes a secure, HTTP-only cookie "session" for ".example.com" into "Work"
    Then the MC tells it 1 cookie was written and none skipped
    And the profile "Work" holds that cookie, still secure and HTTP-only
    And no cookie is in the settings document

  @mc
  Scenario: A cookie written again replaces the one there
    Given a plugin granted "browserProfiles:writeCookies"
    And it wrote the cookie "session" for ".example.com" with the value "old" into "Work"
    When it writes the cookie "session" for ".example.com" with the value "new" into "Work"
    Then the profile "Work" holds one such cookie, with the value "new"

  @mc
  Scenario: A cookie that cannot be taken costs only itself
    Given a plugin granted "browserProfiles:writeCookies"
    When it writes into "Work" one good cookie for "good.example" and one whose domain is empty
    Then the MC tells it 1 cookie was written and 1 skipped
    And the profile "Work" holds only the cookie for "good.example"

  @mc
  Scenario: A cookie that already expired is skipped
    Given a plugin granted "browserProfiles:writeCookies"
    When it writes into "Work" a cookie for "old.example" that expired last year
    Then the MC tells it no cookie was written and 1 skipped, naming "old.example"

  @mc
  Scenario: Cookies cannot be written into incognito
    Given a plugin granted "browserProfiles:writeCookies"
    When it writes a cookie into the incognito profile
    Then the MC refuses the call saying cookies cannot be kept in an incognito profile

  @mc
  Scenario: Cookies cannot be written into a profile that is not there
    Given a plugin granted "browserProfiles:writeCookies"
    When it writes a cookie into the profile "gone"
    Then the MC refuses the call saying there is no browser profile "gone"

  @mc
  Scenario: A plugin clears the cookies written into a profile
    Given a plugin granted "browserProfiles:writeCookies"
    And it wrote a cookie for ".example.com" into "Work"
    When it clears the cookies of "Work"
    Then the profile "Work" holds no cookies
    And clearing them again still succeeds

  @mc
  Scenario: A plugin without the permission is refused
    Given a plugin granted "threads:read"
    When it writes a cookie into "Work"
    Then the MC refuses the call naming "browserProfiles:writeCookies"
    And the profile "Work" holds no cookies

  @mc
  Scenario: Too many cookies in one write are refused whole
    Given a plugin granted "browserProfiles:writeCookies"
    When it writes more cookies into "Work" than one write may carry
    Then the MC refuses the call saying how many one write may carry
    And the profile "Work" holds no cookies

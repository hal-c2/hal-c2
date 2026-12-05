# Browser import

Imports cookies from a browser already installed on the machine into a HAL-C2
browser profile, so previews and agents are signed in to the same sites: open
**Settings → Integrations → Browser profiles → Import cookies…**, pick a
browser and one of its profiles, pick where the cookies go, and import. How to
use it is in [docs/user/browser-import.md](../../docs/user/browser-import.md);
what it does, scenario by scenario, is in
[features/plugins/browser-import.feature](../../features/plugins/browser-import.feature)
and [features/settings/browser-import.feature](../../features/settings/browser-import.feature).

It is an ordinary MC plugin and needs nothing from this repository but the
plugin API: copy the folder into an MC's `plugins` folder to install it.
Browser profiles are HAL-C2's own and stay as they are with this plugin off or
not installed; only importing goes. The plugin is off until the user turns it
on: importing is something the user chooses, never a default.

## The package

- `plugin.json`: the `browserProfiles:writeCookies` permission and why, and
  the page. `import` is an exec call: it reads another browser's store on
  this machine, so the session asking needs the exec scope.
- `mc/`: the MC part, which runs on the machine the browsers are installed on.
  - `browser_import.ex` answers the page: which browsers can be imported
    from, which profiles the cookies can go into, and the import itself. A
    failure is the sentence the user reads, keyed here by its reason.
  - `sources.ex` finds the installed browsers and their profiles under the
    user's home, and counts a profile's cookies without decrypting any.
    A profile an import names is only ever matched against what it found.
  - `firefox.ex` reads a Firefox-family profile's cookies (Firefox and Zen
    hold them in the clear). Only the default container's come over.
  - `sqlite.ex` reads a browser's store from a copy of it, so importing
    never writes to the browser's own files.
  - The cookies are written into the chosen profile through the host
    (`HalC2.Plugins.Host.browser_profiles/3`); the MC keeps them as a secret
    of the profile's, and no plugin reads them back.
- `ui/BrowserImportPage.qml`: the **Import cookies** page.
- `test/tst_BrowserImportPage.qml`: the page against a fake MC part; its
  header has the command that runs it.
- `native/`: the Linux keyring reader a Chromium read will use to ask
  libsecret for a browser's cookie key. It is not built yet: reading a
  Chromium store (its cookies are encrypted) and Safari's binary cookie file
  is the work the ledger still carries as `@backlog`, so an import from
  those browsers reports that the store could not be read today. Discovery
  already finds them and their profiles.

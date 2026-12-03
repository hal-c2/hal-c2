# Browser import

The **Browser import** plugin imports cookies from a browser already
installed on the machine into a HAL-C2 browser profile, so you can reuse its
signed-in sessions in the preview browser. Browser profiles are HAL-C2's own
and stay as they are without the plugin; importing is the plugin's.

Turn it on in **Settings → Plugins** (it asks only to write cookies into a
browser profile, and to list the profiles so you can choose one; it cannot
read a profile's cookies back). Then open **Settings → Integrations →
Browser profiles → Import cookies…**, pick a browser and one of its
profiles, pick where the cookies go, and import.

The browsers it looks for are the ones on the machine of the environment you
choose, and they are looked for only when you open the import page. Importing
reads a copy of the browser's cookie store and never changes that browser.
This is a one-time copy: later login changes stay separate between the two
browsers, and some sites may still require you to sign in again. Only cookies
come over, never saved passwords.

Today the plugin reads Firefox and Zen profiles. Chromium browsers
(Chrome, Edge, Brave, and the like) and Safari are found with their profiles,
but reading their cookie stores is not there yet: their cookies are
encrypted, or held in Safari's own file, so an import from them reports the
store could not be read. On Windows, Chromium browsers other than Helium
cannot be imported from at all: their app-bound encryption is designed to
stop exactly this, and the plugin does not work around it. Cookies kept per
top-level site (partitioned cookies) are skipped on all platforms.

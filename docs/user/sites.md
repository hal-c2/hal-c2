# Publishing a page as a site

Publish a page from a Space to get a link anyone can open in a browser, with no pairing or
sign-in. Use it to share a page with someone who doesn't use HAL-C2.

## Publish

Open the page and choose **Publish as a site** from its actions. The page then shows that it is
published, with the link and a way to copy it.

The site is a copy of the page at that moment. Later edits stay private, and the page says when
its site is behind. Choose **Publish again** to update the site; the link stays the same.

In the terminal client these are keys on a page: `p` publishes or publishes again, `P` publishes over
Tailscale, `Y` copies the link and `U` unpublishes. They are in the command palette too.

The terminal client publishes a slide deck the same way, with one difference: `p` presents a deck,
so `L` publishes it. Whoever opens the link steps through the slides.

## Stop publishing

Choose **Unpublish** and the link stops working. Moving the page to the trash or deleting it does
the same, and restoring it from the trash doesn't publish it again. Publishing after any of these
makes a new link.

## Who can open the link

Anyone who has the link and can reach your MC's address. The link is the only protection, so share
it as you would a password. It opens this one page and nothing else on the MC, and comments are
never included.

The link uses the address you reached the MC at, and publishing again keeps it wherever you publish
from. When your MC only listens on this machine, the page says so: only this machine can open that
link. Choose **Publish over Tailscale** to get a link others on your tailnet can open, or see
[Remote access](remote-access.md) to put the MC on your network.

If the address in a link stops working, because the machine's address changed or you took it off
the tailnet, publishing again won't fix it. Unpublish and publish, which makes a new link.

Publishing over Tailscale puts the whole MC on your tailnet, not just this page, and it stays there
after you unpublish and across restarts. Pairing still protects everything but the link. To take the
MC off the tailnet, see [Tailscale HTTPS](remote-access.md#tailscale-https).

## What a site shows

Text, headings, bulleted, numbered and checklist items at their depth, callouts and alerts,
dividers, footnotes and collapsed sections, as a plain page. Links to other pages show as plain
text, and a chart shows as its words.

Images from the Space or the page's project show as they were when you published. Replacing or
deleting one later doesn't change the site until you publish again, and unpublishing removes the
site's copies. An image from the web shows as its caption, as it is never fetched.

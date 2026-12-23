# Environment authentication

The environment issues its own sessions and enforces their capabilities.

## Authority survives transport changes

Pairing delegates a set of scopes. Exchanging a bootstrap credential can narrow
that grant but cannot widen it. Ordinary pairing does not grant access-management
authority. Creating another pairing link requires both
`access:write` and a grant covering every scope being delegated. The
[auth handlers](../../apps/server-ex/lib/hal_c2/auth.ex) enforce this at issuance;
client labels and device metadata have no authorization role.

### Narrower scopes keep older grants whole

Sensitive actions (settings, providers, server maintenance, source control, files,
previews, diagnostics, watching terminals) have scopes split out of the original
eight. Grants already stored and older clients name only the original eight, and a
client fails to decode a scope name it does not know. So nothing is migrated and the
[vocabulary](../../apps/server-ex/lib/hal_c2/auth/scopes.ex) is read at check time: a
grant naming only original scopes holds every child of its parents, and a grant
naming any newer scope is exact. On the wire `scopes` keeps the original names and
`permissions` carries the exact grant. A token's `scope` string must not be empty
(clients decode it as a non-empty string, reading no names), so a grant naming no
original scope gives its exact names there instead. A refusal names the original parent as
`requiredScope` and the exact one as `requiredPermission`. A narrower grant is
covered when everything it may do its parent grant may too, so a request in the old
vocabulary cannot be stored as one that re-expands past its parent.

A release downgrade hands the store, and in place the open sockets, to an MC from
before the split, which reads a parent as all of its children. So an exact grant is
[stored](../../apps/server-ex/lib/hal_c2/auth/scopes.ex) with each parent that
withholds a child written `exact:<parent>`, a name that MC does not know and so
denies, and the socket's state version moved with it, so going back in place closes
sockets instead of reading their grants. An MC that routes a call elsewhere checks the
caller's grant itself first, as the destination may be older. A settings write is
the exception: what it needs depends on the destination's settings, which may change
before the write lands, so only the destination can compare them. A caller without
`providers:manage` is therefore sent there without `orchestration:operate`, which a
current MC never asks of a settings write and an older one always does, so the older
one refuses. A scope split from another parent later needs the same care for any call
whose scopes only its destination can tell.

The access read model contains pairing metadata, never recoverable pairing
secrets. Only the creation response returns the raw credential. Otherwise read
access to the connections list would become a way to acquire another client's
authority.

Bearer tokens and DPoP tokens adapt the same scoped session model. DPoP binds a token to a client's proof key; an invalid proof must fail
rather than fall back to bearer authentication. The OAuth token-exchange
vocabulary gives these grants a familiar meaning, but the environment does not
implement a general-purpose OAuth authorization server.

Clients obtain short-lived WebSocket tickets through authenticated
HTTP so long-lived tokens stay out of socket URLs. A successful handshake grants no
extra authority: [every RPC declares a required
scope](../../apps/server-ex/lib/hal_c2/rpc.ex).

Desktop restarts forget the previous local bearer token, so its reusable
bootstrap grant replaces earlier sessions for the same subject and method.
Revocation and insertion share one database
transaction; a failed replacement must leave the old credential usable. Pairing
sessions do not follow this replacement rule.

### Reusable dev credential

A development MC can accept one `HAL_C2_DEV_AUTH_TOKEN` across worktrees. The
token grants administrative access. Desktop and non-development MCs ignore it. See
the [development runbook](../operations/development.md#reusable-dev-credential)
for setup.

Each environment hashes the value and seeds its own database record at startup.
MCs do not share SQLite data, signing keys, environment IDs, session
records, pairing grants, or revocation state. Local revocation persists after
restart and does not affect another worktree. Removing or rotating the value
and restarting invalidates the old credential and its WebSocket tickets.

Normal credentials keep precedence. A rejected normal credential never falls
back to the reusable credential. OAuth exchanges create ordinary local bearer
or DPoP children with normal expiry and revocation.

## The environment is the filesystem boundary

Projects are organizational boundaries, not filesystem sandboxes.
`filesystem:read` (held by every `orchestration:read` grant in the original
vocabulary) permits reading files and listing folders the server account can
read, including absolute paths outside a project. This lets clients display artifacts that an
agent writes in a temporary directory. Relative paths and writes still follow
the [workspace path rules](../../apps/server-ex/lib/hal_c2/workspace.ex).

The MC's own directories are the exception: they hold the credentials every
scope is checked against (the access token, `secrets/`, the cluster key, the
databases), so no client file or asset RPC reads, lists, searches or writes
inside them at any scope, and the access token itself only authenticates from
this machine. A request a proxy forwarded is not from this machine even when it
arrives over loopback: Tailscale Serve's HTTPS proxy, which is how HAL-C2 publishes
an MC to the tailnet, adds forwarding headers, and those rule the token out. The
listener cannot see past a forward that adds none: a raw TCP forward to the MC's port
(`tailscale serve --tcp`, `ssh -L`, socat) makes whoever reaches it local, the way a
shell on the machine is, so publish the MC with `tailscale serve --https` or `pair
--tailscale`, never by forwarding its port. Thread worktrees under the data directory, and the files of a
project registered inside an MC directory, stay reachable; a project that
contains an MC directory (one at the home directory, say) does not reach into it.

Signed asset URLs are bearer credentials. A URL for media on the host grants
access to one canonical file and its device/inode identity, not its containing directory.
[Asset access](../../apps/server-ex/lib/hal_c2/attachments.ex) rechecks the opened
file's identity when serving it, so atomic replacement requires a new URL while
editing the same file in place does not. An HTML file authorized this way cannot
load sibling assets; directory-scoped workspace previews are a separate grant.
Clients should share the authored file reference so they do not disclose the
temporary URL's credential.

Host videos can change in place. Their [HTTP
responses](../../apps/server-ex/lib/hal_c2/attachments.ex) omit cache validators because file
metadata cannot prove byte-for-byte identity for `If-Range`. Adding weak
validators would turn native-player seeks into full downloads.

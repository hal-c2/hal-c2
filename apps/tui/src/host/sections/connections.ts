import type { AuthAccessStreamEvent, AuthClientSession, AuthPairingLink } from "@hal-c2/contracts";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { sessionPermissions } from "./sessionPermissions.ts";
import { errorText, plural } from "./shared.ts";

/** A client's own label, else what the MC knows it runs on ("mobile on Android"). */
const clientLabel = ({ client, subject }: AuthClientSession): string =>
  client.label ||
  [client.deviceType === "unknown" ? "" : client.deviceType, client.os]
    .filter(Boolean)
    .join(" on ") ||
  subject;

/** The access list after one stream event. */
export function applyAccessEvent(
  access: { links: ReadonlyArray<AuthPairingLink>; clients: ReadonlyArray<AuthClientSession> },
  event: AuthAccessStreamEvent,
): { links: ReadonlyArray<AuthPairingLink>; clients: ReadonlyArray<AuthClientSession> } {
  switch (event.type) {
    case "snapshot":
      return { links: event.payload.pairingLinks, clients: event.payload.clientSessions };
    case "pairingLinkUpserted":
      return {
        ...access,
        links: [...access.links.filter((link) => link.id !== event.payload.id), event.payload],
      };
    case "pairingLinkRemoved":
      return { ...access, links: access.links.filter((link) => link.id !== event.payload.id) };
    case "clientUpserted":
      return {
        ...access,
        clients: [
          ...access.clients.filter((client) => client.sessionId !== event.payload.sessionId),
          event.payload,
        ],
      };
    case "clientRemoved":
      return {
        ...access,
        clients: access.clients.filter((client) => client.sessionId !== event.payload.sessionId),
      };
  }
}

/**
 * Connection settings: what this session may do, and who may reach this machine, its
 * unused pairing links and its paired clients, followed live, and revocable by a session
 * with `access:write`.
 */
export function connectionsSection(
  host: SectionHost,
  options: { readonly after: (ms: number, run: () => void) => () => void },
): SettingsSection {
  const { client } = host;
  const permissions = sessionPermissions(host, options.after);
  let access: {
    links: ReadonlyArray<AuthPairingLink>;
    clients: ReadonlyArray<AuthClientSession>;
  } | null = null;
  let accessError: string | null = null;
  let unsubscribe: (() => void) | null = null;

  const change = (call: Promise<unknown>, done: string, failed: string, after?: () => void) => {
    void host.track(
      call.then(
        () => {
          host.status(done, "success");
          after?.();
        },
        (cause: unknown) => host.status(`${failed}: ${errorText(cause)}`, "error"),
      ),
    );
  };

  const accessItems = (): SectionItem[] => {
    const items: SectionItem[] = [{ kind: "heading", text: "Access to this machine" }];
    if (accessError !== null) {
      items.push({ kind: "note", text: accessError, tone: "warning" });
      return items;
    }
    if (access === null) {
      items.push({ kind: "note", text: "Reading access…" });
      return items;
    }
    // This client's own row says what it may do; the MC refuses the rest anyway.
    const mine = access.clients.find((session) => session.current);
    const mayRevoke = mine === undefined || mine.scopes.includes("access:write");
    if (!mayRevoke) {
      items.push({
        kind: "note",
        text: "This client can see who has access but not revoke it: it was paired without access:write.",
        tone: "warning",
      });
    }
    items.push({ kind: "note", text: plural(access.links.length, "pairing link") });
    for (const link of access.links) {
      items.push({
        kind: "row",
        id: `pairing-${link.id}`,
        label: link.label ?? link.id,
        value: `pairing link · not used yet${mayRevoke ? " · Enter revokes" : ""}`,
        ...(mayRevoke
          ? {
              run: () =>
                host.confirm(`Revoke the pairing link "${link.label ?? link.id}"?`, () =>
                  change(
                    client.mcCall("hal-c2.revokePairingLink", { id: link.id }),
                    "Pairing link revoked.",
                    "Failed to revoke the pairing link",
                  ),
                ),
            }
          : {}),
      });
    }
    items.push({ kind: "note", text: plural(access.clients.length, "paired client") });
    const others = access.clients.filter((session) => !session.current);
    for (const session of access.clients) {
      const label = clientLabel(session);
      items.push({
        kind: "row",
        id: `client-${session.sessionId}`,
        label,
        value: session.current
          ? "this client"
          : `${session.connected ? "connected" : "not connected"}${mayRevoke ? " · Enter revokes" : ""}`,
        ...(session.current || !mayRevoke
          ? {}
          : {
              run: () =>
                host.confirm(`Revoke ${label}? It will have to pair again to connect.`, () =>
                  change(
                    client.mcCall("hal-c2.revokeClient", { sessionId: session.sessionId }),
                    `Revoked ${label}.`,
                    "Failed to revoke the client",
                  ),
                ),
            }),
      });
    }
    if (mayRevoke && others.length > 0) {
      items.push({
        kind: "row",
        id: "revoke-others",
        label: "Revoke every other client",
        tone: "error",
        run: () =>
          host.confirm(
            `Revoke ${plural(others.length, "other client")}? Only this client stays paired.`,
            () =>
              change(
                client.mcCall("hal-c2.revokeOtherClients", {}),
                "Revoked every other client.",
                "Failed to revoke the other clients",
              ),
          ),
      });
    }
    return items;
  };

  return {
    id: "connections",
    commands: () => [
      {
        id: "section.connections",
        title: "Connections",
        keywords: "pairing links remote permissions settings",
        action: "section.open",
        payload: { id: "connections" },
      },
      {
        id: "section.connections.access",
        title: "Access management",
        keywords: "pairing links paired clients devices sessions revoke",
        action: "section.open",
        payload: { id: "connections", access: true },
      },
    ],
    open: (payload) => {
      permissions.open();
      unsubscribe ??= client.subscribeAuthAccess(
        (event) => {
          access = applyAccessEvent(access ?? { links: [], clients: [] }, event);
          accessError = null;
          host.refresh();
        },
        (message) => {
          accessError = `This session cannot manage access: ${message}`;
          host.refresh();
        },
      );
      if ((payload as { readonly access?: unknown } | undefined)?.access === true) {
        host.select("revoke-others");
      }
    },
    close: () => {
      permissions.close();
      unsubscribe?.();
      unsubscribe = null;
      access = null;
      accessError = null;
    },
    page: () => ({
      title: "connections",
      items: [...permissions.items(), { kind: "blank" }, ...accessItems()],
    }),
  };
}

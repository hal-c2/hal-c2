import { describe, expect, it } from "bun:test";

import type { AuthAccessStreamEvent } from "@hal-c2/contracts";

import type { SectionHost } from "../settingsSections.ts";
import { connectionsSection } from "./connections.ts";

const session = (sessionId: string, current: boolean, scopes: string[]) => ({
  sessionId,
  subject: "paired-client",
  client: { label: sessionId, deviceType: "desktop" },
  connected: true,
  current,
  scopes,
});

/** The section's rows once the MC sent its access list, this client holding `scopes`. */
function rows(scopes: string[], others: ReadonlyArray<object> = [session("phone", false, [])]) {
  const host = {
    refresh: () => {},
    client: {
      subscribeConnection: () => () => {},
      subscribeAuthAccess: (onEvent: (event: AuthAccessStreamEvent) => void) => {
        onEvent({
          type: "snapshot",
          payload: {
            pairingLinks: [{ id: "link-1", label: "For the tablet" }],
            clientSessions: [session("me", true, scopes), ...others],
          },
        } as unknown as AuthAccessStreamEvent);
        return () => {};
      },
    },
  } as unknown as SectionHost;
  const section = connectionsSection(host, { after: () => () => {} });
  section.open!({ id: "connections" });
  return section.page().items;
}

const actions = (items: ReturnType<typeof rows>) =>
  items.flatMap((item) => (item.kind === "row" && item.run ? [item.id] : []));

describe("connectionsSection", () => {
  it("offers to revoke others only to a client with access:write", () => {
    expect(actions(rows(["access:read", "access:write"]))).toEqual([
      "pairing-link-1",
      "client-phone",
      "revoke-others",
    ]);
    const readOnly = rows(["access:read"]);
    expect(actions(readOnly)).toEqual([]);
    expect(readOnly).toContainEqual(
      expect.objectContaining({ kind: "note", text: expect.stringContaining("access:write") }),
    );
  });

  it.each([
    [{ label: "Pixel", deviceType: "mobile", os: "Android" }, "Pixel"],
    [{ deviceType: "mobile", os: "Android" }, "mobile on Android"],
    [{ deviceType: "tablet" }, "tablet"],
    [{ deviceType: "unknown", os: "Linux" }, "Linux"],
    [{ deviceType: "unknown" }, "client"],
  ])("names the client %j %s", (client, label) => {
    const other = { ...session("other", false, []), subject: "client", client };
    expect(rows(["access:read"], [other])).toContainEqual(
      expect.objectContaining({ id: "client-other", label }),
    );
  });
});

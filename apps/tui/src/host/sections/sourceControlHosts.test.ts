import { describe, expect, test } from "bun:test";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import type { Json } from "./providerInstance.ts";
import { hostNameOf, hostSignIns, signInOf, sourceControlHosts } from "./sourceControlHosts.ts";

const saved = { valueRedacted: true };

/** The page over an MC holding `hosts`; the test answers its fields and questions. */
async function pageOn(
  hosts: Json,
  capabilities: Json = { sourceControlHostTokens: true, secretReferences: true },
) {
  const mc = { hosts, capabilities, version: 1, sent: [] as Json[] };
  const said: string[] = [];
  const hidden: boolean[] = [];
  let submit: ((text: string) => void) | null = null;
  let yes: (() => void) | null = null;
  let changes = 0;
  let follower: (() => void) | null = null;
  let calls: Promise<unknown>[] = [];
  const settled = async () => {
    while (calls.length > 0) {
      const waiting = calls;
      calls = [];
      await Promise.allSettled(waiting);
    }
  };
  const host = {
    refresh: () => {},
    select: () => {},
    keyName: () => "",
    status: (text: string) => said.push(text),
    confirm: (_question: string, agreed: () => void) => {
      yes = agreed;
    },
    ask: (field: { secret?: boolean }, next: (text: string) => void) => {
      hidden.push(field.secret === true);
      submit = next;
    },
    track: (call: Promise<unknown>) => {
      calls.push(call);
      return call;
    },
    client: {
      getServerConfig: async () => ({ environment: { capabilities: mc.capabilities } }),
      subscribeServerSettings: (heard: () => void) => {
        follower = heard;
        return () => {
          follower = null;
        };
      },
      mcCall: async (method: string, payload: any) => {
        if (method === "hal-c2.readSettings") {
          return {
            settings: { theme: "dark", sourceControlHosts: mc.hosts },
            version: mc.version,
          };
        }
        if (payload.version !== mc.version) throw new Error("settings changed");
        mc.sent.push(payload.settings);
        return {};
      },
    },
  } as unknown as SectionHost;
  const page = sourceControlHosts(host, () => {
    changes += 1;
  });
  page.open();
  await settled();
  const items = () => page.page() ?? page.rows();
  const row = (id: string) =>
    items().find(
      (item): item is Extract<SectionItem, { kind: "row" }> =>
        item.kind === "row" && item.id === id,
    );
  return {
    mc,
    said,
    /** Whether each field asked for so far drew dots. */
    hidden,
    page,
    settled,
    changes: () => changes,
    following: () => follower !== null,
    tell: async () => {
      follower!();
      await settled();
    },
    rows: () => items().flatMap((item) => (item.kind === "row" ? [item.label] : [])),
    notes: () => items().flatMap((item) => (item.kind === "note" ? [item.text] : [])),
    value: (id: string) => row(id)?.value,
    press: (id: string) => row(id)!.run!(),
    type: async (text: string) => {
      submit!(text);
      await settled();
    },
    agree: async () => {
      yes!();
      await settled();
    },
  };
}

describe("the tokens of source control hosts", () => {
  test("the usual hosts come first, then the others something is saved for", () => {
    const hosts = {
      "git.sr.ht": { provider: "sourcehut" },
      "a.example.com": { provider: "github", token: saved },
      "github.com": {
        provider: "github",
        token: { secret: { provider: "work", reference: "op://a/b/c" } },
      },
    };
    expect(hostSignIns({ sourceControlHosts: hosts })).toEqual([
      {
        host: "github.com",
        provider: "github",
        email: null,
        token: { provider: "work", reference: "op://a/b/c" },
        saved: true,
      },
      { host: "bitbucket.org", provider: "bitbucket", email: null, token: null, saved: false },
      { host: "a.example.com", provider: "github", email: null, token: "saved", saved: true },
      { host: "git.sr.ht", provider: "sourcehut", email: null, token: null, saved: true },
    ]);
    // A name every object has is not a saved host.
    expect(signInOf({ sourceControlHosts: {} }, "constructor").saved).toBe(false);
  });

  test("a pasted address names its host", () => {
    expect(hostNameOf(" https://GitHub.Example.com/acme/shop?tab=1 ")).toBe("github.example.com");
    expect(hostNameOf("git.example.com:8443")).toBe("git.example.com:8443");
    expect(hostNameOf("  ")).toBe("");
  });

  test("a save names its host alone, with the other settings as they were read", async () => {
    const at = await pageOn({ "github.com": { provider: "github", token: saved } });
    at.press("host-add");
    await at.type("https://GitHub.example.com/");
    at.press("host-token");
    at.press("source-typed");
    await at.type(" ghp_new ");
    expect(at.mc.sent).toEqual([
      {
        theme: "dark",
        sourceControlHosts: {
          "github.example.com": { provider: "github", token: { value: "ghp_new" } },
        },
      },
    ]);
    expect(at.said).toEqual(["Saved the token for github.example.com."]);
    expect(at.changes()).toBe(1);
  });

  test("without secret providers the token is typed at once, and never drawn", async () => {
    const at = await pageOn({}, { sourceControlHostTokens: true });
    at.press("host:github.com");
    at.press("host-token");
    expect(at.hidden).toEqual([true]);
    await at.type("ghp_new");
    expect(at.mc.sent).toEqual([
      {
        theme: "dark",
        sourceControlHosts: { "github.com": { provider: "github", token: { value: "ghp_new" } } },
      },
    ]);
  });

  test("an empty token changes nothing", async () => {
    const at = await pageOn({ "github.com": { provider: "github", token: saved } });
    at.press("host:github.com");
    at.press("host-token");
    at.press("source-typed");
    await at.type("  ");
    expect(at.mc.sent).toEqual([]);
    expect(at.said).toEqual(["The token was not changed."]);
  });

  test("an MC that would write a token into its settings file is sent none", async () => {
    const old = await pageOn({}, {});
    expect(old.rows()).toEqual([]);
    expect(old.notes().join()).toContain("too old to keep a host's token");

    // It went back to an older version while the page was open.
    const at = await pageOn({});
    at.press("host:github.com");
    at.press("host-token");
    at.press("source-typed");
    at.mc.capabilities = {};
    await at.type("ghp_new");
    expect(at.mc.sent).toEqual([]);
    expect(at.said.join()).toContain("Could not save the token for github.com");
    expect(at.said.join()).not.toContain("ghp_new");
  });

  test("a host changed while the question was open is not removed", async () => {
    const at = await pageOn({ "github.com": { provider: "github", token: saved } });
    at.press("host:github.com");
    at.press("host-remove");
    const secret = { provider: "work", reference: "op://a/b/c" };
    at.mc.hosts = { "github.com": { provider: "github", token: { secret } } };
    await at.agree();
    expect(at.mc.sent).toEqual([]);
    expect(at.said.join()).toContain("changed from another client");
    // The page shows it as it is now, so agreeing again removes that.
    expect(at.value("host-token")).toBe("from work · op://a/b/c");
    at.press("host-remove");
    await at.agree();
    expect(at.mc.sent.map((settings) => settings.sourceControlHosts)).toEqual([
      { "github.com": null },
    ]);
  });

  test("another client's save shows while the page is open, and closing it stops that", async () => {
    const at = await pageOn({});
    expect(at.value("host:github.com")).toBe("not set");
    at.mc.hosts = { "github.com": { provider: "github", token: saved } };
    await at.tell();
    expect(at.value("host:github.com")).toBe("saved, never shown");
    at.page.close();
    expect(at.following()).toBe(false);
  });

  test("a host this MC does not know can only be removed, and its name draws no controls", async () => {
    const name = "git\u001b[2J.sr\n.ht";
    const at = await pageOn({ [name]: { provider: "sourcehut" } });
    expect(at.rows()).toContain("git.sr .ht");
    at.press(`host:${name}`);
    expect(at.rows()).toEqual(["Remove this host's settings"]);
    expect(at.notes().join()).toContain("does not know sourcehut hosts");
  });

  test("Esc goes from the picker to the host to the list, then leaves", async () => {
    const at = await pageOn({});
    at.press("host:bitbucket.org");
    at.press("host-access-token");
    expect(at.rows()[0]).toBe("Type a value");
    expect(at.page.back()).toBe(true);
    expect(at.rows()).toEqual(["Access token", "API token"]);
    expect(at.page.back()).toBe(true);
    expect(at.rows()).toContain("github.com");
    expect(at.page.back()).toBe(false);
  });

  test("an API token needs its account's email", async () => {
    const at = await pageOn({}, { sourceControlHostTokens: true });
    at.press("host:bitbucket.org");
    at.press("host-API-token");
    await at.type("");
    expect(at.said).toEqual(["An API token needs the email of its account."]);
    at.press("host-API-token");
    await at.type("ada@example.com");
    // This MC takes no references: the token is asked for at once.
    await at.type("bb_token");
    expect(at.mc.sent[0]!.sourceControlHosts).toEqual({
      "bitbucket.org": {
        provider: "bitbucket",
        email: "ada@example.com",
        token: { value: "bb_token" },
      },
    });
  });
});

import type { AwsConnection } from "@hal-c2/contracts";
import { describe, expect, it } from "bun:test";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

const connection = (id: string, name: string): AwsConnection => ({
  id,
  name,
  type: "profile",
  profile: name,
  region: null,
  externalId: null,
  roleArn: null,
  source: null,
  keysSet: false,
  accountId: null,
  arn: null,
  verifiedAt: null,
  error: null,
});

describe("AWS connections page", () => {
  it("does not show a sign-in address that is not a web address", async () => {
    const fake = fakeClient();
    fake.settings.aws = {
      connections: [connection("work", "work")],
      profiles: [],
      signIn: {
        connection: "work",
        profile: "work",
        status: "waiting",
        url: "javascript:alert(1)",
        code: "WXYZ-ABCD",
        error: null,
      },
    };
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    host.dispatch("section.open", { id: "aws" });
    await host.settled();
    host.dispatch("section.activate", { id: "conn:work" });
    await host.settled();
    const page = (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
    expect(page).toContain("not a web address");
    expect(page).not.toContain("javascript:");
    host.destroy();
  });

  it("shows a device code only on the connection its sign-in belongs to", async () => {
    const fake = fakeClient();
    fake.settings.aws = {
      connections: [connection("work", "work"), connection("home", "home")],
      profiles: [],
      signIn: {
        connection: "work",
        profile: "work",
        status: "waiting",
        url: "https://device.example/",
        code: "WXYZ-ABCD",
        error: null,
      },
    };
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    const page = () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
    fake.connect();
    host.dispatch("section.open", { id: "aws" });
    await host.settled();
    host.dispatch("section.activate", { id: "conn:home" });
    await host.settled();
    expect(page()).not.toContain("WXYZ-ABCD");
    host.dispatch("section.back", {});
    host.dispatch("section.activate", { id: "conn:work" });
    await host.settled();
    expect(page()).toContain("WXYZ-ABCD");
    host.destroy();
  });
});

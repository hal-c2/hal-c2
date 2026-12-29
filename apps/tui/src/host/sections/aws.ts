import type { AwsConnection, AwsConnectionInput, AwsStatus } from "@hal-c2/contracts";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { errorText, isWebLink } from "./shared.ts";

const TYPES: Record<AwsConnection["type"], string> = {
  keys: "access keys",
  profile: "AWS profile",
  assumeRole: "assumed role",
  default: "the MC's own credentials",
};

const idOf = (name: string) => `conn:${name}`;

/**
 * AWS connections (Settings → Integrations → AWS on the other clients): how this MC signs in
 * to AWS for the `aws.billing` flow node. The MC keeps them, and the access keys in its secret
 * store, so a connection shows only that its key is set, never the key. The list follows the
 * MC's `aws` shape, which also carries an SSO sign-in's device code; the page shows the code
 * and where to confirm it, and opens nothing itself. Enter on a connection opens its actions
 * (check who it is, sign in, replace or forget its key, remove it); Esc goes back to the list.
 */
export function awsSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let status: AwsStatus | null = null;
  let error: string | null = null;
  let open: string | null = null;
  let unsubscribe: (() => void) | null = null;
  let busy = false;

  const find = (id: string | null) => status?.connections.find((each) => each.id === id) ?? null;
  const usedBy = (id: string) =>
    (status?.connections ?? []).filter((each) => each.source === id).map((each) => each.name);

  /** One call to the MC; its refusal is shown on the page, the new status arrives by the shape. */
  const call = <T>(method: string, payload: unknown, then?: (reply: T) => void) => {
    busy = true;
    error = null;
    host.refresh();
    return host.track(
      client.mcCall<T>(`integrations.aws.${method}`, payload).then(
        (reply) => {
          busy = false;
          then?.(reply);
          host.refresh();
        },
        (cause: unknown) => {
          busy = false;
          error = errorText(cause);
          host.status(error, "error");
          host.refresh();
        },
      ),
    );
  };

  /** Save a connection, then its access key when it has one to keep. */
  const add = (connection: AwsConnectionInput, keys?: { id: string; secret: string }) => {
    void call<{ id: string }>("save", { connection }, (saved) => {
      if (keys === undefined) return;
      void call("saveKeys", {
        id: saved.id,
        accessKeyId: keys.id,
        secretAccessKey: keys.secret,
      });
    });
  };

  const askName = (then: (name: string) => void) =>
    host.ask({ label: "connection name", placeholder: "Prod" }, (name) => {
      if (name !== "") then(name);
    });

  const addKeys = () =>
    askName((name) =>
      host.ask({ label: "access key ID", placeholder: "AKIA…" }, (accessKeyId) =>
        host.ask({ label: "secret access key (kept by the MC)", secret: true }, (secret) => {
          if (accessKeyId === "" || secret === "") return;
          add({ name, type: "keys" }, { id: accessKeyId, secret });
        }),
      ),
    );

  const addProfile = () =>
    askName((name) => {
      const known = (status?.profiles ?? []).map((profile) => profile.name).join(", ");
      host.ask(
        { label: "profile", placeholder: known || "a profile in the MC's AWS config" },
        (profile) => {
          if (profile !== "") add({ name, type: "profile", profile });
        },
      );
    });

  const addRole = () =>
    askName((name) => {
      const names = (status?.connections ?? []).map((each) => each.name).join(", ");
      host.ask({ label: "take the role on with", placeholder: names || "a connection" }, (via) => {
        const source = status?.connections.find((each) => each.name === via || each.id === via);
        if (source === undefined) {
          error = `There is no AWS connection called "${via}".`;
          host.status(error, "error");
          host.refresh();
          return;
        }
        host.ask(
          { label: "role ARN", placeholder: "arn:aws:iam::123456789012:role/billing" },
          (roleArn) => {
            if (roleArn !== "") add({ name, type: "assumeRole", source: source.id, roleArn });
          },
        );
      });
    });

  const addDefault = () => askName((name) => add({ name, type: "default" }));

  const replaceKeys = (connection: AwsConnection) =>
    host.ask({ label: "access key ID", placeholder: "AKIA…" }, (accessKeyId) =>
      host.ask({ label: "secret access key (kept by the MC)", secret: true }, (secret) => {
        if (accessKeyId === "" || secret === "") return;
        void call("saveKeys", { id: connection.id, accessKeyId, secretAccessKey: secret });
      }),
    );

  const signIn = (connection: AwsConnection): SectionItem[] => {
    const sign = status?.signIn;
    if (sign === null || sign === undefined || sign.connection !== connection.id) return [];
    const items: SectionItem[] = [{ kind: "blank" }];
    if (sign.status === "failed") {
      items.push({
        kind: "note",
        text: `Signing in to ${sign.profile} failed: ${sign.error ?? "no reason given"}`,
        tone: "error",
      });
    } else if (sign.status === "waiting" && sign.code !== null) {
      items.push(
        { kind: "note", text: `Signing in to ${sign.profile}. Confirm this code:`, tone: "accent" },
        { kind: "note", text: sign.code, tone: "success", indent: 2 },
        sign.url !== null && !isWebLink(sign.url)
          ? {
              kind: "note",
              text: "Its address is not a web address (HTTP or HTTPS), so it is not shown.",
              tone: "warning",
              indent: 2,
            }
          : { kind: "note", text: `at ${sign.url ?? "the address the MC printed"}`, indent: 2 },
        {
          kind: "row",
          id: "sign-in:copy",
          label: "Copy the code",
          run: () => {
            host.status(
              host.copyToClipboard(sign.code ?? "")
                ? "Copied the device code."
                : "This terminal cannot copy; type the code in.",
              "info",
            );
          },
        },
      );
    } else {
      items.push({ kind: "note", text: `Signing in to ${sign.profile}…`, tone: "dim" });
    }
    return items;
  };

  const identity = (connection: AwsConnection): SectionItem[] => {
    if (connection.error !== null) {
      return [{ kind: "note", text: connection.error, tone: "warning" }];
    }
    if (connection.accountId === null) {
      return [{ kind: "note", text: "Not checked yet.", tone: "dim" }];
    }
    return [
      { kind: "note", text: `Account ${connection.accountId}`, tone: "success" },
      { kind: "note", text: connection.arn ?? "", tone: "dim", indent: 2 },
    ];
  };

  const detail = (connection: AwsConnection): SectionItem[] => {
    const items: SectionItem[] = [
      { kind: "heading", text: connection.name },
      { kind: "note", text: TYPES[connection.type], tone: "dim" },
    ];
    if (connection.profile !== null) {
      items.push({ kind: "note", text: `Profile ${connection.profile}`, tone: "dim" });
    }
    if (connection.roleArn !== null) {
      items.push({ kind: "note", text: `Role ${connection.roleArn}`, tone: "dim" });
    }
    if (connection.source !== null) {
      const via = find(connection.source)?.name ?? connection.source;
      items.push({ kind: "note", text: `Taken on with ${via}`, tone: "dim" });
    }
    if (connection.type === "keys") {
      items.push({
        kind: "note",
        text: connection.keysSet ? "Access key: set (never shown)" : "Access key: not set",
        tone: connection.keysSet ? "success" : "warning",
      });
    }
    const users = usedBy(connection.id);
    if (users.length > 0) {
      items.push({ kind: "note", text: `Used by ${users.join(", ")}`, tone: "dim" });
    }
    items.push(...identity(connection), ...signIn(connection), { kind: "blank" });
    const act = (id: string, label: string, run: () => void, tone?: "error") =>
      items.push({ kind: "row", id, label, ...(tone ? { tone } : {}), run: () => !busy && run() });
    act("act:check", "Check who it signs in as", () => void call("verify", { id: connection.id }));
    if (connection.type === "profile") {
      act("act:sign-in", "Sign in", () => void call("signIn", { id: connection.id }));
    }
    if (connection.type === "keys") {
      act("act:keys", connection.keysSet ? "Replace the access key" : "Add an access key", () =>
        replaceKeys(connection),
      );
      if (connection.keysSet) {
        act("act:forget", "Forget the access key", () =>
          host.confirm(`Forget the access key of ${connection.name}?`, () => {
            void call("forgetKeys", { id: connection.id });
          }),
        );
      }
    }
    act(
      "act:remove",
      "Remove the connection",
      () =>
        host.confirm(`Remove the AWS connection ${connection.name}?`, () => {
          void call("remove", { id: connection.id }, () => {
            open = null;
          });
        }),
      "error",
    );
    if (error !== null) items.push({ kind: "blank" }, { kind: "note", text: error, tone: "error" });
    return items;
  };

  const list = (): SectionItem[] => {
    const items: SectionItem[] = [
      {
        kind: "note",
        text: "How this MC signs in to AWS for the aws.billing node. Keys stay with the MC.",
        tone: "dim",
      },
      { kind: "blank" },
    ];
    const connections = status?.connections ?? [];
    if (status === null) items.push({ kind: "note", text: "Reading the connections…" });
    else if (connections.length === 0) items.push({ kind: "note", text: "No connections yet." });
    for (const connection of connections) {
      items.push({
        kind: "row",
        id: idOf(connection.id),
        label: connection.name,
        value: [
          TYPES[connection.type],
          connection.accountId === null ? null : `account ${connection.accountId}`,
          connection.type === "keys" ? (connection.keysSet ? "key set" : "no key") : null,
        ]
          .filter((part) => part !== null)
          .join(" · "),
        run: () => {
          error = null;
          open = connection.id;
          host.select("act:check");
          host.refresh();
        },
      });
    }
    items.push(
      { kind: "blank" },
      { kind: "row", id: "add:keys", label: "Add a connection with access keys", run: addKeys },
      {
        kind: "row",
        id: "add:profile",
        label: "Add a connection with an AWS profile",
        run: addProfile,
      },
      { kind: "row", id: "add:role", label: "Add a connection that takes on a role", run: addRole },
      { kind: "row", id: "add:default", label: "Add the MC's own credentials", run: addDefault },
    );
    if (error !== null) items.push({ kind: "blank" }, { kind: "note", text: error, tone: "error" });
    return items;
  };

  return {
    id: "aws",
    commands: () => [
      {
        id: "section.aws",
        title: "AWS connections",
        keywords: "amazon integrations billing sso profile access keys role sign in device code",
        action: "section.open",
        payload: { id: "aws" },
      },
    ],
    open: () => {
      open = null;
      error = null;
      unsubscribe ??= client.subscribeAws((next) => {
        status = next;
        // A connection that went (removed on another device) leaves its actions.
        if (open !== null && find(open) === null) open = null;
        host.refresh();
      });
    },
    close: () => {
      unsubscribe?.();
      unsubscribe = null;
      status = null;
      open = null;
      error = null;
      busy = false;
    },
    back: () => {
      if (open === null) return false;
      open = null;
      error = null;
      host.refresh();
      return true;
    },
    page: () => {
      const connection = find(open);
      return {
        title: "aws connections",
        items: connection === null ? list() : detail(connection),
      };
    },
  };
}

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { environmentOf, errorText, type Machine } from "./shared.ts";

/** HalC2.Slack's status as `slack.status`, `slack.connect` and `slack.disconnect` answer it. */
interface SlackStatus {
  readonly state?: string;
  readonly team?: string | null;
  readonly bot?: string | null;
  readonly error?: string | null;
  readonly tokensSet?: boolean;
}

/**
 * Integrations → Slack: the environment's one Slack connection, which plugins use to post
 * and listen. The tokens go to the MC in `slack.connect` and never come back, so the page
 * shows only whether they are set. One machine at a time: two MCs on one Slack app would
 * split its Socket Mode events.
 */
export function slackSection(host: SectionHost): SettingsSection {
  let machines: Machine[] = [];
  let machineId: string | null = null;
  let status: SlackStatus | null = null;
  /** Why Slack could not be read (the MC could not follow it), until the user tries again. */
  let loadError: string | null = null;
  /** Slack's refusal of the last connect, or the page's own: shown until a status replaces it. */
  let error: string | null = null;
  let pending: "connect" | "disconnect" | null = null;
  /** Loads and changes count apart: a reload (machines changed) must not drop a change's reply. */
  let generation = 0;
  let changing = 0;

  const machine = () =>
    machines.find((candidate) => candidate.id === machineId) ??
    machines.find((candidate) => candidate.local) ??
    null;

  const call = <T>(method: string, payload: unknown = {}) => {
    const target = machine();
    if (target === null) return Promise.reject(new Error("No machine to ask."));
    return host.client.mcCall<T>(method, payload, environmentOf(target));
  };

  const load = () => {
    const asked = ++generation;
    loadError = null;
    void host.track(
      host
        .machines()
        .then((next) => {
          if (asked !== generation) return null;
          machines = next;
          return call<SlackStatus>("slack.status");
        })
        .then(
          (next) => {
            if (asked !== generation || next === null) return;
            status = next;
            error = null;
            host.refresh();
          },
          (cause: unknown) => {
            if (asked !== generation) return;
            status = null;
            loadError = errorText(cause);
            host.refresh();
          },
        ),
    );
  };

  /** `slack.connect` / `slack.disconnect`: each answers with the connection as it now is. */
  const change = (method: "connect" | "disconnect", payload: unknown) => {
    const asked = ++changing;
    pending = method;
    error = null;
    host.refresh();
    void host.track(
      call<SlackStatus>(`slack.${method}`, payload).then(
        (next) => {
          if (asked !== changing) return;
          pending = null;
          status = next;
          host.refresh();
        },
        (cause: unknown) => {
          if (asked !== changing) return;
          pending = null;
          error = errorText(cause);
          // Slack refusing the tokens forgets them: read what the MC holds now.
          void call<SlackStatus>("slack.status").then(
            (now) => {
              if (asked === changing) status = now;
              host.refresh();
            },
            () => host.refresh(),
          );
          host.refresh();
        },
      ),
    );
  };

  /** Bot token, then app token, each in the page's one-line field. */
  const connect = () => {
    host.ask({ label: "Bot token", placeholder: "xoxb-…", trim: true }, (bot) => {
      if (bot === "") return;
      host.ask({ label: "App token", placeholder: "xapp-…", trim: true }, (app) => {
        if (app === "") {
          error = "Enter both the bot token and the app token.";
          host.refresh();
          return;
        }
        change("connect", { botToken: bot, appToken: app });
      });
    });
  };

  const copyManifest = () => {
    void host.track(
      call<{ readonly manifest?: string }>("slack.manifest").then(
        (reply) => {
          const manifest = reply.manifest ?? "";
          if (manifest === "") host.status("Could not copy the Slack app manifest.", "error");
          else if (host.copyToClipboard(manifest)) {
            host.status(
              "Slack app manifest copied. Paste it into a new app at api.slack.com/apps.",
            );
          } else host.status("Could not copy the Slack app manifest.", "error");
        },
        (cause: unknown) =>
          host.status(`Could not copy the Slack app manifest: ${errorText(cause)}`, "error"),
      ),
    );
  };

  const stateText = (current: SlackStatus) => {
    switch (current.state) {
      case "connected":
        return `Connected to ${current.team ?? "a workspace"} as ${current.bot ?? "the bot"}`;
      case "connecting":
      case "reconnecting":
        return "Connecting…";
      case "failed":
        return "Not connected";
      default:
        return "Not connected";
    }
  };

  return {
    id: "slack",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.slack",
        title: "Integrations: Slack",
        keywords: "integrations slack workspace bot token app token manifest socket mode connect",
        action: "section.open",
        payload: { id: "slack" },
      },
    ],
    open: () => {
      status = null;
      loadError = null;
      error = null;
      pending = null;
      changing += 1;
      machineId = null;
      load();
    },
    close: () => {
      generation += 1;
      changing += 1;
    },
    page: () => {
      const items: SectionItem[] = [];
      const target = machine();
      if (machines.length > 1 && target) {
        items.push({
          kind: "row",
          id: "machine",
          label: "Machine",
          value: target.label,
          run: () => {
            machineId = machines[(machines.indexOf(target) + 1) % machines.length]!.id;
            status = null;
            // A change still in flight was the other machine's.
            pending = null;
            changing += 1;
            load();
            host.refresh();
          },
        });
      }
      items.push({
        kind: "note",
        text: "Connect this environment to one Slack workspace. Plugins you allow to read or write Slack use it to post, follow threads and answer their own slash commands.",
        tone: "dim",
      });
      if (loadError !== null) {
        items.push({ kind: "note", text: `Could not load Slack: ${loadError}`, tone: "error" });
        items.push({ kind: "row", id: "retry", label: "Try again", run: load });
        return { title: "slack", items };
      }
      const current = status;
      if (current === null) {
        items.push({ kind: "note", text: "Reading Slack…" });
        return { title: "slack", items };
      }
      items.push({
        kind: "row",
        id: "status",
        label: "Status",
        value: pending === "connect" ? "Connecting…" : stateText(current),
        tone: current.state === "failed" ? "error" : "text",
      });
      const reason = error ?? (current.state === "failed" ? current.error : null);
      if (reason) items.push({ kind: "note", text: reason, tone: "error" });
      items.push({
        kind: "row",
        id: "tokens",
        label: "Tokens",
        value: current.tokensSet === true ? "set" : "not set",
      });
      if (pending === null) {
        items.push({
          kind: "row",
          id: "connect",
          label: current.tokensSet === true ? "Replace tokens" : "Connect",
          run: connect,
        });
        if (current.tokensSet === true) {
          items.push({
            kind: "row",
            id: "disconnect",
            label: "Disconnect",
            run: () => change("disconnect", {}),
          });
        }
      }
      items.push({ kind: "row", id: "manifest", label: "Copy app manifest", run: copyManifest });
      items.push({
        kind: "note",
        text: "Make a Slack app from the manifest at api.slack.com/apps, install it to the workspace, and add an app-level token with connections:write. Then paste the bot token and the app token here.",
        tone: "dim",
      });
      return { title: "slack", items };
    },
  };
}

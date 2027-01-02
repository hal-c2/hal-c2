import type { ProviderInstallState } from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";
import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { errorText } from "./shared.ts";

/** An instance whose runtime the MC can install itself (`setup.canInstall`: Antigravity's). */
export interface RuntimeOwner {
  readonly instanceId: string;
  readonly setup?: { readonly canInstall?: boolean };
}

/** What is known of the runtime of one instance; its error is that of its own last request. */
interface Runtime {
  state: ProviderInstallState | null;
  asking: boolean;
  error: string | null;
  stop: () => void;
}

const RUNNING: Readonly<Partial<Record<ProviderInstallState["phase"], string>>> = {
  downloading: "Downloading",
  extracting: "Extracting",
  verifying: "Checking the download",
};

const megabytes = (bytes: number) => `${(bytes / 1e6).toFixed(1)} MB`;

function progress({ phase, downloadedBytes, totalBytes }: ProviderInstallState): string {
  if (phase !== "downloading") return `${RUNNING[phase]}…`;
  return `Downloading ${megabytes(downloadedBytes)}${totalBytes ? ` of ${megabytes(totalBytes)}` : ""}`;
}

/** Installing, cancelling and removing the runtimes the MC manages, each instance for itself. */
export function managedRuntimes(
  host: SectionHost,
  /** Whether this session may manage providers, as far as is known. */
  allowed: () => boolean,
) {
  const { client } = host;
  const runtimes = new Map<string, Runtime>();

  const forget = (id: string) => {
    runtimes.get(id)?.stop();
    runtimes.delete(id);
  };

  const ask = (runtime: Runtime, method: string, payload: object) => {
    if (runtime.asking) return;
    runtime.asking = true;
    runtime.error = null;
    host.refresh();
    void host.track(
      client
        .mcCall(method, payload)
        .then(
          () => {},
          (cause: unknown) => {
            runtime.error = printable(errorText(cause));
          },
        )
        .then(() => {
          runtime.asking = false;
          host.refresh();
        }),
    );
  };

  const remove = (instanceId: string, runtime: Runtime, version: string | null) =>
    host.confirm(
      `Remove the downloaded runtime${version === null ? "" : ` ${printable(version)}`}? Every instance that runs it stops working until it is installed again. Sign-ins and threads are kept.`,
      () => {
        // What the user agreed to remove is what they were shown.
        const now = runtime.state;
        if (!now?.canRemove || RUNNING[now.phase] || now.installedVersion !== version) {
          host.status("The runtime changed meanwhile, so it was not removed.", "warning");
          return;
        }
        ask(runtime, "provider.install.remove", { instanceId });
      },
    );

  return {
    /** The instances there are now; those with a runtime the MC manages are followed. */
    cover: (providers: ReadonlyArray<RuntimeOwner>) => {
      const owners = new Set(
        providers.filter(({ setup }) => setup?.canInstall).map(({ instanceId }) => instanceId),
      );
      for (const id of runtimes.keys()) if (!owners.has(id)) forget(id);
      for (const id of owners) {
        if (runtimes.has(id)) continue;
        const runtime: Runtime = { state: null, asking: false, error: null, stop: () => {} };
        runtimes.set(id, runtime);
        runtime.stop =
          client.subscribeProviderInstall?.(id, (state) => {
            runtime.state = state;
            // It is there now, whoever installed it: an earlier request that failed is over.
            if (state.phase === "succeeded") runtime.error = null;
            host.refresh();
          }) ?? runtime.stop;
      }
    },
    close: () => {
      for (const id of runtimes.keys()) forget(id);
    },
    /** Why the instance's last request came to nothing. */
    failure: ({ instanceId }: RuntimeOwner, indent = 0): SectionItem[] => {
      const error = runtimes.get(instanceId)?.error ?? null;
      return error === null ? [] : [{ kind: "note", text: error, tone: "error", indent }];
    },
    rows: ({ instanceId }: RuntimeOwner): SectionItem[] => {
      const runtime = runtimes.get(instanceId);
      if (!runtime) return [];
      const row = (id: string, label: string, value: string, run: () => void): SectionItem => ({
        kind: "row",
        id,
        label,
        value: allowed() ? value : `${value} · This session may not change it`,
        ...(allowed() && !runtime.asking ? { run } : {}),
      });
      const { state } = runtime;
      // The MC checks what is stored itself, so an install need not wait for its first word.
      if (state === null) {
        const value = runtime.asking ? "Asking…" : "Checking the Antigravity runtime";
        return [
          row("runtime-install", "Install the runtime", value, () =>
            ask(runtime, "provider.install.start", { instanceId }),
          ),
        ];
      }
      const { installedVersion: installed, operationId, version } = state;
      if (RUNNING[state.phase]) {
        return [
          row("runtime-cancel", "Cancel the installation", progress(state), () => {
            if (operationId !== null)
              ask(runtime, "provider.install.cancel", { instanceId, operationId });
          }),
        ];
      }
      const label = installed === null ? "Install" : installed === version ? "Reinstall" : "Update";
      const size = state.totalBytes === null ? "" : ` · ${megabytes(state.totalBytes)} download`;
      const items = [
        row(
          "runtime-install",
          `${label} the runtime`,
          runtime.asking
            ? "Asking…"
            : installed === null
              ? `not installed${size}`
              : `${printable(installed)} installed`,
          () => ask(runtime, "provider.install.start", { instanceId }),
        ),
      ];
      if (state.message) {
        items.push({ kind: "note", text: printable(state.message), tone: "warning" });
      }
      if (state.canRemove) {
        items.push(
          row("runtime-remove", "Remove the runtime", "", () =>
            remove(instanceId, runtime, installed),
          ),
        );
      }
      return items;
    },
  };
}

import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

import { CliRenderEvents, createCliRenderer, type KeyEvent } from "@opentui/core";
import { installKittyClipboardExtension } from "@hal-c2/opentui-image";
import { runShell, type ShellApp } from "opentui-qml";

import { bundledAppVersion, resolveAppVersion } from "./appVersion.ts";
import { connectTui } from "./clusterClient.ts";
import { createEnvironments, savedAddresses } from "./environments.ts";
import { watchOuterColours } from "./terminalColours.ts";
import { detectInlineImageTransport, inlineImageProtocol } from "./terminalGraphics.ts";
import { createHost, type KeptText } from "./host/host.ts";
import { rebindFile } from "./keymap.ts";
import { drawnAsks } from "./host/drawnAsks.ts";
import { drawnTypes } from "./host/drawnTypes.ts";
import { setTerminalReorders, terminalReorders } from "./host/textDirection.ts";
import { fileMutedThreads, MUTED_THREADS_FILE } from "./host/mutedThreads.ts";
import { filePromptStash } from "./host/promptStash.ts";
import { fileSpaceDrafts } from "./host/spaceDraftStore.ts";
import { fileTimestampFormat, TIMESTAMP_FORMAT_FILE } from "./host/timestampFormatSetting.ts";
import { fileUsageView, USAGE_VIEW_FILE } from "./host/usageViewSetting.ts";
import { filePreferredEditor, PREFERRED_EDITOR_FILE } from "./host/preferredEditorSetting.ts";
import { COLOUR_THEME_FILE, fileColourTheme } from "./host/colourThemeSetting.ts";
import { fileProjectFolders, PROJECT_FOLDERS_FILE } from "./host/projectFoldersSetting.ts";
import { fileProjectFilter, PROJECT_FILTER_FILE } from "./host/projectFilterSetting.ts";
import { fileWorkingSection, WORKING_SECTION_FILE } from "./host/workingSectionSetting.ts";
import { fileWelcome, WELCOME_FILE } from "./host/welcomeSetting.ts";
import { EFFORT_DISPLAY_FILE, fileEffortDisplay } from "./host/effortDisplaySetting.ts";
import { enginePluginPort, filePluginStore, PLUGIN_RECORDS_FILE } from "./host/plugins.ts";
import {
  editAtPromptCursor,
  movePromptCursorToEnd,
  pasteAtPromptCursor,
} from "./host/promptCursor.ts";
import {
  PLUGINS_DIR,
  readUserConfig,
  resetKeymapFile,
  saveKeymapRebind,
} from "./host/userConfig.ts";
import {
  resolvePromptStashDir,
  resolveShellConfigDir,
  resolveSpaceDraftsDir,
} from "./shellConfigDir.ts";
import {
  connectRemoteMc,
  credentialsPath,
  findLocalMc,
  LaunchError,
  type McTarget,
  describeMc,
  parseLaunchArgs,
  resolveMcDirs,
} from "./mcDiscovery.ts";
import { makeHttpSocketTicketMinter } from "./socketTicket.ts";
import { currentColourTheme, environmentThemeKey, setColourTheme } from "./theme.ts";
import { thisMachineId } from "./thisMachine.ts";
import {
  ensureColorCapabilityEnv,
  prepareTerminalViewport,
  scheduleColorCapabilityLog,
  tuiRendererConfig,
} from "./terminalStartup.ts";

// oxlint-disable-next-line hal-c2/no-global-process-runtime -- @hal-c2/shared/hostProcess imports node:sea, which the Bun-run TUI lacks.
const hostPlatform = process.platform;

// The Bun entry point (`mise run tui`). It finds the MC on this machine, or pairs
// with a remote one from `--url` (mcDiscovery.ts), and buys its socket tickets
// over HTTP. Switching environments ends one run of the client and starts the
// next on the same renderer (`runEnvironment`).

/** Where to connect first and as whom, and where this machine's MC and the saved sessions are. */
async function resolveConnection() {
  const args = parseLaunchArgs(process.argv.slice(2));
  const dirs = {
    baseDir: args.baseDir,
    dev: args.dev,
    env: process.env,
    homeDir: NodeOS.homedir(),
    platform: hostPlatform,
  };
  const places = { dirs: resolveMcDirs(dirs), credentialsPath: credentialsPath(dirs) };
  const mc =
    args.url === undefined
      ? await findLocalMc(places)
      : await connectRemoteMc({ ...places, url: args.url });
  return { mc, places, targeted: args.url !== undefined };
}

/** How long an environment that is not connected gets to answer before it counts as offline. */
const REACH_TIMEOUT_MS = 5_000;

/**
 * Dev mode (`HAL_C2_TUI_DEV=1`): tell the host when one of the loaded plugin
 * files is saved. Editors write in bursts and often replace the file, so the
 * directory is watched and a burst is reported once.
 */
function watchPluginFiles(
  files: ReadonlyArray<string>,
  onChange: (file: string) => void,
): () => void {
  const timers = new Map<string, ReturnType<typeof setTimeout>>();
  const watchers = [...new Set(files.map((file) => NodePath.dirname(file)))].flatMap((dir) => {
    try {
      return [
        NodeFS.watch(dir, (_event, name) => {
          const file = name === null ? null : NodePath.join(dir, String(name));
          if (file === null || !files.includes(file)) return;
          clearTimeout(timers.get(file));
          timers.set(
            file,
            setTimeout(() => {
              timers.delete(file);
              onChange(file);
            }, 100),
          );
        }),
      ];
    } catch {
      // A directory that cannot be watched: its plugins are reloaded on restart.
      return [];
    }
  });
  return () => {
    for (const timer of timers.values()) clearTimeout(timer);
    for (const watcher of watchers) watcher.close();
  };
}

/**
 * The `HalC2.Tui` bricks ship next to the bundle (`dist/qml`, copied by the build)
 * and live at `apps/tui/qml` when running from source.
 */
function resolveQmlDir(): string {
  const here = NodePath.dirname(NodeURL.fileURLToPath(import.meta.url));
  const bundled = NodePath.join(here, "qml");
  return NodeFS.existsSync(NodePath.join(bundled, "HalC2/Tui/qmldir"))
    ? bundled
    : NodePath.join(here, "../qml");
}

async function main(): Promise<void> {
  const logPath = process.env.HAL_C2_TUI_LOG ?? NodePath.join(NodeOS.tmpdir(), "hal-c2-tui.log");
  const appendLog = (line: string) => {
    try {
      NodeFS.appendFileSync(logPath, `${line}\n`);
    } catch {
      // Diagnostics only — never let logging break the UI.
    }
  };

  // Read the user's keymap and plugin locations before connecting or taking over
  // the terminal, so a broken keymap.json stops here with a readable error.
  const configDir = resolveShellConfigDir({
    env: process.env,
    homeDir: NodeOS.homedir(),
    platform: hostPlatform,
  });
  const dirs = { env: process.env, homeDir: NodeOS.homedir(), platform: hostPlatform };
  const stashDir = resolvePromptStashDir(dirs);
  const spaceDraftsDir = resolveSpaceDraftsDir(dirs);
  const configWarnings: string[] = [];
  const userConfig = readUserConfig({
    configDir,
    pluginPaths: process.env.HAL_C2_TUI_PLUGINS,
    warn: (message) => configWarnings.push(message),
  });

  let connection: Awaited<ReturnType<typeof resolveConnection>>;
  try {
    connection = await resolveConnection();
  } catch (error) {
    if (!(error instanceof LaunchError)) throw error;
    process.stderr.write(`hal-c2 tui: ${error.message}\n`);
    process.exit(1);
  }

  // A tmux pane can still be showing scrollback when this child starts. Return it
  // to the live screen before entering OpenTUI's alternate screen so the complete
  // first frame is visible without requiring the user to scroll to the bottom.
  prepareTerminalViewport();
  ensureColorCapabilityEnv();

  // Render on a transparent background so the user's terminal theme (and its own
  // background colour) shows through instead of OpenTUI's opaque default. Mouse
  // motion stays disabled so terminal drag-selection works, while clicks and wheel
  // reporting remain enabled explicitly in the shared renderer configuration.
  setTerminalReorders(terminalReorders(process.env));
  const inlineImages = detectInlineImageTransport();
  const outer = watchOuterColours();
  const renderer = await createCliRenderer({
    ...tuiRendererConfig(),
    prependInputHandlers: [outer.read],
  });

  scheduleColorCapabilityLog({ log: appendLog, capabilities: () => renderer.capabilities });
  installKittyClipboardExtension(renderer, {
    tmuxPassthrough: inlineImages !== null,
  });

  let resolveDone: () => void = () => {};
  const done = new Promise<void>((resolve) => {
    resolveDone = resolve;
  });
  let exiting = false;
  const handleExit = () => {
    if (exiting) return;
    exiting = true;
    try {
      if (!renderer.isDestroyed) renderer.destroy();
    } catch {
      // best effort — destroy restores the terminal
    }
    resolveDone();
  };

  // The renderer reads keys from here on, but the shell's keymap (which turns ^C
  // into `app.quit`) only exists once the shell has loaded. Until then this
  // listener is what lets the user out; the race below stops waiting for the load.
  const quitWhileShellLoads = (key: KeyEvent) => {
    if (key.ctrl && key.name === "c") handleExit();
  };

  const { targeted } = connection;
  let current = connection.mc;
  /** Ends the run of the current environment, and starts one on the target. */
  let open: (target: McTarget) => void = () => {};
  const environments = createEnvironments({
    ...connection.places,
    current: () => current,
    open: (target) => open(target),
    thisMachineId,
    timeoutMs: REACH_TIMEOUT_MS,
  });
  /** keymap.json as the client last wrote it: a key given in one environment holds in the next. */
  let keymap = userConfig.keymap;
  /** What the user has not sent, by environment, for when the client comes back to it. */
  const kept = new Map<string, KeptText>();

  /**
   * Runs the client on `current` until the user quits (null) or switches (where to).
   * Everything it made is gone when it returns: only the renderer and `kept` last.
   */
  const runEnvironment = async (): Promise<McTarget | null> => {
    const { promise: left, resolve: leave } = Promise.withResolvers<McTarget | null>();
    open = leave;
    void done.then(() => leave(null));
    const target = current;
    const { origin, bearerToken, environmentId, orchestrationProtocolVersion } = target;
    const client = connectTui({
      origin,
      bearerToken,
      environmentId,
      orchestrationProtocolVersion,
      mintSocketUrl: (at) => makeHttpSocketTicketMinter(at)(),
      describe: (at) => describeMc(at.origin),
      ...savedAddresses(target, connection.places),
      onRoute: ({ origin, bearerToken }) => {
        if (current.environmentId === environmentId) current = { ...current, origin, bearerToken };
      },
      logPath,
    });
    renderer.keyInput.on("keypress", quitWhileShellLoads);
    // A theme the last environment published is not this one's.
    if (currentColourTheme().startsWith(environmentThemeKey(""))) setColourTheme("terminal");

    let shellRoot: Parameters<typeof movePromptCursorToEnd>[0] | null = null;
    const host = createHost({
      client,
      environments,
      kept: kept.get(environmentId),
      get origin() {
        return current.origin;
      },
      size: { columns: renderer.width, rows: renderer.height },
      onQuit: handleExit,
      log: appendLog,
      startupWarnings: configWarnings,
      keymapOverrides: keymap,
      promptCursorToEnd: (text) => {
        if (shellRoot) movePromptCursorToEnd(shellRoot, text);
      },
      editAtPromptCursor: (edit) => shellRoot !== null && editAtPromptCursor(shellRoot, edit),
      pasteAtPromptCursor: (text) => (shellRoot ? pasteAtPromptCursor(shellRoot, text) : null),
      features: {
        saveKeymap: (action, chord) => {
          keymap = rebindFile(keymap ?? {}, action, chord);
          saveKeymapRebind(configDir, action, chord);
        },
        resetKeymap: () => {
          const aside = resetKeymapFile(configDir);
          keymap = undefined;
          return aside;
        },
        // The kitty keyboard protocol; the terminal answers some time after the start.
        tellsKeysApart: () => renderer.capabilities?.kitty_keyboard === true,
        onKeyReporting: (changed) => {
          renderer.on(CliRenderEvents.CAPABILITIES, changed);
          return () => renderer.off(CliRenderEvents.CAPABILITIES, changed);
        },
      },
      inlineImages,
      imageProtocol: inlineImageProtocol(process.env),
      // Cell pixels size image previews; unknown until the terminal reports them.
      cellPixels: () =>
        renderer.resolution && renderer.width > 0 && renderer.height > 0
          ? {
              width: renderer.resolution.width / renderer.width,
              height: renderer.resolution.height / renderer.height,
            }
          : null,
      drawnAsks: () => drawnAsks(renderer),
      outerColours: () => outer.colours(renderer.themeMode),
      copyToClipboard: (text) => {
        renderer.copyToClipboardOSC52(text);
        return renderer.isOsc52Supported();
      },
      // The HAL-C2 release this client is; servers behind it are offered an update.
      appVersion: resolveAppVersion(process.env, bundledAppVersion),
      dismissedUpdates: fileMutedThreads(NodePath.join(configDir, "dismissed-updates.json")),
      dismissedFallbacks: fileMutedThreads(NodePath.join(configDir, "dismissed-fallbacks.json")),
      promptStash: filePromptStash(stashDir),
      spaceDrafts: fileSpaceDrafts(spaceDraftsDir),
      // Plugins turned off, and where downloaded ones came from, are this device's too.
      pluginStore: filePluginStore(NodePath.join(configDir, PLUGIN_RECORDS_FILE)),
      pluginDir: NodePath.join(configDir, PLUGINS_DIR),
      ...(process.env.HAL_C2_TUI_DEV === "1" ? { watchPlugins: watchPluginFiles } : {}),
      // Muted threads are this device's: they live beside the user's shell config.
      mutedThreads: fileMutedThreads(NodePath.join(configDir, MUTED_THREADS_FILE)),
      timestampFormat: fileTimestampFormat(NodePath.join(configDir, TIMESTAMP_FORMAT_FILE)),
      effortDisplay: fileEffortDisplay(NodePath.join(configDir, EFFORT_DISPLAY_FILE)),
      workingSection: fileWorkingSection(NodePath.join(configDir, WORKING_SECTION_FILE)),
      // Started for a machine the user named, it goes there, not to the Welcome page.
      ...(targeted ? {} : { welcome: fileWelcome(NodePath.join(configDir, WELCOME_FILE)) }),
      projectFilter: fileProjectFilter(
        NodePath.join(configDir, PROJECT_FILTER_FILE),
        environmentId,
      ),
      projectFolders: fileProjectFolders(
        NodePath.join(configDir, PROJECT_FOLDERS_FILE),
        environmentId,
      ),
      colourTheme: fileColourTheme(NodePath.join(configDir, COLOUR_THEME_FILE), environmentId),
      usageView: fileUsageView(NodePath.join(configDir, USAGE_VIEW_FILE)),
      preferredEditor: filePreferredEditor(NodePath.join(configDir, PREFERRED_EDITOR_FILE)),
      // So are the Space pane's project sections the user expanded.
      projectSections: fileMutedThreads(NodePath.join(configDir, "space-sections.json")),
      // ^G: hand the terminal to the editor, then take the screen back.
      runEditor: async ({ cmd, args }, file) => {
        renderer.suspend();
        try {
          await new Promise<void>((resolve, reject) => {
            const child = NodeChildProcess.spawn(cmd, [...args, file], { stdio: "inherit" });
            child.once("exit", () => resolve());
            child.once("error", reject);
          });
        } finally {
          renderer.resume();
          renderer.requestRender();
        }
      },
    });

    const resize = (columns: number, rows: number) => host.resize({ columns, rows });
    let app: ShellApp | null = null;
    try {
      renderer.on("resize", resize);

      const qmlDir = resolveQmlDir();
      const shell = runShell({
        appId: "hal-c2",
        renderer,
        defaultShell: NodePath.join(qmlDir, "HalC2/Tui/DefaultShell.qml"),
        modules: { "HalC2.Tui": NodePath.join(qmlDir, "HalC2/Tui") },
        importPaths: [qmlDir],
        configDir,
        plugins: [...userConfig.plugins],
        pluginDirs: [...userConfig.pluginDirs],
        ...(keymap ? { keymap } : {}),
        singletons: { Shell: host.Shell, Theme: host.Theme },
        types: drawnTypes,
        watch: process.env.HAL_C2_TUI_DEV === "1",
        onWarning: host.reportWarning,
        onError: host.reportError,
      });
      app = (await Promise.race([shell, done])) ?? null;
      renderer.keyInput.off("keypress", quitWhileShellLoads);
      const loaded = app;
      if (loaded) {
        shellRoot = loaded.root;
        host.attachPlugins(enginePluginPort(loaded.engine, () => loaded.root));
      }

      const next = await left;
      kept.set(environmentId, host.kept());
      return next;
    } finally {
      renderer.off("resize", resize);
      renderer.keyInput.off("keypress", quitWhileShellLoads);
      app?.destroy();
      host.destroy();
      // A socket that does not close in time closes behind the next environment, or at exit.
      await Promise.race([
        client.dispose().catch(() => {}),
        new Promise((resolve) => setTimeout(resolve, 300)),
      ]);
    }
  };

  try {
    // Raw mode usually delivers Ctrl+C as a keystroke (the shell dispatches
    // `app.quit`), but some terminals/multiplexers send a real signal — handle
    // both so one press quits. `Qt.quit()` from a user shell destroys the renderer.
    process.once("SIGINT", handleExit);
    process.once("SIGTERM", handleExit);
    renderer.once("destroy", handleExit);

    for (let next: McTarget | null = current; next; next = await runEnvironment()) current = next;
  } catch (error) {
    // Restore the terminal before the error propagates — otherwise it's left in
    // raw/alt-screen mode with a garbled message.
    handleExit();
    throw error;
  }
  // Force the exit: a socket still closing would keep Bun's event loop alive,
  // so a single Ctrl+C wouldn't fully quit.
  process.exit(0);
}

main().catch((error) => {
  process.stderr.write(`hal-c2 tui crashed: ${String(error)}\n`);
  process.exit(1);
});

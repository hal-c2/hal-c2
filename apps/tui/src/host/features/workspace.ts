import type { PreviewSessionSnapshot, ProjectId, ProjectScript, ThreadId } from "@hal-c2/contracts";
import { normalizePreviewUrl } from "@hal-c2/shared/preview";
import { createComputed, createRoot } from "opentui-qml";

import {
  checkoutsOf,
  organizeActions,
  organizeCheckouts,
  removeCheckouts,
  renameCheckouts,
} from "../projectCheckouts.ts";
import { plainText, type StyledText } from "../styledText.ts";
import { previewAddressProblem } from "./previewAddress.ts";
import { settledLeftOut } from "../../sidebar.logic.ts";
import { soleProjectScope } from "../../store.ts";
import { errorText, payloadField, type Feature, type FeatureKit } from "./kit.ts";

const URL_IN_OUTPUT = /https?:\/\/[^\s"'<>)\]]+/g;

/**
 * The open thread's project from the terminal: rename it, remove it, change its
 * workspace trust, run its scripts in the thread's terminal after that trust
 * check, and show the preview links it serves (the server's open previews and
 * the URLs its terminal has printed).
 */
export function createWorkspaceFeature(kit: FeatureKit): Feature {
  const { client, store } = kit;
  // The script run last in each project is offered first, as in the other clients.
  const lastRun = new Map<string, string>();
  // Scripts that open their URL as a preview once the terminal shows it.
  let awaitingUrls: Array<{ readonly threadId: string; readonly url: string }> = [];

  /** The open thread's project, else the list's scope, else the only project there is. */
  const project = () => {
    const current = store.getState();
    const selection = current.selection;
    const projects = current.shell?.projects ?? [];
    const id =
      selection?.kind === "project"
        ? selection.id
        : selection?.kind === "thread"
          ? (current.shell?.threads.find((thread) => thread.id === selection.id)?.projectId ?? null)
          : soleProjectScope(current);
    return (
      projects.find((candidate) => candidate.id === id) ??
      (id === null && projects.length === 1 ? projects[0]! : null)
    );
  };
  const scripts = (): ReadonlyArray<ProjectScript> => project()?.scripts ?? [];
  /** The script the user ran last here, else the project's first. */
  const preferred = () => {
    const current = project();
    const all = scripts();
    return all.find((script) => script.id === lastRun.get(current?.id ?? "")) ?? all[0] ?? null;
  };

  // --- project ---------------------------------------------------------------

  const rename = (projectId?: string) => {
    const current = projectId === undefined ? project() : projectById(projectId);
    if (!current) return;
    const checkouts = checkoutsOf(store.getState().shell?.projects ?? [], current);
    kit.ask({
      label: "project name",
      value: current.title,
      onSubmit: (title) => {
        if (title !== "" && checkouts.every((checkout) => checkout.title === title)) return;
        void kit.track(renameCheckouts(kit, checkouts, title, errorText));
      },
    });
  };

  /** Pin, archive or the way back for `projectId` (else the current project), where its MCs keep them. */
  const organizing = (projectId?: string) => {
    const current = projectId === undefined ? project() : projectById(projectId);
    if (!current) return [];
    const checkouts = checkoutsOf(store.getState().shell?.projects ?? [], current);
    return organizeActions(checkouts, kit.keepsOrganization).map((action) => ({
      action,
      title: current.title,
    }));
  };

  const projectById = (id: string) =>
    store.getState().shell?.projects.find((candidate) => candidate.id === id) ?? null;

  /** Ask, then remove `projectId` (the current project without one) from every machine. */
  const remove = (projectId?: string) => {
    const current = projectId === undefined ? project() : projectById(projectId);
    if (!current) return;
    const state = store.getState();
    const checkouts = checkoutsOf(state.shell?.projects ?? [], current);
    const ids = new Set(checkouts.map((checkout) => checkout.id));
    const threads =
      (state.shell?.threads ?? []).filter((thread) => ids.has(thread.projectId)).length +
      settledLeftOut(state.shell, (id) => ids.has(id as ProjectId));
    const several = checkouts.length > 1;
    const clears =
      threads === 0
        ? "It has no threads."
        : `Clears its ${threads} thread${threads === 1 ? " and its" : "s and their"} conversation history.`;
    const removes = several
      ? `Removes its ${checkouts.length} checkouts on ${checkouts.map((checkout) => checkout.machine ?? "this machine").join(" and ")}. ${clears}`
      : clears;
    // Under the choices, in full: the row above it is cut to the menu's width.
    const goes = `${threads === 0 ? "Any" : threads === 1 ? "That thread and any" : "Those threads and any"} archived threads are deleted from HAL-C2. The provider's own sessions are kept.`;
    const detail = several ? `${removes} ${goes}` : goes;
    kit.menu({
      title: `remove ${current.title}${several ? " everywhere" : ""}? its files on disk are kept`,
      options: [
        { label: `Keep ${current.title}`, description: "Change nothing.", value: "keep", detail },
        {
          label: `Remove ${current.title}${several ? " everywhere" : ""}`,
          description: removes,
          value: "remove",
          detail,
        },
      ],
      onChoose: (choice) => {
        if (choice !== "remove") return;
        void kit.track(removeCheckouts(kit, checkouts, current.title, errorText));
      },
    });
  };

  // --- workspace trust -------------------------------------------------------

  const changeTrust = () => {
    const current = project();
    if (!current) return;
    const trusting = current.trusted === false;
    kit.menu({
      title: trusting ? `trust ${current.title}?` : `mark ${current.title} untrusted?`,
      options: [
        { label: "Cancel", description: "Change nothing.", value: "cancel" },
        {
          label: trusting ? "Trust project" : "Mark untrusted",
          description: trusting
            ? "Repository-supplied setup scripts, actions and environment commands may run."
            : "Defer repository-supplied setup scripts and environment commands; actions ask before trusting again.",
          value: "change",
        },
      ],
      onChoose: (choice) => {
        if (choice !== "change") return;
        void kit.track(
          client.updateProject(current.id, { trusted: trusting }).then(
            () => {
              kit.status(
                trusting ? `Trusted ${current.title}.` : `${current.title} is untrusted.`,
                "success",
              );
              kit.commandsChanged();
            },
            (error: unknown) =>
              kit.status(`Could not save project trust: ${errorText(error)}`, "error"),
          ),
        );
      },
    });
  };

  // --- scripts ---------------------------------------------------------------
  const run = (script: ProjectScript) => {
    const workspace = kit.workspace();
    const current = project();
    if (!workspace || !current) {
      kit.status("Open a thread to run a script in its terminal.", "warning");
      return;
    }
    lastRun.set(current.id, script.id);
    // One runner for the palette, the projects page and a script's shortcut (terminalState.ts).
    kit.dispatch("project.action.run", { projectId: current.id, actionId: script.id });
    if (current.trusted === false) {
      kit.commandsChanged();
      return;
    }
    if (script.autoOpenPreview === true && script.previewUrl) {
      awaitingUrls = [...awaitingUrls, { threadId: workspace.threadId, url: script.previewUrl }];
    }
    kit.commandsChanged();
  };

  const pickScript = () => {
    const all = scripts();
    if (all.length === 0) {
      kit.status("This project has no scripts; add one from the palette.", "info");
      return;
    }
    kit.menu({
      title: "scripts",
      searchable: true,
      options: all.map((script) => ({
        label: script.name,
        description: script.command,
        value: script.id,
      })),
      index: Math.max(
        0,
        all.findIndex((script) => script.id === preferred()?.id),
      ),
      onChoose: (id) => {
        const script = scripts().find((candidate) => candidate.id === id);
        if (script) run(script);
      },
    });
  };

  // --- previews --------------------------------------------------------------

  const terminalText = () => {
    const terminal = kit.state.get("terminal") as { lines?: ReadonlyArray<StyledText> } | undefined;
    return (terminal?.lines ?? []).map((line) => plainText(line).trimEnd()).join("\n");
  };
  const announcedUrls = () => [...new Set(terminalText().match(URL_IN_OUTPUT) ?? [])];

  /** Why a preview's page did not load, or null when it did (or is still loading). */
  const loadFailure = (session: PreviewSessionSnapshot | undefined): string | null =>
    session?.navStatus._tag === "LoadFailed"
      ? session.navStatus.description || `error ${session.navStatus.code}`
      : null;

  const previewActions = (threadId: ThreadId, url: string, tabId: string | null) => {
    kit.menu({
      title: url,
      options: [
        ...(tabId === null
          ? [
              {
                label: "Open as a preview",
                description: "The other clients show it in their preview pane.",
                value: "open",
              },
            ]
          : []),
        { label: "Copy link", description: "To open in your own browser.", value: "copy" },
        ...(tabId !== null
          ? [
              {
                label: "Open in browser",
                description: "The page opens in your own browser, never in the terminal.",
                value: "browser",
              },
              { label: "Refresh", description: "Load the page again.", value: "refresh" },
              { label: "Close preview", description: "Remove it from the list.", value: "close" },
            ]
          : []),
      ],
      onChoose: (choice) => {
        if (choice === "copy") {
          const copied = kit.copy(url);
          kit.status(
            copied ? "Link copied." : "This terminal has no clipboard access.",
            copied ? "success" : "warning",
          );
          return;
        }
        if (choice === "browser") {
          // As "View PR": the terminal hands the link over. The address stays on screen as an
          // OSC 8 hyperlink that the user's own terminal opens on Ctrl-click, also over ssh;
          // the TUI starts no browser, since it may run on another machine than the screen.
          const copied = kit.copy(url);
          kit.status(
            copied
              ? "Link copied. Ctrl-click the link to open it in your browser."
              : "Ctrl-click the link to open it in your browser.",
            copied ? "success" : "info",
          );
          kit.menu({
            title: "open in your browser",
            options: [
              { label: url, description: "Ctrl-click, or Esc to leave.", value: "link", href: url },
            ],
            onChoose: () => {},
          });
          return;
        }
        if (choice === "refresh") {
          // The page is loaded where the MC shows it; what it found is read back.
          void kit.track(
            client
              .refreshPreview(threadId, tabId!)
              .then(() => client.listPreviews(threadId))
              .then(
                (sessions) => {
                  const failure = loadFailure(sessions.find((session) => session.tabId === tabId));
                  if (failure) kit.status(`Preview unreachable: ${url} (${failure})`, "error");
                  else kit.status(`Preview refreshed: ${url}`, "success");
                },
                (error: unknown) => kit.status(`Preview failed: ${errorText(error)}`, "error"),
              ),
          );
          return;
        }
        const request =
          choice === "open"
            ? client.openPreview(threadId, url).then(() => `Preview opened: ${url}`)
            : client.closePreview(threadId, tabId!).then(() => `Preview closed: ${url}`);
        void kit.track(
          request.then(
            (message) => kit.status(message, "success"),
            (error: unknown) => kit.status(`Preview failed: ${errorText(error)}`, "error"),
          ),
        );
      },
    });
  };

  /** Ask for an address and open it as a tab on the MC, with the scheme the host calls for. */
  const openBrowserTab = () => {
    const workspace = kit.workspace();
    if (!workspace) return;
    const threadId = workspace.threadId as ThreadId;
    kit.ask({
      label: "browser tab address",
      placeholder: "localhost:5173",
      onSubmit: (typed) => {
        if (typed === "") return;
        const problem = previewAddressProblem(typed);
        if (problem) {
          kit.status(problem, "error");
          return;
        }
        const url = normalizePreviewUrl(typed);
        void kit.track(
          client.openPreview(threadId, url).then(
            () => kit.status(`Preview opened: ${url}`, "success"),
            (error: unknown) => kit.status(`Preview failed: ${errorText(error)}`, "error"),
          ),
        );
      },
    });
  };

  const openPreviews = () => {
    const workspace = kit.workspace();
    if (!workspace) return;
    const threadId = workspace.threadId as ThreadId;
    void kit.track(
      client.listPreviews(threadId).then(
        (sessions) => {
          const open = sessions.flatMap((session) =>
            "url" in session.navStatus
              ? [
                  {
                    url: session.navStatus.url as string,
                    tabId: session.tabId as string,
                    failure: loadFailure(session),
                  },
                ]
              : [],
          );
          const listed = new Set(open.map((session) => session.url));
          // The addresses the project's scripts are set to serve, then what the terminal printed.
          const configured = scripts().flatMap((script) =>
            script.previewUrl && !listed.has(script.previewUrl)
              ? [{ url: script.previewUrl, name: script.name }]
              : [],
          );
          for (const entry of configured) listed.add(entry.url);
          const announced = announcedUrls().filter((url) => !listed.has(url));
          if (open.length + configured.length + announced.length === 0) {
            kit.status("No previews: nothing is open and the terminal shows no URL.", "info");
            return;
          }
          kit.menu({
            title: "previews",
            searchable: true,
            options: [
              ...open.map((session) => ({
                label: session.url,
                description: session.failure
                  ? `open preview · unreachable: ${session.failure}`
                  : "open preview",
                value: JSON.stringify({ url: session.url, tabId: session.tabId }),
              })),
              ...configured.map((entry) => ({
                label: entry.url,
                description: `configured for ${entry.name}`,
                value: JSON.stringify({ url: entry.url, tabId: null }),
              })),
              ...announced.map((url) => ({
                label: url,
                description: "seen in the terminal",
                value: JSON.stringify({ url, tabId: null }),
              })),
            ],
            onChoose: (value) => {
              const picked = JSON.parse(value) as { url: string; tabId: string | null };
              previewActions(threadId, picked.url, picked.tabId);
            },
          });
        },
        (error: unknown) => kit.status(`Could not list previews: ${errorText(error)}`, "error"),
      ),
    );
  };

  // A script set to open its URL: once the terminal prints it, it becomes a preview.
  const dispose = createRoot((disposeRoot) => {
    createComputed(() => {
      kit.state.get("terminal");
      if (awaitingUrls.length === 0) return;
      const shown = terminalText();
      const ready = awaitingUrls.filter((entry) => shown.includes(entry.url));
      if (ready.length === 0) return;
      awaitingUrls = awaitingUrls.filter((entry) => !ready.includes(entry));
      for (const entry of ready) {
        void kit.track(
          client.openPreview(entry.threadId as ThreadId, entry.url).then(
            () => kit.status(`Preview opened: ${entry.url}`, "success"),
            (error: unknown) => kit.status(`Preview failed: ${errorText(error)}`, "error"),
          ),
        );
      }
    });
    return disposeRoot;
  });

  return {
    dispose,
    commands: () => {
      const current = project();
      if (!current) return [];
      const first = preferred();
      return [
        ...(first
          ? [
              {
                id: "script.run",
                title: `Run ${first.name}`,
                keywords: `project script ${first.command}`,
                action: "script.run",
              },
            ]
          : []),
        ...(scripts().length > 1
          ? [
              {
                id: "script.pick",
                title: "Run a project script…",
                keywords: scripts()
                  .map((script) => script.name)
                  .join(" "),
                action: "script.pick",
              },
            ]
          : []),
        {
          id: "script.edit",
          title: "Add or edit a project script…",
          keywords: "action command",
          action: "script.edit",
        },
        ...(kit.workspace()
          ? [
              {
                id: "previews.open",
                title: "Previews",
                keywords: "url dev server browser link localhost",
                action: "previews.open",
              },
              {
                id: "previews.openTab",
                title: "Open browser tab…",
                keywords: "url address page localhost web",
                action: "previews.openTab",
              },
            ]
          : []),
        {
          id: "project.trust",
          title:
            current.trusted === false
              ? `Trust project ${current.title}…`
              : `Mark ${current.title} untrusted…`,
          keywords: "workspace repository security scripts environment",
          action: "project.trust",
        },
        ...organizing().map(({ action, title }) => ({
          id: `project.${action.id}`,
          title: `${action.label} project ${title}`,
          keywords: "organize favourite first hide pickers",
          action: `project.${action.id}`,
        })),
        {
          id: "project.rename",
          title: `Rename project ${current.title}…`,
          keywords: "title",
          action: "project.rename",
        },
        {
          id: "project.remove",
          title: `Remove project ${current.title}…`,
          keywords: "delete forget",
          action: "project.remove",
        },
      ];
    },
    dispatch: (action, payload) => {
      switch (action) {
        case "project.rename":
          rename();
          return true;
        case "project.pin":
        case "project.archive": {
          const id = payloadField(payload, "projectId");
          const wanted = organizing(typeof id === "string" ? id : undefined).find(
            (entry) => `project.${entry.action.id}` === action,
          );
          if (wanted) {
            void kit.track(organizeCheckouts(kit, wanted.action, wanted.title, errorText));
          }
          return true;
        }
        case "project.trust":
          changeTrust();
          return true;
        case "project.remove": {
          const id = payloadField(payload, "projectId");
          remove(typeof id === "string" ? id : undefined);
          return true;
        }
        case "script.run": {
          const id = payloadField(payload, "id");
          const script =
            typeof id === "string"
              ? scripts().find((candidate) => candidate.id === id)
              : preferred();
          if (script) run(script);
          else pickScript();
          return true;
        }
        case "script.pick":
          pickScript();
          return true;
        case "script.edit": {
          // The project's page holds its scripts: add, edit, delete, import from hal-c2.json.
          const current = project();
          if (current) kit.dispatch("section.open", { id: "projects", projectId: current.id });
          return true;
        }
        case "previews.open":
          openPreviews();
          return true;
        case "previews.openTab":
          openBrowserTab();
          return true;
        default:
          return false;
      }
    },
  };
}

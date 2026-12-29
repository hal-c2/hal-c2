// The workspace file browser (palette → Browse files), host side. It takes the conversation pane's place with the workspace as a
// tree, folders collapsed, and opens a file in the same pane. The listing and the open file live here; the
// FilesPanel and FileViewer bricks only paint `files` and dispatch `files.*`.
import * as NodePath from "node:path";

import type { ImagePreview } from "@hal-c2/opentui-image";
import type { ProjectEntry } from "@hal-c2/contracts";

import type { ImageDecoder } from "../composerAttachments.ts";
import type { TuiClient } from "../connection.ts";
import { EDITORS } from "@hal-c2/contracts";

import { filetypeForPath } from "../diffSplit.ts";
import { renderedFileKind, renderedFileMarkdown } from "../filePreview.ts";
import { buildFileTree, collectDirPaths, flattenFileTree, type FlatTreeRow } from "../fileTree.ts";
import { clip } from "../format.ts";
import { fileGlyph, fileTypeColor } from "../icons.ts";
import { ansi, type Palette, THEME } from "../theme.ts";
import type { StatusKind } from "../store.ts";
import { FILES_ELSEWHERE, type LocalPath } from "../thisMachine.ts";
import { createCodeColours, type CodeColours } from "./codeColours.ts";
import type { PickRequest } from "./composerState.ts";
import { IMAGE_READ_ONLY, isImageFile, readFileImage } from "./fileImage.ts";
import { fitImageToCells } from "./imageViewer.ts";
import { findLinkedFile } from "./linkedFile.ts";
import { createMermaidDiagrams, type MermaidDiagrams } from "./mermaidDiagrams.ts";
import { linkFromDocument, missingFile, outsideWorkspace, unreadableFile } from "./openedFile.ts";
import { pathLine } from "../controlCharacters.ts";
import { memoryPreferredEditor, type PreferredEditorStore } from "./preferredEditorSetting.ts";
import {
  chipFile,
  chunk,
  markdownBlockLines,
  plainText,
  styled,
  type FileLink,
  type StyledText,
} from "./styledText.ts";
import { reorderedRows, visualRows } from "./textDirection.ts";
import { fileAt } from "./timelineRuns.ts";
import { type CellPixels, FALLBACK_CELL_PIXELS } from "./timelineState.ts";

/** Rows the panel's border and header take. */
export const FILES_CHROME_ROWS = 3;

export interface TuiFilesRow {
  readonly kind: "dir" | "file";
  readonly path: string;
  /** The row as drawn: selection marker, indent, folder or file glyph, name. */
  readonly text: string;
  /** The same row styled as FilesView draws it. */
  readonly line: StyledText;
  readonly selected: boolean;
}

export interface TuiFileViewerState {
  readonly path: string;
  readonly status: "loading" | "ready" | "error";
  /** What to show instead of contents: loading, the read error, or "(empty file)". */
  readonly message: string;
  /** Tree-sitter filetype, or "" for plain text. */
  readonly filetype: string;
  /** The visible lines, from `top`. */
  readonly text: string;
  readonly top: number;
  readonly lineCount: number;
  /** The file can be shown rendered (Markdown, delimited data, HTML) as well as its text. */
  readonly renderable: boolean;
  /** The rendering (the visible lines, from `top`); null shows `text`, the file's source. */
  readonly rendered: ReadonlyArray<StyledText> | null;
  /** The editor is open on the file (mode "fileEdit"); it holds `editText` when `editSeq` changes. */
  readonly editing: boolean;
  readonly editText: string;
  readonly editSeq: number;
  /** Whether the edit is on disk: "error" keeps the edit and says so. */
  readonly save: "saved" | "pending" | "error";
  /** Why the file cannot be edited here, or null. */
  readonly readOnly: string | null;
  /** The file as the image it is, fitted to the pane in cells; null for any other file. */
  readonly image: {
    readonly source: ImagePreview["source"];
    readonly columns: number;
    readonly rows: number;
  } | null;
}

/** Published under `files`. */
export interface TuiFilesState {
  readonly open: boolean;
  /** Opened to pick an image for the prompt: Enter on a file attaches it. */
  readonly attach: boolean;
  /** The workspace the browser lists. */
  readonly cwd: string;
  /**
   * The header: `files · <cwd>` in accent, then the keys, dimmed. An open file's is
   * `<project> · <path>`, or `file · <path>` for one outside the project.
   */
  readonly title: string;
  /** The project `title` starts with, which leads to its files; "" when it starts with none. */
  readonly project: string;
  readonly hint: string;
  readonly status: "loading" | "ready" | "empty" | "error";
  /** The body line when there are no rows to show (loading, empty, error). */
  readonly message: string;
  /** The tree rows that fit, windowed around the selection. */
  readonly rows: ReadonlyArray<TuiFilesRow>;
  readonly viewer: TuiFileViewerState | null;
}

export interface FilesControllerOptions {
  readonly client: Pick<TuiClient, "listEntries" | "readFile"> &
    Partial<
      Pick<
        TuiClient,
        | "mcCall"
        | "getServerConfig"
        | "writeFile"
        | "localPathFor"
        | "searchFiles"
        | "readFileBase64"
      >
    >;
  /** The status row's message (saves, the editor that was opened). */
  readonly status?: (text: string, kind?: StatusKind) => void;
  /** The editor opened or closed: it has the keys while open. */
  readonly setEditing?: (editing: boolean) => void;
  /** The selected thread's workspace, or null without one. */
  readonly cwd: () => string | null;
  /** What that workspace's project is called (default: the folder's own name). */
  readonly project?: () => string | null;
  /** Whether the terminal draws images, how large its cells are, and how images are decoded. */
  readonly drawsImages?: boolean;
  readonly cellPixels?: () => CellPixels | null;
  readonly decodeImage?: ImageDecoder;
  /** Opens a picker over the browser. */
  readonly menu?: (request: PickRequest) => void;
  /** Where this device keeps the editor files open in (default: this run only). */
  readonly preferredEditor?: PreferredEditorStore;
  /** The name of the machine that workspace is on, when there is one to tell it by. */
  readonly machine?: () => string | null;
  /** Size of the pane the browser replaces. */
  readonly height: () => number;
  readonly width: () => number;
  readonly palette?: Palette;
  readonly setOpen: (open: boolean) => void;
  readonly publish: (state: TuiFilesState) => void;
  /** Attach the picked workspace image to the prompt. */
  readonly attach?: (path: string) => void;
  /** The prompt can take another attachment (offers "Attach image"). */
  readonly canAttach?: () => boolean;
  /** Put text on the system clipboard; false when the terminal cannot. */
  readonly copy?: (text: string) => boolean;
  /** The Mermaid diagrams the MC drew, shared with the other panes (default: its own). */
  readonly diagrams?: MermaidDiagrams;
  /** Code coloured by its language, shared with the other panes (default: its own). */
  readonly codeColours?: CodeColours;
}

export interface FilesController {
  /** Handles a `files.*` action; false when it is not one. */
  readonly dispatch: (action: string, payload: unknown) => boolean;
  readonly close: () => void;
  readonly isOpen: () => boolean;
  /**
   * The file whose edit is not on disk yet: a save failed or is still on its way,
   * or a refused write left the edit on screen.
   */
  readonly unsaved: () => string | null;
  /** The mode the open browser has the keys in. */
  readonly mode: () => "files" | "fileEdit";
  /** Republish after a resize. */
  readonly sync: () => void;
  /** The file in hand, relative to the folder shown: the one open, else the selected file row. */
  readonly target: () => string | null;
  readonly commands: () => ReadonlyArray<{
    readonly title: string;
    readonly action: string;
    readonly payload?: unknown;
  }>;
  readonly settled: () => Promise<void>;
}

const CLOSED: TuiFilesState = {
  open: false,
  attach: false,
  cwd: "",
  title: "",
  project: "",
  hint: "",
  status: "loading",
  message: "",
  rows: [],
  viewer: null,
};

function treeRows(cwd: string, entries: ReadonlyArray<ProjectEntry>) {
  // Folders come from the file paths; ignored entries (node_modules, build
  // output) are left out as the web's Files surface does.
  return buildFileTree(
    entries
      .filter((entry) => entry.kind === "file" && entry.ignored !== true)
      .map((entry) => ({ path: entry.path, additions: 0, deletions: 0 })),
    { posix: cwd.startsWith("/") },
  );
}

/** FilesView's tree row: marker and glyph, then the name clipped to `nameRoom`. */
function rowLine(row: FlatTreeRow, active: boolean, nameRoom: number, palette: Palette) {
  const marker = active ? "▸ " : "  ";
  const indent = "  ".repeat(row.depth);
  const bg = active ? { bg: palette.selectedBg } : {};
  const name = { fg: active ? palette.text : palette.dim, ...bg };
  if (row.kind === "dir") {
    return styled(
      chunk(`${marker}${indent}${row.collapsed ? "▸" : "▾"} `, {
        fg: active ? palette.accent : palette.dim,
        ...bg,
      }),
      chunk(clip(pathLine(`${row.name}/`), nameRoom), name),
    );
  }
  const typeColor = fileTypeColor(row.path);
  return styled(
    chunk(`${marker}${indent}${fileGlyph(row.path)} `, {
      fg: typeColor ? ansi(typeColor) : active ? palette.bg : palette.faint,
      ...bg,
    }),
    chunk(clip(pathLine(row.name), nameRoom), name),
  );
}

/**
 * `path` as an agent names it, the way the MC takes it: from the workspace when the file is in
 * there, so that it is the project's own, and whole when it is not, since the MC reads no `../`.
 * One under `~/` or on a Windows machine stays as it is.
 */
export function workspacePath(cwd: string, path: string): string {
  if (!cwd.startsWith("/") || /^(?:~\/|[A-Za-z]:)/.test(path)) return path;
  const whole = NodePath.posix.resolve(cwd, path);
  const inside = NodePath.posix.relative(cwd, whole);
  return inside === "" || /^\.\.(?:\/|$)/.test(inside) ? whole : inside;
}

/** Why a file the MC read only the start of cannot be edited (the desktop says the same). */
export const TRUNCATED_READ_ONLY = "Files larger than 1 MB open read-only.";

/** Why a file outside the project cannot be saved once the MC refused it (the desktop says the same). */
export const HOST_WRITE_REFUSED =
  "Saving a file outside the project needs terminal access, which this device was not paired with.";

/**
 * The MC refused a write by full path: this session was paired without
 * terminal:operate (apps/server-ex lib/hal_c2/rpc.ex required_scope/2). The
 * refusal's detail rides on the write error's `cause` (client-runtime's session).
 */
const hostWriteRefused = (error: unknown) => {
  type Detail = { readonly _tag?: unknown; readonly requiredScope?: unknown };
  const failure = error as {
    readonly detail?: Detail;
    readonly cause?: { readonly detail?: Detail };
  };
  const detail = failure?.cause?.detail ?? failure?.detail;
  return (
    detail?._tag === "EnvironmentScopeRequiredError" && detail.requiredScope === "terminal:operate"
  );
};

export function createFilesController(options: FilesControllerOptions): FilesController {
  const { client } = options;
  const palette = options.palette ?? THEME;
  const diagrams =
    options.diagrams ?? (client.mcCall ? createMermaidDiagrams({ mcCall: client.mcCall }) : null);
  const codeColours = options.codeColours ?? createCodeColours();
  let open = false;
  let attach = false;
  let cwd = "";
  let status: TuiFilesState["status"] = "loading";
  let tree: ReturnType<typeof buildFileTree> = [];
  let collapsed = new Set<string>();
  let selectedPath: string | null = null;
  let viewer: {
    path: string;
    status: TuiFileViewerState["status"];
    /** Why it could not be read. */
    problem?: string;
    lines: string[];
    top: number;
    /** Larger than the MC reads whole: `lines` are its first 1 MB. */
    truncated?: boolean;
    /** Shown as its text although it could be rendered. */
    source?: boolean;
    /** The rendering, laid out to `renderedWidth`. */
    rendered?: StyledText[] | undefined;
    renderedWidth?: number;
    edit?:
      | {
          text: string;
          seq: number;
          save: TuiFileViewerState["save"];
          /** Esc was pressed: the editor closes once the edit is written. */
          closing?: boolean;
        }
      | undefined;
    /** An edit a refused write left on screen: not on disk, it goes only when the user lets it. */
    kept?: boolean;
    /** A file sent in the thread, no file of the workspace: only read, by its name alone. */
    sent?: boolean;
    /** The file as an image, or why it is not drawn as one. */
    image?: ImagePreview;
    note?: string;
  } | null = null;
  let editSeq = 0;
  /**
   * The files being written, one write each at a time, with the text a save asked
   * for meanwhile: that follows, so an older write never lands after a newer one.
   */
  const writing = new Map<string, { next: string | null }>();
  /**
   * Workspaces whose MC refused a write by full path: their files outside the
   * project open read-only from then on. The client learns its scopes only so.
   * Keyed by workspace, as the controller knows a thread's workspace and not its
   * environment (the cluster client routes by path), so another project on the
   * same MC is refused once more before it turns read-only; the desktop keys it
   * by environment.
   */
  const hostWritesRefused = new Set<string>();
  /** Why the viewer's file cannot be edited here, or null. */
  const readOnly = (file: NonNullable<typeof viewer>) => {
    if (file.sent) return "A file sent in a message can't be edited here.";
    if (file.image || file.note !== undefined) return IMAGE_READ_ONLY;
    if (file.truncated) return TRUNCATED_READ_ONLY;
    return file.path.startsWith("/") && hostWritesRefused.has(cwd) ? HOST_WRITE_REFUSED : null;
  };
  /** The project's name in the open file's header. */
  const projectName = () => {
    if (!viewer || viewer.sent || outsideWorkspace(cwd, viewer.path)) return "";
    return clip(options.project?.() || NodePath.win32.basename(cwd), 24);
  };
  /** The open image, fitted to the pane. */
  const drawnImage = (rows: number) => {
    if (!viewer?.image) return null;
    const { source, imageWidth, imageHeight } = viewer.image;
    const cell = options.cellPixels?.() ?? FALLBACK_CELL_PIXELS;
    return {
      source,
      ...fitImageToCells({
        imageWidth,
        imageHeight,
        maxColumns: viewerWidth(),
        maxRows: rows,
        cellWidth: cell.width,
        cellHeight: cell.height,
      }),
    };
  };
  /** The inside of the viewer's frame. */
  const viewerWidth = () => Math.max(8, options.width() - 4);
  /** The lines the viewer shows: the rendering, or null for the file's text. */
  const renderedLines = (): StyledText[] | null => {
    if (!viewer || viewer.status !== "ready" || viewer.source || viewer.edit) return null;
    if (viewer.image || viewer.note !== undefined) return null;
    const kind = renderedFileKind(viewer.path);
    if (kind === null) return null;
    const width = viewerWidth();
    if (!viewer.rendered || viewer.renderedWidth !== width) {
      viewer.rendered = markdownBlockLines(
        renderedFileMarkdown(viewer.path, kind, viewer.lines.join("\n")),
        palette,
        width,
        undefined,
        diagrams ? { get: diagrams.get } : undefined,
        codeColours.lines,
      ).flatMap(({ text, code, rtl, table, diagram }) =>
        (code
          ? (reorderedRows(text, Infinity, false, diagram !== undefined) ?? [text.chunks])
          : visualRows(text, width, rtl ?? false, table !== undefined)
        ).map((chunks) => ({ chunks })),
      );
      viewer.renderedWidth = width;
    }
    return viewer.rendered;
  };
  /** Whether only one file was asked for (from a diff): leaving it closes the browser too. */
  let alone = false;
  // Answers to an earlier open (or file) are dropped.
  let generation = 0;
  // The same for the open file, so opening one never drops the listing under it.
  let viewGeneration = 0;
  const inFlight = new Set<Promise<unknown>>();
  const track = (promise: Promise<unknown>) => {
    inFlight.add(promise);
    void promise.finally(() => inFlight.delete(promise));
  };

  const bodyRows = () => Math.max(1, options.height() - FILES_CHROME_ROWS);
  const flat = () => flattenFileTree(tree, collapsed);
  const selectedIndex = (rows: ReadonlyArray<FlatTreeRow>) =>
    Math.max(
      0,
      rows.findIndex((row) => row.path === selectedPath),
    );

  const publish = () => {
    if (!open) {
      options.publish(CLOSED);
      return;
    }
    const all = flat();
    const index = selectedIndex(all);
    const height = bodyRows();
    const start = Math.min(
      Math.max(0, index - Math.floor(height / 2)),
      Math.max(0, all.length - height),
    );
    const nameRoom = Math.max(8, options.width() - 18);
    const rows = all.slice(start, start + height).map((row, offset) => {
      const line = rowLine(row, start + offset === index, nameRoom, palette);
      return {
        kind: row.kind,
        path: row.path,
        text: plainText(line),
        line,
        selected: start + offset === index,
      };
    });
    const message =
      status === "loading"
        ? "loading…"
        : status === "error"
          ? "failed to list files"
          : status === "empty"
            ? "no files"
            : "";
    const rendering = renderedLines();
    const renderable = viewer !== null && renderedFileKind(viewer.path) !== null;
    const project = projectName();
    options.publish({
      open,
      attach,
      cwd,
      title: viewer
        ? `${project || (viewer.sent ? "attachment" : "file")} · ${clip(pathLine(viewer.path), 40)}`
        : `files · ${clip(cwd, 40)}`,
      project,
      hint: viewer?.edit
        ? `  ·  ${viewer.edit.save === "error" ? "not saved" : viewer.edit.save === "pending" ? "saving…" : "saved"} · Esc done`
        : viewer
          ? // `i` (edit), `o` (the environment's editor) and `c` (copy) are in the palette and the key reference.
            `  ·  PgUp/PgDn scroll · ${renderable ? `s ${rendering ? "source" : "rendered"} · ` : ""}Esc back`
          : attach
            ? "  ·  ↑/↓ select · Enter attach · Esc close"
            : "  ·  ↑/↓ select · Enter open/expand · Esc close",
      status,
      message,
      rows,
      viewer: viewer && {
        path: viewer.path,
        status: viewer.status,
        message:
          viewer.status === "loading"
            ? "loading…"
            : viewer.status === "error"
              ? `failed to read file: ${viewer.problem}`
              : viewer.note !== undefined
                ? viewer.note
                : viewer.lines.length === 1 && viewer.lines[0] === ""
                  ? "(empty file)"
                  : "",
        filetype: filetypeForPath(viewer.path) ?? "",
        text: viewer.lines.slice(viewer.top, viewer.top + height).join("\n"),
        top: viewer.top,
        lineCount: rendering ? rendering.length : viewer.lines.length,
        renderable,
        rendered: rendering ? rendering.slice(viewer.top, viewer.top + height) : null,
        editing: viewer.edit !== undefined,
        editText: viewer.edit?.text ?? "",
        editSeq: viewer.edit?.seq ?? 0,
        save: viewer.edit?.save ?? "saved",
        readOnly: readOnly(viewer),
        image: drawnImage(height),
      },
    });
  };

  /**
   * Open the browser, or with `onlyFile` just its viewer: the workspace is not listed then.
   * Not over an edit, which would be gone.
   */
  const openBrowser = (forAttach = false, onlyFile = false, workspace = options.cwd()) => {
    if (workspace === null || holdsEdit()) return;
    const token = ++generation;
    open = true;
    alone = onlyFile;
    attach = forAttach;
    cwd = workspace;
    status = onlyFile ? "ready" : "loading";
    tree = [];
    collapsed = new Set();
    selectedPath = null;
    viewer = null;
    options.setOpen(true);
    publish();
    loadEditors(token, workspace);
    if (onlyFile) return;
    track(
      client.listEntries(workspace).then(
        (entries) => {
          if (token !== generation) return;
          tree = treeRows(workspace, entries);
          // Folders start collapsed: the workspace root first.
          collapsed = new Set(collectDirPaths(tree));
          status = tree.length === 0 ? "empty" : "ready";
          selectedPath = flat()[0]?.path ?? null;
          publish();
        },
        () => {
          if (token !== generation) return;
          status = "error";
          publish();
        },
      ),
    );
  };

  const close = () => {
    if (!open) return;
    generation += 1;
    viewGeneration += 1;
    open = false;
    attach = false;
    if (viewer?.edit) save();
    viewer = null;
    options.setOpen(false);
    publish();
  };

  /** Why a file that is not there cannot be read: where it was looked for. */
  const missing = (path: string) => missingFile(cwd, path, options.machine?.() ?? null);

  /**
   * Open `path` in the viewer, on `line` (1-based) when given: as its text, that line on top.
   * With `linked`, the path is as an agent's link has it: when no file is there, the one
   * whose path ends in it opens (`linkedFile.ts`).
   */
  const openFile = (path: string, line?: number, linked = false) => {
    const token = ++viewGeneration;
    viewer = {
      path,
      status: "loading",
      lines: [],
      top: 0,
      ...(line ? { source: true } : {}),
    };
    publish();
    const { readFileBase64 } = client;
    if (!readFileBase64 || !isImageFile(path)) return readText(token, path, line, linked);
    track(
      readFileImage({
        client: { readFileBase64 },
        draws: options.drawsImages === true,
        decode: options.decodeImage,
        cwd,
        path,
      })
        .catch(() => null)
        .then((image) => {
          if (token !== viewGeneration || !viewer) return;
          if (image === null) return readText(token, path, line, linked);
          viewer = {
            ...viewer,
            status: "ready",
            ...("note" in image ? { note: image.note } : { image: image.preview }),
          };
          publish();
        }),
    );
  };

  const readText = (token: number, path: string, line: number | undefined, linked: boolean) => {
    track(
      client.readFile(cwd, path).then(
        (file) => {
          if (token !== viewGeneration || !viewer) return;
          if (file === null) {
            if (linked) return openLinked(path, line);
            viewer = { ...viewer, status: "error", problem: missing(path) };
          } else {
            const lines = file.contents.split("\n");
            const top = line ? Math.min(Math.max(0, line - 1), Math.max(0, lines.length - 1)) : 0;
            // The MC knows where `~/` is, which may be in the workspace.
            const at = workspacePath(cwd, file.path ?? path);
            if (selectedPath === path) selectedPath = at;
            viewer = {
              ...viewer,
              path: at,
              status: "ready",
              lines,
              top,
              truncated: file.truncated,
            };
          }
          publish();
        },
        (error: unknown) => {
          if (token !== viewGeneration || !viewer) return;
          viewer = { ...viewer, status: "error", problem: unreadableFile(cwd, path, error) };
          publish();
        },
      ),
    );
  };

  /** The link to `path` misses: open the one file it can mean, else say where it was looked for. */
  const openLinked = (path: string, line?: number) => {
    const token = viewGeneration;
    track(
      findLinkedFile(client, cwd, path).then(
        (found) => {
          if (token !== viewGeneration || !viewer) return;
          if (found.kind === "one") {
            if (selectedPath === path) selectedPath = found.path;
            return openFile(found.path, line);
          }
          const several = found.kind === "many" ? ` Several files here end in ${path}.` : "";
          viewer = { ...viewer, status: "error", problem: missing(path) + several };
          publish();
        },
        () => {
          if (token !== viewGeneration || !viewer) return;
          viewer = { ...viewer, status: "error", problem: missing(path) };
          publish();
        },
      ),
    );
  };

  /** Whether the open file holds an edit that leaving it would drop, which the user is told. */
  const holdsEdit = () => {
    if (!viewer?.edit && !viewer?.kept) return false;
    options.status?.(`Close ${viewer.path} first: it has your edit.`, "warning");
    return true;
  };

  /** Where a link in the document at `path` leads. */
  const linkTarget = (path: string, link: FileLink) =>
    workspacePath(cwd, linkFromDocument(cwd, path, link.path));

  const openLink = (path: string, line: number | null) => {
    if (holdsEdit()) return;
    selectedPath = path;
    openFile(path, line ?? undefined, true);
  };

  /** Open the file linked at `column` of the open document's drawn row `row`. */
  const followLink = (row: number, column: number) => {
    if (!viewer || viewer.sent) return;
    const chunks = renderedLines()?.[viewer.top + row]?.chunks;
    const link = chunks ? fileAt(chunks, 0, column) : null;
    if (link) openLink(linkTarget(viewer.path, link), link.line);
  };

  /** Pick one of the files the open document links to, in its order, and open that. */
  const chooseLink = () => {
    const lines = renderedLines();
    if (!viewer || viewer.sent || !lines) return;
    const links = new Map<string, { path: string; line: number | null }>();
    for (const part of lines.flatMap((line) => line.chunks)) {
      const link = chipFile(part);
      if (!link) continue;
      const path = linkTarget(viewer.path, link);
      links.set(link.line === null ? path : `${path}:${link.line}`, { path, line: link.line });
    }
    if (links.size === 0) {
      options.status?.("This file links to no other file.", "warning");
      return;
    }
    const token = viewGeneration;
    options.menu?.({
      title: "open a linked file",
      options: [...links.keys()].map((value) => ({ value, label: pathLine(value) })),
      searchable: true,
      verbs: { enter: "open", escape: "cancel" },
      returnMode: "files",
      onChoose: (value) => {
        const link = links.get(value);
        // The links are those of the document they were listed from.
        if (link && token === viewGeneration) openLink(link.path, link.line);
      },
    });
  };

  const scrollViewer = (delta: number) => {
    if (!viewer) return;
    const maxTop = Math.max(0, (renderedLines() ?? viewer.lines).length - bodyRows());
    viewer = { ...viewer, top: Math.min(maxTop, Math.max(0, viewer.top + delta)) };
    publish();
  };

  const move = (delta: number) => {
    if (viewer) return scrollViewer(delta);
    const rows = flat();
    if (rows.length === 0) return;
    const index = Math.min(rows.length - 1, Math.max(0, selectedIndex(rows) + delta));
    selectedPath = rows[index]!.path;
    publish();
  };

  const toggleDir = (path: string) => {
    collapsed = new Set(collapsed);
    if (collapsed.has(path)) collapsed.delete(path);
    else collapsed.add(path);
  };

  const activate = () => {
    if (viewer) return;
    const row = flat()[selectedIndex(flat())];
    if (!row) return;
    if (row.kind === "dir") {
      toggleDir(row.path);
      publish();
    } else if (attach) {
      options.attach?.(row.path);
      close();
    } else openFile(row.path);
  };

  /** Left / Backspace: leave the folder the selection is in (the tree's ".."). */
  const up = () => {
    if (viewer) return back();
    const rows = flat();
    const index = selectedIndex(rows);
    const row = rows[index];
    if (!row) return;
    if (row.kind === "dir" && !row.collapsed) {
      toggleDir(row.path);
      publish();
      return;
    }
    // The nearest row above at a shallower depth is the containing folder.
    for (let i = index - 1; i >= 0; i -= 1) {
      const candidate = rows[i]!;
      if (candidate.kind === "dir" && candidate.depth < row.depth) {
        collapsed = new Set(collapsed).add(candidate.path);
        selectedPath = candidate.path;
        publish();
        return;
      }
    }
  };

  const errorText = (error: unknown) => (error instanceof Error ? error.message : String(error));

  /** Write the edit, after any write of the file still under way. */
  const save = () => {
    const edit = viewer?.edit;
    if (!viewer || !edit || edit.save === "saved") return;
    const pending = writing.get(viewer.path);
    if (pending) pending.next = edit.text;
    else write(viewer.path, cwd, edit.text);
  };

  /** The answer to a write marks the edit saved only when it is the last one and the edit is what it wrote. */
  const write = (path: string, workspace: string, text: string) => {
    const pending: { next: string | null } = { next: null };
    writing.set(path, pending);
    const call = client.writeFile
      ? client.writeFile(workspace, path, text)
      : Promise.reject(new Error("This server cannot write files."));
    // A save asked for while this one was under way writes its text now, whatever became of this.
    const followed = () => {
      writing.delete(path);
      if (pending.next === null || pending.next === text) return false;
      write(path, workspace, pending.next);
      return true;
    };
    track(
      call.then(
        () => {
          const more = followed();
          if (viewer?.path !== path || !viewer.edit) return;
          // What was written is the file now, whether or not more was typed since.
          viewer.lines = text.split("\n");
          viewer.rendered = undefined;
          if (!more && viewer.edit.text === text) {
            viewer.edit.save = "saved";
            options.status?.(`Saved ${path}.`, "success");
            if (viewer.edit.closing) closeEditor();
          }
          publish();
        },
        (error: unknown) => {
          if (followed()) return;
          if (path.startsWith("/") && hostWriteRefused(error)) {
            hostWritesRefused.add(workspace);
            options.status?.(`Could not save ${path}: ${HOST_WRITE_REFUSED}`, "error");
            if (viewer?.path !== path || !viewer.edit) return;
            // The edit stays on screen, unsaved, and the file is read-only now.
            viewer.lines = viewer.edit.text.split("\n");
            viewer.rendered = undefined;
            viewer.edit = undefined;
            viewer.kept = true;
            options.setEditing?.(false);
            publish();
            return;
          }
          if (viewer?.path !== path || !viewer.edit) return;
          viewer.edit.save = "error";
          viewer.edit.closing = false;
          options.status?.(`Could not save ${path}: ${errorText(error)}`, "error");
          publish();
        },
      ),
    );
  };

  const startEdit = () => {
    if (!viewer || viewer.status !== "ready" || viewer.edit) return;
    const why = readOnly(viewer);
    if (why !== null) {
      options.status?.(why, "warning");
      return;
    }
    viewer.edit = { text: viewer.lines.join("\n"), seq: ++editSeq, save: "saved" };
    options.setEditing?.(true);
    publish();
  };

  const closeEditor = () => {
    if (!viewer?.edit) return;
    viewer.lines = viewer.edit.text.split("\n");
    viewer.rendered = undefined;
    viewer.edit = undefined;
    options.setEditing?.(false);
    publish();
  };

  /**
   * Esc in the editor: what is not saved yet is written first, and the editor
   * closes once it is. A write that fails keeps it open with the edit in it.
   */
  const finishEdit = () => {
    const edit = viewer?.edit;
    if (!edit) return;
    if (edit.save === "saved") {
      closeEditor();
      return;
    }
    edit.closing = true;
    save();
    publish();
  };

  /** The editors the MC that starts one for the workspace can launch, by `EDITORS` id and label. */
  let editors: ReadonlyArray<{ readonly id: string; readonly label: string }> = [];
  const loadEditors = (token: number, workspace: string) => {
    const { getServerConfig, localPathFor } = client;
    if (!getServerConfig) return;
    const where: Promise<LocalPath | null> = localPathFor
      ? localPathFor(workspace)
      : Promise.resolve(null);
    track(
      where
        .then((local) => {
          // A cluster member on this machine offers its own (localPathFor).
          const member = local !== null && "path" in local && local.environmentId !== undefined;
          return member ? getServerConfig(workspace) : getServerConfig();
        })
        .then(
          (config) => {
            if (token !== generation) return;
            editors = (config.availableEditors ?? []).flatMap((id) => {
              const known = EDITORS.find((editor) => editor.id === id);
              return known && known.id !== "file-manager" ? [{ id, label: known.label }] : [];
            });
          },
          () => {},
        ),
    );
  };

  const preferredEditor = options.preferredEditor ?? memoryPreferredEditor();
  /** The environment's editor `id`, else the one the user prefers, else its first. */
  const editorFor = (id?: string) =>
    editors.find((candidate) => candidate.id === id) ??
    editors.find((candidate) => candidate.id === preferredEditor.load()) ??
    editors[0];

  /** Pick the editor files open in from now on; nothing opens. */
  const chooseEditor = () => {
    if (editors.length === 0) return;
    options.menu?.({
      title: "preferred editor",
      options: editors.map(({ id, label }) => ({ value: id, label })),
      index: Math.max(0, editors.indexOf(editorFor()!)),
      returnMode: "files",
      onChoose: (id) => {
        preferredEditor.save(id);
        const label = EDITORS.find((editor) => editor.id === id)?.label ?? id;
        options.status?.(`Files open in ${label} from now on.`, "success");
      },
    });
  };

  const openInEditor = (editorId: string | undefined) => {
    if (!viewer) return;
    if (viewer.sent) return options.status?.(readOnly(viewer)!, "warning");
    const editor = editorFor(editorId);
    if (!editor || !client.mcCall) {
      options.status?.("The environment has no editor to open files in.", "error");
      return;
    }
    const { path } = viewer;
    const mcCall = client.mcCall;
    const failed = (error: unknown) =>
      options.status?.(`Could not open ${path} in ${editor.label}: ${errorText(error)}`, "error");
    // Never on the machine the files are on unless the user sits at it.
    const local: Promise<LocalPath> = client.localPathFor
      ? client.localPathFor(cwd)
      : Promise.resolve({ problem: FILES_ELSEWHERE });
    track(
      local.then((root) => {
        if (!("path" in root)) {
          options.status?.(root.problem, "error");
          return;
        }
        return mcCall(
          "shell.openInEditor",
          { cwd: localFile(root.path, path), editor: editor.id },
          root.environmentId,
        ).then(() => options.status?.(`Opened ${path} in ${editor.label}.`, "success"), failed);
      }, failed),
    );
  };

  /**
   * `path` where this machine sees the workspace at `local`. One the agent left
   * outside the workspace is opened by its full path, which sits under the same
   * folder as the workspace does.
   */
  const localFile = (local: string, path: string) => {
    if (!path.startsWith("/")) return `${local}/${path}`;
    const above = local.endsWith(cwd) ? local.slice(0, local.length - cwd.length) : "";
    return `${above}${path}`;
  };

  /** The viewer's file, as it was read, on the clipboard: only its start when it is over 1 MB. */
  const copyContents = () => {
    if (!viewer || viewer.status !== "ready" || viewer.image || viewer.note !== undefined) return;
    const text = viewer.edit ? viewer.edit.text : viewer.lines.join("\n");
    if (options.copy?.(text)) {
      if (viewer.truncated) {
        options.status?.(`File contents copied: only the first 1 MB of ${viewer.path}.`, "warning");
      } else options.status?.("File contents copied.", "success");
    } else options.status?.("Clipboard not supported by this terminal.", "warning");
  };

  const back = () => {
    if (viewer && !alone) {
      viewGeneration += 1;
      viewer = null;
      publish();
    } else close();
  };

  const field = (payload: unknown, key: string) =>
    typeof payload === "object" && payload !== null
      ? (payload as Record<string, unknown>)[key]
      : undefined;

  options.publish(CLOSED);

  // A diagram the MC answered for is drawn in the open rendering.
  const redraw = () => {
    if (!viewer?.rendered) return;
    viewer.rendered = undefined;
    publish();
  };
  diagrams?.listen(redraw);
  codeColours.listen(redraw);

  return {
    dispatch: (action, payload) => {
      switch (action) {
        case "files.open":
          openBrowser(field(payload, "attach") === true);
          return true;
        case "files.attach":
          openBrowser(true);
          return true;
        case "files.refresh":
          // List the workspace again (a file was added since the browser opened).
          if (open && !viewer) openBrowser(attach);
          return true;
        case "files.close":
          close();
          return true;
        case "files.move": {
          const delta = field(payload, "delta");
          if (open && typeof delta === "number") move(delta);
          return true;
        }
        case "files.page": {
          const delta = field(payload, "delta");
          if (open && typeof delta === "number") move(delta * Math.max(1, bodyRows() - 1));
          return true;
        }
        case "files.activate":
          if (open) activate();
          return true;
        case "files.up":
          if (open) up();
          return true;
        case "files.back":
          if (open) back();
          return true;
        case "files.view": {
          // A file named from elsewhere (a search match): the browser opens on it, unless the
          // file is asked for `alone`.
          const path = field(payload, "path");
          const line = field(payload, "line");
          if (typeof path !== "string" || holdsEdit()) return true;
          const only = field(payload, "alone") === true && (alone || !open);
          if (!open || (alone && !only)) openBrowser(false, only);
          if (!open) return false;
          selectedPath = workspacePath(cwd, path);
          openFile(
            selectedPath,
            typeof line === "number" ? line : undefined,
            field(payload, "linked") === true,
          );
          return true;
        }
        case "files.document": {
          // A file sent in the thread, fetched already: its text, or why there is none to show.
          const [name, text, note] = ["name", "text", "note"].map((key) => field(payload, key));
          if (typeof name !== "string" || holdsEdit()) return true;
          openBrowser(false, true, options.cwd() ?? "");
          viewGeneration += 1;
          viewer = {
            path: name,
            sent: true,
            status: "ready",
            lines: typeof text === "string" ? text.split("\n") : [""],
            top: 0,
            truncated: field(payload, "truncated") === true,
            ...(typeof note === "string" && { note }),
          };
          publish();
          return true;
        }
        case "files.project":
          // The project in the open file's path leads to its files.
          if (!open || !viewer || holdsEdit()) return true;
          if (alone) openBrowser();
          else back();
          return true;
        case "files.follow": {
          const row = field(payload, "row");
          const column = field(payload, "column");
          if (open && typeof row === "number" && typeof column === "number")
            followLink(row, column);
          return true;
        }
        case "files.links":
          if (open) chooseLink();
          return true;
        case "files.editor.choose":
          if (open) chooseEditor();
          return true;
        case "files.viewer.toggleSource":
          if (!viewer || viewer.edit || renderedFileKind(viewer.path) === null) return true;
          viewer = { ...viewer, source: !viewer.source, top: 0 };
          publish();
          return true;
        case "files.viewer.copy":
          if (open) copyContents();
          return true;
        case "files.editor.open":
          if (open) startEdit();
          return true;
        case "files.editor.set": {
          const text = field(payload, "text");
          if (!viewer?.edit || typeof text !== "string" || text === viewer.edit.text) return true;
          viewer.edit.text = text;
          viewer.edit.save = "pending";
          // Typing again after Esc keeps the editor open.
          viewer.edit.closing = false;
          publish();
          return true;
        }
        case "files.editor.save":
          save();
          return true;
        case "files.editor.done":
          finishEdit();
          return true;
        case "files.openInEditor": {
          const editor = field(payload, "editor");
          if (open) openInEditor(typeof editor === "string" ? editor : undefined);
          return true;
        }
        case "files.select": {
          // A click: select the row, or open it when it is already selected.
          const path = field(payload, "path");
          if (!open || viewer || typeof path !== "string") return true;
          if (selectedPath === path) activate();
          else {
            selectedPath = path;
            publish();
          }
          return true;
        }
        default:
          return false;
      }
    },
    close,
    isOpen: () => open,
    unsaved: () =>
      open &&
      viewer &&
      (viewer.kept || (viewer.edit && viewer.edit.save !== "saved") || writing.has(viewer.path))
        ? viewer.path
        : null,
    mode: () => (viewer?.edit ? "fileEdit" : "files"),
    sync: () => {
      if (open) publish();
    },
    target: () => {
      if (!open) return null;
      if (viewer) return viewer.sent ? null : viewer.path;
      return flat().find((row) => row.path === selectedPath)?.kind === "file" ? selectedPath : null;
    },
    commands: () =>
      options.cwd() === null
        ? []
        : [
            { title: "Browse files", action: "files.open" },
            ...(options.canAttach?.() ? [{ title: "Attach image", action: "files.attach" }] : []),
            ...(open && editors.length > 1 && options.menu
              ? [{ title: "Choose preferred editor", action: "files.editor.choose" }]
              : []),
            ...(viewer && !viewer.edit
              ? [
                  // Also from a file outside the project, whose header names none.
                  { title: "Show the project's files", action: "files.project" },
                  ...(options.menu && !viewer.sent && renderedLines() !== null
                    ? [{ title: "Open a link in this file…", action: "files.links" }]
                    : []),
                  ...(renderedFileKind(viewer.path) === null
                    ? []
                    : [
                        {
                          title: viewer.source ? "Show file rendered" : "Show file source",
                          action: "files.viewer.toggleSource",
                        },
                      ]),
                  ...(readOnly(viewer) !== null
                    ? []
                    : [{ title: "Edit file here", action: "files.editor.open" }]),
                  ...(viewer.status === "ready" && !viewer.image && viewer.note === undefined
                    ? [{ title: "Copy file contents", action: "files.viewer.copy" }]
                    : []),
                  ...(viewer.sent ? [] : editors).map((editor) => ({
                    title: `Open file in ${editor.label}`,
                    action: "files.openInEditor",
                    payload: { editor: editor.id },
                  })),
                ]
              : []),
          ],
    settled: async () => {
      while (inFlight.size > 0) await Promise.all([...inFlight]);
      await diagrams?.settled();
      await codeColours.settled();
    },
  };
}

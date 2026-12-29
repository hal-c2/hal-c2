import type { OrchestrationThread, VcsStatusResult } from "@hal-c2/contracts";
import type { ShellSettingsState } from "@hal-c2/contracts/shell";

import { composerControls, interactionModeLabel, runtimeModeLabel } from "../controls.ts";
import { printable } from "../controlCharacters.ts";
import { clip } from "../format.ts";
import { unchangedTreeText } from "../gitActions.logic.ts";
import {
  KEYBINDING_GROUPS,
  DEFAULT_KEY_NAMES,
  type KeyNameOf,
  type KeyBinding,
  type KeyBindingGroup,
} from "../keymap.ts";
import { loadBalancingSummary } from "../loadBalancing.ts";
import { THEME } from "../theme.ts";
import { LOCAL_ONLY_HINT, otherVersions, type TuiClusterState } from "./clusterState.ts";
import type { TuiLoadBalancingState } from "./loadBalancingState.ts";
import { wrapWords } from "./settingsSections.ts";
import { chunk, styled, type StyledText } from "./styledText.ts";
import { sigil } from "../linkNames.ts";

/** One labelled line of the overview; `keys` rows name a key chord. */
export interface TuiSettingsRow {
  readonly label: string;
  readonly value: string;
  readonly keys: boolean;
  /** The row as SettingsView draws it: the label padded to 16, the value clipped to the pane. */
  readonly line: StyledText;
}

export interface TuiSettingsGroup {
  readonly title: string;
  readonly rows: ReadonlyArray<TuiSettingsRow>;
}

/**
 * Published under `settings`: the contract's navigation model plus the
 * terminal's overview (the selected thread's provider and git state, this
 * machine's cluster and how it balances new threads, then the keybinding
 * reference by context). The cluster changes through palette commands and load
 * balancing on its own page; other editing stays in the desktop app.
 */
export interface TuiSettingsState extends ShellSettingsState {
  readonly groups: ReadonlyArray<TuiSettingsGroup>;
}

const SECTIONS = [
  { to: "providers", label: "Providers" },
  { to: "source-control", label: "Source control" },
  { to: "keybindings", label: "Keybindings" },
];

// SettingsView's key column.
const KEY_COLUMN = 16;

/** Columns a value has: the pane less its border, padding, scroll bar, and the indented label. */
const valueColumns = (width: number): number => Math.max(8, width - KEY_COLUMN - 7);

const row = (label: string, value: string, width: number): TuiSettingsRow => ({
  label,
  value,
  keys: false,
  line: styled(
    chunk(`  ${label.padEnd(KEY_COLUMN)}`, { fg: THEME.dim }),
    chunk(clip(value, valueColumns(width)), { fg: THEME.text }),
  ),
});

/** The keys in their column; longer ones run past it and stay a space off the text. */
const keyCell = (keys: string) => (keys.length < KEY_COLUMN ? keys.padEnd(KEY_COLUMN) : `${keys} `);

/** A shortcut and what it does: on one row, or `inFull` on as many as the text needs. */
const keyRows = (
  { keys, description }: KeyBinding,
  inFull: boolean,
  width: number,
): TuiSettingsRow[] => {
  const cell = keyCell(keys);
  const size = valueColumns(width + KEY_COLUMN - cell.length);
  return (inFull ? wrapWords(description, size) : [clip(description, size)]).map((value, line) => ({
    label: line === 0 ? keys : "",
    value,
    keys: true,
    line: styled(
      chunk(`  ${line === 0 ? cell : " ".repeat(cell.length)}`, { fg: THEME.accent }),
      chunk(value, { fg: THEME.text }),
    ),
  }));
};

/** A value too long to clip (an invite link), broken over as many rows as it needs. */
const wrappedRows = (label: string, value: string, width: number): TuiSettingsRow[] => {
  const size = valueColumns(width);
  const rows: TuiSettingsRow[] = [];
  for (let at = 0; at < value.length; at += size) {
    rows.push(row(at === 0 ? label : "", value.slice(at, at + size), width));
  }
  return rows;
};

function clusterRows(cluster: TuiClusterState, width: number, palette: string): TuiSettingsRow[] {
  const status = cluster.status;
  const rows: TuiSettingsRow[] = [];
  if (cluster.error !== null) rows.push(row("status", cluster.error, width));
  else if (status === null) rows.push(row("status", "reading…", width));
  else if (!status.clustered) rows.push(row("status", status.reason, width));
  else {
    const others = otherVersions(status);
    // The labels and versions are what other machines say of themselves.
    const own =
      others.length > 0 && status.version ? `${status.label}, on ${status.version}` : status.label;
    rows.push(row("this machine", printable(own), width));
    for (const member of status.members) {
      const state = member.off ? "switched off" : member.connected ? "connected" : "offline";
      const other = member.version && member.version !== status.version;
      const value = other ? `${state}, on ${member.version}` : state;
      rows.push(row(printable(member.label), printable(value), width));
    }
    if (others.length > 0) {
      const them = others.length === 1 ? printable(others[0]!.label) : `${others.length} machines`;
      const say = `${them} and this machine run different HAL-C2 versions. Update from the palette${palette}: Send this version to the other machines.`;
      wrapWords(say, valueColumns(width)).forEach((text, line) =>
        rows.push(row(line === 0 ? "versions" : "", text, width)),
      );
    }
    if (status.members.length === 0) {
      rows.push(row("members", `none yet: invite a machine from the palette${palette}`, width));
    }
  }
  const invite = cluster.invite;
  if (invite) {
    rows.push(...wrappedRows("invite", invite.link, width));
    rows.push(row("expires", invite.expiresAt, width));
    if (invite.localOnly) rows.push(...wrappedRows("", LOCAL_ONLY_HINT, width));
  }
  return rows;
}

/** Whether new threads are balanced, and which machines are not at Normal. */
function loadBalancingRows(
  balancing: TuiLoadBalancingState,
  width: number,
  key: string | null,
): TuiSettingsRow[] {
  const { settings } = balancing;
  if (settings === null) return [row("balance load", balancing.error ?? "reading…", width)];
  const summary = loadBalancingSummary(settings, balancing.machines);
  // A lone letter is typed as it is: "B" would read as Shift+B.
  const typed = key?.length === 1 ? key.toLowerCase() : key;
  return [
    row("balance load", settings.enabled ? "On" : summary, width),
    ...(settings.enabled && summary !== ""
      ? wrapWords(summary, valueColumns(width)).map((text, line) =>
          row(line === 0 ? "preferences" : "", text, width),
        )
      : []),
    row(
      key === null ? "in the palette" : `press ${typed}`,
      "turn it on or off, set preferences",
      width,
    ),
  ];
}

/** A group another controller adds to the overview: its title and labelled values. */
export interface TuiSettingsExtraGroup {
  readonly title: string;
  readonly rows: ReadonlyArray<readonly [label: string, value: string]>;
}

export function buildTuiSettingsState(input: {
  readonly active: boolean;
  readonly detail: OrchestrationThread | null;
  readonly vcsStatus: VcsStatusResult | null;
  readonly cluster: TuiClusterState;
  /** Null while this machine is alone: one machine has nothing to balance against. */
  readonly loadBalancing: TuiLoadBalancingState | null;
  /** The pane's width (the conversation column); values clip to it. */
  readonly width: number;
  /** Groups other areas list after the cluster: label and value per row, wrapped to the pane. */
  readonly extra?: ReadonlyArray<TuiSettingsExtraGroup>;
  /** The keys as they are bound now, and the reference as it reads with them. */
  readonly keyName?: KeyNameOf;
  readonly keyGroups?: ReadonlyArray<KeyBindingGroup>;
}): TuiSettingsState {
  const width = input.width;
  const keyName = input.keyName ?? DEFAULT_KEY_NAMES;
  const paletteKey = keyName("palette.open");
  const palette = paletteKey === null ? "" : ` (${paletteKey})`;
  const controls = composerControls(input.detail);
  const status = input.vcsStatus;
  const pr = status?.pr ?? null;
  return {
    active: input.active,
    sections: SECTIONS,
    activeSection: input.active ? "providers" : null,
    searchQuery: "",
    searchResults: [],
    groups: [
      {
        title: "Providers",
        rows: [
          row("model", controls.model ?? "—", width),
          row("reasoning", controls.reasoning ?? "—", width),
          row("mode", interactionModeLabel(controls.interactionMode), width),
          row("runtime access", runtimeModeLabel(controls.runtimeMode), width),
        ],
      },
      {
        title: "Source control",
        rows: [
          row("branch", status?.refName ?? "—", width),
          row("pull request", pr ? `${sigil(pr.url)}${pr.number} ${pr.state}` : "—", width),
          row(
            "working tree",
            !status
              ? "—"
              : status.hasWorkingTreeChanges
                ? "uncommitted changes"
                : unchangedTreeText(status, "clean"),
            width,
          ),
        ],
      },
      { title: "Cluster", rows: clusterRows(input.cluster, width, palette) },
      ...(input.loadBalancing
        ? [
            {
              title: "Load balancing",
              rows: loadBalancingRows(
                input.loadBalancing,
                width,
                keyName("settings.loadBalancing", "settings"),
              ),
            },
          ]
        : []),
      {
        title: "Agent sessions",
        rows: [row("press i", "import Claude Code and Codex conversations", width)],
      },
      ...(input.extra ?? []).map((group) => ({
        title: group.title,
        rows: group.rows.flatMap(([label, value]) => wrappedRows(label, value || "—", width)),
      })),
      ...(input.keyGroups ?? KEYBINDING_GROUPS).map((group) => ({
        title: group.title,
        rows: group.bindings.flatMap((binding) => keyRows(binding, group.inFull ?? false, width)),
      })),
    ],
  };
}

// Which machines share a plugin page's tab: the ones that served the same page. Which tab is
// which from one time to the next is told by what was served too, so a tab stays the same one
// (and the page built for it, and the selection) while its machines come and go.
import type { PluginEntry, PluginPage } from "@hal-c2/contracts";

import { digestOf, type Served } from "./pluginSources.ts";
import type { Machine } from "./sections/shared.ts";

/** A page one machine's plugin adds, and what the machine served for it so far. */
export interface PageRow {
  readonly machine: Machine;
  readonly plugin: PluginEntry;
  readonly page: PluginPage;
  readonly served: Served | null;
}

export interface PageTab {
  /** `<plugin>/<page>@<version>`, with a number after it when that is another tab's. */
  readonly key: string;
  readonly plugin: PluginEntry;
  readonly page: PluginPage;
  readonly machines: ReadonlyArray<Machine>;
  readonly title: string;
  /** What its machines served; null while that is on its way. */
  readonly served: Served | null;
}

type Page = Pick<PageRow, "plugin" | "page">;

const pageOf = ({ plugin, page }: Page) => JSON.stringify([plugin.id, page.id]);
const versionOf = ({ plugin, page }: Page) =>
  JSON.stringify([plugin.id, page.id, plugin.version ?? ""]);

/**
 * The tabs of `rows`, in their order. `before` are the tabs there were and `selected` the key
 * of the one shown.
 *
 * Machines share a tab when they report the same version and served the same bytes. One whose
 * page could not be fetched has its own. Those whose page is on its way share one tab, which
 * the first page to come takes over; while there is a page to show for the version they have
 * none, so that machines with the same page are never two tabs first. Only a machine that had
 * a tab to itself beside others keeps it meanwhile.
 */
export function groupPages(
  rows: ReadonlyArray<PageRow>,
  before: ReadonlyArray<PageTab>,
  selected: string,
): PageTab[] {
  const shown = new Set(rows.filter((row) => digestOf(row.served) !== null).map(versionOf));
  const hadItsOwn = (row: PageRow) => {
    const siblings = before.filter((tab) => pageOf(tab) === pageOf(row));
    return (
      siblings.length > 1 &&
      siblings.some(
        (tab) =>
          tab.machines.length === 1 &&
          tab.machines[0]!.id === row.machine.id &&
          (versionOf(tab) === versionOf(row) || tab.key === selected),
      )
    );
  };
  const groups = new Map<string, PageRow[]>();
  for (const row of rows) {
    const digest = digestOf(row.served);
    const alone = digest === null && (row.served !== null || hadItsOwn(row));
    if (digest === null && !alone && shown.has(versionOf(row))) continue;
    const group = JSON.stringify([versionOf(row), digest, alone ? row.machine.id : null]);
    groups.set(group, [...(groups.get(group) ?? []), row]);
  }

  const taken = new Set<string>();
  const keys = new Map<string, string>();
  /** Give each group without a key that of the tab it goes on from, if there is one. */
  const goOn = (from: (tab: PageTab, rows: PageRow[]) => boolean) => {
    for (const [group, members] of groups) {
      if (keys.has(group)) continue;
      const tab = before.find(
        (known) =>
          !taken.has(known.key) &&
          versionOf(known) === versionOf(members[0]!) &&
          from(known, members),
      );
      if (!tab) continue;
      taken.add(tab.key);
      keys.set(group, tab.key);
    }
  };
  goOn((tab, [row]) => {
    const digest = digestOf(row!.served);
    return digest !== null && digest === digestOf(tab.served);
  });
  goOn((tab, members) =>
    members.some((row) => tab.machines.some((machine) => machine.id === row.machine.id)),
  );
  // A key is never handed from one tab to an unrelated one: the selection would go with it.
  for (const tab of before) taken.add(tab.key);
  const newKey = ({ plugin, page }: PageRow) => {
    const plain = `${plugin.id}/${page.id}@${plugin.version ?? ""}`;
    let key = plain;
    for (let n = 2; taken.has(key); n += 1) key = `${plain}#${n}`;
    taken.add(key);
    return key;
  };

  const perPage = new Map<string, number>();
  for (const [first] of groups.values()) {
    perPage.set(pageOf(first!), (perPage.get(pageOf(first!)) ?? 0) + 1);
  }
  return [...groups].map(([group, members]) => {
    const first = members[0]!;
    const machines = members.map((row) => row.machine);
    const several = perPage.get(pageOf(first))! > 1;
    return {
      key: keys.get(group) ?? newKey(first),
      plugin: first.plugin,
      page: first.page,
      machines,
      title: several
        ? `${first.page.title} · ${machines.map((machine) => machine.label).join(", ")}`
        : first.page.title,
      served: first.served,
    };
  });
}

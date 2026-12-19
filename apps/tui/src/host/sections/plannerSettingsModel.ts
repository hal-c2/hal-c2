// The planner settings' client state, kept apart from the page because its correctness is
// about the order of calls and answers: a save, its read-back, and what the user changes
// meanwhile. A port of the desktop's PlannerSettings.qml (`load`, `rebaseActions`, `save`).
// The model never renders and never sets a timer; it asks its `port` and settles on the
// answers, and `onChange` fires once per change so the page redraws only then.

export interface SettingsAction {
  readonly label?: string;
  readonly scope?: string;
  readonly kind?: string;
  readonly apply?: string;
  readonly prompt?: string;
  readonly builtin?: boolean;
  readonly overrides?: ReadonlyArray<unknown>;
  readonly problem?: string;
}

export type Actions = Readonly<Record<string, SettingsAction>>;
export type Values = Readonly<Record<string, unknown>> & { readonly actions?: Actions };

export interface SettingsRead {
  readonly settings?: Readonly<Record<string, unknown>>;
  readonly actions?: Actions;
  readonly defaultActions?: Actions;
  readonly providers?: ReadonlyArray<unknown>;
  readonly projects?: ReadonlyArray<unknown>;
  readonly repositories?: ReadonlyArray<string>;
  readonly slackChannels?: ReadonlyArray<unknown>;
  readonly slackConnected?: boolean;
}

export interface Board {
  readonly id: string;
  readonly title?: string;
}

export interface SettingsPort {
  /** The open GitHub boards, and why some could not be listed. */
  listBoards?(): Promise<{ boards?: ReadonlyArray<Board>; problems?: ReadonlyArray<string> }>;
  /** The names of a board's date fields; rejects with the MC's reason. */
  boardFields?(board: string): Promise<{ dateFields?: ReadonlyArray<string> }>;
  readSettings(): Promise<SettingsRead>;
  saveActions(input: {
    actions: Record<string, Partial<SettingsAction> | null>;
    reset: ReadonlyArray<string>;
  }): Promise<unknown>;
  saveSettings(settings: Record<string, unknown>): Promise<unknown>;
}

const ACTION_FIELDS = ["label", "scope", "kind", "apply", "prompt"] as const;
const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);
const message = (error: unknown) => (error instanceof Error ? error.message : String(error));

/** The whole number a count setting holds, or null for one the MC would refuse. */
export function countOf(text: string): number | null {
  const trimmed = text.trim();
  if (!/^\d+$/.test(trimmed)) return null;
  const n = Number(trimmed);
  return n >= 1 ? n : null;
}

/** The settings that are counts, with the name the settings give them. */
export const COUNTS = {
  concurrency: "Actions at once",
  pollMinutes: "Minutes between looks at GitHub",
} as const;
export const COUNT_REFUSAL = `${COUNTS.concurrency} must be a whole number of at least 1.`;

/**
 * The actions `read` back with what the user changed since `sent` on top, field by field, so
 * what the canvas changed meanwhile stays unless the user changed that field too. An action
 * added or reset since is kept whole, and one removed since stays removed.
 */
export function rebaseActions(
  sent: Actions,
  now: Actions,
  read: Actions,
  resets: ReadonlyArray<string>,
): Actions {
  const next: Record<string, SettingsAction> = { ...read };
  for (const id of Object.keys(sent)) if (now[id] === undefined) delete next[id];
  for (const id of Object.keys(now)) {
    const mine = now[id] as Record<string, unknown>;
    const was = sent[id] as Record<string, unknown> | undefined;
    if (was === undefined || resets.includes(id)) {
      next[id] = now[id] as SettingsAction;
      continue;
    }
    const fields = [...new Set([...Object.keys(was), ...Object.keys(mine)])].filter(
      (key) => !same(mine[key], was[key]),
    );
    if (fields.length === 0) continue;
    const action: Record<string, unknown> = { ...((read[id] ?? sent[id]) as object) };
    for (const key of fields) {
      if (mine[key] === undefined) delete action[key];
      else action[key] = mine[key];
    }
    next[id] = action as SettingsAction;
  }
  return next;
}

/** The fields of `action` to send: all of a new or reset one, else only those changed from `before`. */
export function actionChanges(
  action: SettingsAction,
  before: SettingsAction | undefined,
  reset: boolean,
): Partial<SettingsAction> | null {
  if (before === undefined || reset) return action;
  const changed: Record<string, unknown> = {};
  for (const key of ACTION_FIELDS) if (!same(action[key], before[key])) changed[key] = action[key];
  return Object.keys(changed).length === 0 ? null : (changed as Partial<SettingsAction>);
}

export function plannerSettings(port: SettingsPort, onChange: () => void = () => {}) {
  let saved: Values = { actions: {} };
  let values: Values = { actions: {} };
  let defaults: Actions = {};
  let read: SettingsRead = {};
  let resets: ReadonlyArray<string> = [];
  let reads = 0;
  let saving = false;
  let loaded = false;
  let refusal = "";
  let problem = "";
  let boards: ReadonlyArray<Board> = [];
  let boardProblem = "";
  let listed = false;
  let dateFields: ReadonlyArray<string> = [];
  let dateFieldsProblem = "";
  // The board the date fields were asked for, so a late answer for another is dropped.
  let fieldsFor: string | null = null;

  const BOARD = /^[^/\s]+\/\d+$/;
  const text = (key: string) => String(values[key] ?? "").trim();

  /** The chosen board's date fields: none (typed in) until read, and none with the reason when unreadable. */
  const readDateFields = async (): Promise<void> => {
    const board = text("board");
    fieldsFor = board;
    dateFields = [];
    dateFieldsProblem = "";
    if (!BOARD.test(board) || !port.boardFields) return onChange();
    try {
      const result = await port.boardFields(board);
      if (fieldsFor !== board) return;
      dateFields = result.dateFields ?? [];
    } catch (error) {
      if (fieldsFor !== board) return;
      dateFieldsProblem = message(error);
    }
    onChange();
  };

  const listBoards = async (): Promise<void> => {
    listed = true;
    if (!port.listBoards) return;
    try {
      const result = await port.listBoards();
      boards = result.boards ?? [];
      boardProblem = (result.problems ?? []).join(" ");
    } catch (error) {
      boardProblem = message(error);
    }
    onChange();
  };

  const set = (key: string, value: unknown) => {
    values = { ...values, [key]: value };
    onChange();
    if (key === "board") void readDateFields();
  };
  const actions = (): Actions => values.actions ?? {};

  /** Reads the settings and ends a save; given what a save `sent`, keeps what changed since on top. */
  const load = async (sent?: Values): Promise<void> => {
    const mine = ++reads;
    let result: SettingsRead;
    try {
      result = await port.readSettings();
    } catch (error) {
      if (mine !== reads) return;
      saving = false;
      problem = message(error);
      onChange();
      return;
    }
    // A read answered after a later one began may predate a save.
    if (mine !== reads) return;
    saving = false;
    const edits: Record<string, unknown> = {};
    if (sent)
      for (const key of Object.keys(values))
        if (key !== "actions" && !same(values[key], sent[key])) edits[key] = values[key];
    const kept = sent ? resets.filter((id) => !same(values.actions?.[id], sent.actions?.[id])) : [];
    const rebased = sent
      ? rebaseActions(sent.actions ?? {}, values.actions ?? {}, result.actions ?? {}, kept)
      : null;
    problem = "";
    read = result;
    defaults = result.defaultActions ?? {};
    saved = { ...result.settings, actions: result.actions ?? {} };
    loaded = true;
    values = { ...saved };
    for (const key of Object.keys(edits)) values = { ...values, [key]: edits[key] };
    if (rebased !== null && !same(rebased, saved.actions)) values = { ...values, actions: rebased };
    resets = kept;
    refusal = "";
    onChange();
    if (!listed) void listBoards();
    if (text("board") !== fieldsFor) void readDateFields();
  };

  /** Returns a built-in action to the plugin's, unsaved; saving resets its node on the canvas too. */
  const resetPrompt = (id: string) => {
    const plugin = defaults[id];
    if (plugin === undefined) return;
    set("actions", { ...actions(), [id]: { ...plugin, builtin: true, overrides: [] } });
    if (!resets.includes(id)) resets = [...resets, id];
  };

  const setAction = (id: string, key: keyof SettingsAction, value: unknown) =>
    set("actions", { ...actions(), [id]: { ...actions()[id], [key]: value } });

  /** What the user changed since the settings were read; the MC keeps the others as they are. */
  const changes = (): Record<string, unknown> => {
    const changed: Record<string, unknown> = {};
    for (const key of Object.keys(values))
      if (!same(values[key], saved[key])) changed[key] = values[key];
    return changed;
  };

  /**
   * The actions save first, then the other settings; what took stays saved when the rest is
   * refused. The form stays editable meanwhile and the read-back keeps what was typed since.
   * A save while one is read back is refused: its baseline is not the MC's yet.
   */
  const save = async (): Promise<void> => {
    if (saving) return;
    const invalid = countProblem();
    if (invalid) {
      refusal = invalid;
      onChange();
      return;
    }
    const all = changes();
    const sent = values;
    const rest = { ...all };
    delete rest.actions;
    const sending = resets;
    resets = [];
    const before = saved.actions ?? {};
    const out: Record<string, Partial<SettingsAction> | null> = {};
    for (const id of Object.keys(all.actions === undefined ? {} : (all.actions as Actions))) {
      const changed = actionChanges(
        (all.actions as Actions)[id] as SettingsAction,
        before[id],
        sending.includes(id),
      );
      if (changed !== null) out[id] = changed;
    }
    if (all.actions !== undefined)
      for (const id of Object.keys(before))
        if ((all.actions as Actions)[id] === undefined) out[id] = null;
    saving = true;
    refusal = "";
    onChange();
    const refused = (error: unknown) => {
      saving = false;
      refusal = message(error);
      onChange();
    };
    const saveRest = async () => {
      if (Object.keys(rest).length === 0) return load(sent);
      try {
        await port.saveSettings(rest);
      } catch (error) {
        return refused(error);
      }
      saved = { ...saved, ...rest };
      return load(sent);
    };
    if (Object.keys(out).length === 0 && sending.length === 0) return saveRest();
    try {
      await port.saveActions({ actions: out, reset: sending });
    } catch (error) {
      // Refused, the resets it sent are still to make.
      resets = [...sending, ...resets.filter((id) => !sending.includes(id))];
      return refused(error);
    }
    saved = { ...saved, actions: sent.actions ?? {} };
    return saveRest();
  };

  /** The first count the MC would refuse, as the message the settings show. */
  const countProblem = (): string => {
    for (const [key, name] of Object.entries(COUNTS)) {
      const value = values[key];
      if (typeof value === "string" && countOf(value) === null)
        return `${name} must be a whole number of at least 1.`;
    }
    return "";
  };

  return {
    load: () => load(),
    save,
    set,
    setAction,
    resetPrompt,
    changes,
    get values() {
      return values;
    },
    get saved() {
      return saved;
    },
    get read() {
      return read;
    },
    get resets() {
      return resets;
    },
    get saving() {
      return saving;
    },
    get loaded() {
      return loaded;
    },
    get refusal() {
      return refusal;
    },
    get problem() {
      return problem;
    },
    get boards() {
      return boards;
    },
    get boardProblem() {
      return boardProblem;
    },
    get dateFields() {
      return dateFields;
    },
    get dateFieldsProblem() {
      return dateFieldsProblem;
    },
    get dirty() {
      return Object.keys(changes()).length > 0 || resets.length > 0;
    },
  };
}

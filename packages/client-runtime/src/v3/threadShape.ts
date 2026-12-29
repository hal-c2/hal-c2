import {
  OrchestrationV2DomainEvent,
  OrchestrationV2ThreadProjection,
  type OrchestrationV2ThreadStreamItem,
  RunId,
  type ThreadId,
} from "@hal-c2/contracts";
import { isOrchestrationV2TurnItemVisible } from "@hal-c2/shared/orchestrationV2Timeline";
import * as DateTime from "effect/DateTime";
import * as Schema from "effect/Schema";

import type { WindowCut } from "./clusterSocket.ts";
import { applyPatch, type Patch } from "./patch.ts";

/** One protocol-3 stream event: `[seq, kind, entityId, patch, atMillis]`. */
export type ShapeEvent = readonly [number, string, string, Patch, number];
/** One protocol-3 snapshot row: `[kind, entityId, entity]`. */
export type ShapeRow = readonly [string, string, Record<string, unknown>];

type EntityJson = Record<string, unknown>;

// Projection array for each entity kind; "thread" is the projection's own record.
const PROJECTION_FIELD = {
  run: "runs",
  "run-attempt": "attempts",
  node: "nodes",
  subagent: "subagents",
  "provider-session": "providerSessions",
  "provider-thread": "providerThreads",
  "provider-turn": "providerTurns",
  "runtime-request": "runtimeRequests",
  message: "messages",
  plan: "plans",
  "turn-item": "turnItems",
  "checkpoint-scope": "checkpointScopes",
  checkpoint: "checkpoints",
  "context-handoff": "contextHandoffs",
  "context-transfer": "contextTransfers",
} as const;

/** The entity kinds a thread stream carries that this client folds. */
const KNOWN_KINDS = new Set(["thread", "project", ...Object.keys(PROJECTION_FIELD)]);

// The v2 domain event that carries a whole entity of each kind.
const UPSERT_EVENT: Record<string, string> = {
  thread: "thread.metadata-updated",
  "checkpoint-scope": "checkpoint-scope.created",
  checkpoint: "checkpoint.captured",
};

// Entities arrive as JSON, so decode through the contracts' JSON codecs.
const isoMillis = (ms: number) => DateTime.formatIso(DateTime.makeUnsafe(ms));

const decodeProjection = Schema.decodeUnknownSync(
  Schema.toCodecJson(OrchestrationV2ThreadProjection),
);
const decodeEvent = Schema.decodeUnknownSync(Schema.toCodecJson(OrchestrationV2DomainEvent));

/**
 * Folds one protocol-3 thread shape into the v2 stream items the thread state
 * already consumes, so the existing reducer, caches and UI work unchanged.
 *
 * The server sends entities and patches; this keeps the current entity per id
 * (insertion order is creation order), emits a v2 `snapshot` when a snapshot
 * completes, and turns each patch into the v2 upsert event for that entity.
 */
export class ThreadShapeFold {
  private readonly entities = new Map<string, Map<string, EntityJson>>();
  private updatedAt = 0;
  // The first run the MC sent (null: the thread's start); undefined without a window.
  private floor: number | null | undefined;
  // The run at the floor, when the MC sent only the end of it.
  private cut: WindowCut | undefined;
  // The newest offset the fold has seen (snapshot, page or event). Snapshots carry it,
  // so a page that finishes after later events does not move the sequence backwards.
  private offset = 0;
  // The sequence of the last item this fold gave the thread state: the state's own
  // offset when it applied all of them (`resumes`).
  private emitted = 0;
  // Whether the thread state was given a thread since the last snapshot began. A thread
  // read before the MC created it starts as an empty snapshot, which gives none.
  private given = false;
  private pageRows: Array<ShapeRow> = [];
  private readonly threadId: ThreadId;

  constructor(threadId: ThreadId) {
    this.threadId = threadId;
  }

  snapshot(input: {
    readonly rows: ReadonlyArray<ShapeRow>;
    readonly part: number;
    readonly done: boolean;
    readonly offset: number;
    /** Time of the stream's latest event, unix ms. */
    readonly at: number | null;
    /** Where the snapshot's window starts, as the MC says it; absent without a window. */
    readonly floor?: number | null;
    /** The run at the floor, when the window starts inside it. */
    readonly cut?: WindowCut | undefined;
  }): ReadonlyArray<OrchestrationV2ThreadStreamItem> {
    if (input.part === 0) {
      this.entities.clear();
      this.pageRows = [];
      this.updatedAt = input.at ?? 0;
      this.floor = input.floor;
      this.given = false;
    }
    for (const [kind, id, entity] of input.rows) this.byKind(kind).set(id, entity);
    if (!input.done) return [];
    // The MC repeats the floor on every part; the last one is the one that counts, as
    // for the socket's resume and the desktop, with part 0's as the fallback.
    if (input.floor !== undefined) this.floor = input.floor;
    this.cut = input.cut;
    // A new snapshot replaces everything held, so its offset replaces the one seen.
    this.offset = input.offset;
    return this.snapshotItem(this.offset);
  }

  /**
   * What comes before the window, as `page` frames bring it: once the last part is in,
   * a snapshot of the thread with it, and where its window starts now. A page of a run
   * held in part is all of the run before what is held, the few rows held of that
   * already among them.
   */
  page(input: {
    readonly rows: ReadonlyArray<ShapeRow>;
    readonly done: boolean;
    readonly offset: number;
    readonly floor: number | null;
    readonly cut?: WindowCut | undefined;
  }): ReadonlyArray<OrchestrationV2ThreadStreamItem> {
    this.pageRows.push(...input.rows);
    if (!input.done) return [];
    const older = new Map<string, Map<string, EntityJson>>();
    for (const [kind, id, entity] of this.pageRows.splice(0)) {
      let ofKind = older.get(kind);
      if (ofKind === undefined) older.set(kind, (ofKind = new Map()));
      // A row held already keeps what later events made of it, in the page's place.
      ofKind.set(id, this.byKind(kind).get(id) ?? entity);
    }
    // Entities keep creation order, and these were created before the other ones held.
    for (const [kind, ofKind] of older) {
      for (const [id, entity] of this.byKind(kind)) if (!ofKind.has(id)) ofKind.set(id, entity);
      this.entities.set(kind, ofKind);
    }
    this.floor = input.floor;
    this.cut = input.cut;
    this.offset = Math.max(this.offset, input.offset);
    return this.snapshotItem(this.offset);
  }

  /**
   * Whether a thread state at `sequence` holds what this fold does, so a new
   * subscription can carry on from this fold's offset instead of a snapshot.
   */
  resumes(sequence: number | undefined): boolean {
    return sequence !== undefined && sequence > 0 && sequence === this.emitted;
  }

  private snapshotItem(offset: number): ReadonlyArray<OrchestrationV2ThreadStreamItem> {
    const projection = this.projection();
    if (projection === null) return [];
    this.emitted = offset;
    this.given = true;
    return [
      {
        kind: "snapshot",
        snapshotSequence: offset,
        projection,
        // The cursor is the window's floor; the MC pages by it itself, so a client
        // only needs to know there is something before it.
        ...(this.floor === undefined
          ? {}
          : {
              historyCursor: this.floor === null ? null : String(this.floor),
              hasMoreHistory: this.floor !== null,
              ...(this.cut === undefined
                ? {}
                : {
                    partialRun: {
                      runId: RunId.make(this.cut.run),
                      missingItems: this.cut.items,
                    },
                  }),
            }),
      },
    ];
  }

  /**
   * The events as v2 upserts. A thread state without a thread has nothing to apply them
   * to, so the ones that create the thread come as its first snapshot instead.
   */
  events(events: ReadonlyArray<ShapeEvent>): ReadonlyArray<OrchestrationV2ThreadStreamItem> {
    const given = this.given;
    const items: Array<OrchestrationV2ThreadStreamItem> = [];
    for (const [seq, kind, id, patch, at] of events) {
      // An event the fold already holds (a catch-up that overlaps what arrived before
      // a drop): appending its text again would double it.
      if (seq <= this.offset) continue;
      this.offset = seq;
      // An entity kind a newer MC publishes and this client has no place for: skipped, so
      // the events after it are still applied.
      if (!KNOWN_KINDS.has(kind)) continue;
      const byKind = this.byKind(kind);
      const entity = applyPatch(byKind.get(id), patch);
      // Map order is creation order: updates keep their slot, while a deleted or
      // replaced entity is appended again, as in the server projection.
      if (entity === null || patch.d === true) byKind.delete(id);
      if (entity !== null) byKind.set(id, entity);
      this.updatedAt = Math.max(this.updatedAt, at);
      if (!given) continue;
      const event = this.domainEvent(seq, kind, id, entity, patch, at);
      if (event === null) continue;
      items.push({ kind: "event", sequence: seq, event });
      this.emitted = seq;
    }
    return given ? items : this.snapshotItem(this.offset);
  }

  private byKind(kind: string): Map<string, EntityJson> {
    let byKind = this.entities.get(kind);
    if (byKind === undefined) {
      byKind = new Map();
      this.entities.set(kind, byKind);
    }
    return byKind;
  }

  private projection(): OrchestrationV2ThreadProjection | null {
    const thread = this.entities.get("thread")?.get(this.threadId);
    if (thread === undefined) return null;
    const encoded: Record<string, unknown> = {
      thread,
      visibleTurnItems: [],
      updatedAt: isoMillis(this.updatedAt),
    };
    for (const [kind, field] of Object.entries(PROJECTION_FIELD)) {
      encoded[field] = [...(this.entities.get(kind)?.values() ?? [])];
    }
    // Turn items are shown in ordinal order, as the reference server sends them.
    encoded.turnItems = (encoded.turnItems as ReadonlyArray<EntityJson>).toSorted(
      (left, right) =>
        Number(left.ordinal) - Number(right.ordinal) ||
        String(left.id).localeCompare(String(right.id)),
    );
    const projection = decodeProjection(encoded);
    // Unforked threads show their own visible items; forks need the source thread.
    const visibleTurnItems = projection.turnItems
      .filter((item) =>
        isOrchestrationV2TurnItemVisible({
          item,
          runs: projection.runs,
          attempts: projection.attempts,
          items: projection.turnItems,
        }),
      )
      .map((item, position) => ({
        position,
        visibility: "local" as const,
        sourceThreadId: item.threadId,
        sourceItemId: item.id,
        item,
      }));
    return { ...projection, visibleTurnItems };
  }

  private domainEvent(
    seq: number,
    kind: string,
    id: string,
    entity: EntityJson | null,
    patch: Patch,
    at: number,
  ): OrchestrationV2DomainEvent | null {
    if (kind === "project") return null;
    const base = {
      id: `v3:${seq}`,
      threadId: this.threadId,
      occurredAt: isoMillis(at),
    };
    if (entity === null) {
      // Only provider sessions are removed from a thread (detached); nothing else is.
      return kind === "provider-session"
        ? decodeEvent({
            ...base,
            type: "provider-session.detached",
            payload: { providerSessionId: id, detachedAt: base.occurredAt },
          })
        : null;
    }
    if (kind === "thread" && patch.s?.deletedAt != null) {
      return decodeEvent({ ...base, type: "thread.deleted", payload: entity });
    }
    return decodeEvent({ ...base, type: UPSERT_EVENT[kind] ?? `${kind}.updated`, payload: entity });
  }
}

import type {
  OrchestrationThreadActivity,
  ProviderApprovalDecision,
  ProviderApprovalOption,
} from "@hal-c2/contracts";

import { askedAt, requestKey } from "./requestKey.ts";
import { isStalePendingRequestFailureDetail } from "./staleRequest.ts";
import { DEFAULT_KEY_NAMES, keyed, type KeyNameOf } from "./keymap.ts";

export interface PendingApproval {
  readonly requestId: string;
  readonly requestKind: string;
  readonly detail?: string;
  readonly createdAt: string;
  /** The choices the provider offers; the default four when it names none. */
  readonly options: ReadonlyArray<ProviderApprovalOption>;
  /** The provider's own reason for asking, when it says more than the prompt. */
  readonly reason?: string;
  /** Why a Full access thread still asked: the provider's safety check or the user's ask rule. */
  readonly fullAccessOverride?: "provider_check" | "ask_rule";
  /** The provider process that asked is gone: no answer can reach it. */
  readonly notResumable: boolean;
}

/**
 * One request as it is shown: `command` is what it asks for in the words on the screen. Another
 * thread's, or another command under the same id, is another one.
 */
export const askKey = (threadId: string, approval: PendingApproval, command: string): string =>
  Bun.hash(
    JSON.stringify([
      threadId,
      requestKey(approval),
      approval.requestKind,
      command,
      approval.reason,
      approval.fullAccessOverride,
      approval.options,
    ]),
  ).toString(36);

/** What a request says about itself, the same on its timeline row and in the panel. */
export function describeApproval(
  approval: PendingApproval,
  keyName: KeyNameOf = DEFAULT_KEY_NAMES,
) {
  const options = approval.options.map((option) => ({
    decision: option.decision,
    label: option.label,
    key: approvalKey(option.decision, keyName),
    warning: option.warning ?? "",
  }));
  const canRespond = !approval.notResumable;
  /** "^A Approve", or the label alone when no key gives that answer. */
  const answer = (option: { key: string; label: string }) =>
    [option.key, option.label].filter(Boolean).join(" ");
  const answers = !canRespond
    ? []
    : [
        ...options.map((option) => ({
          text: answer(option),
          rank: KEPT_LONGEST.indexOf(option.decision),
        })),
        // The prompt's text goes with a decline as the reply.
        ...(options.some((option) => option.decision === "decline")
          ? keyed(keyName("approval.reply"), "Deny with reply")
          : []
        ).map((text) => ({ text, rank: KEPT_LONGEST.length })),
      ];
  return {
    options,
    // A provider's caution sits on the line of the option it is about.
    warnings: options
      .filter((option) => option.warning !== "")
      .map((option) => ({
        decision: option.decision,
        text: `⚠ ${answer(option)}: ${option.warning}`,
      })),
    // The provider's reason, and in Full access which check still asked.
    reason: approval.reason ?? "",
    why: approval.fullAccessOverride ? fullAccessExplanation(approval.fullAccessOverride) : "",
    canRespond,
    problem: canRespond ? "" : PROVIDER_GONE,
    // The chords that answer it, with the order they are kept in where not all fit.
    answers,
    chords: answers.map(({ text }) => text),
  };
}

const KEPT_LONGEST: ReadonlyArray<ProviderApprovalDecision> = [
  "accept",
  "decline",
  "cancel",
  "acceptForSession",
  "acceptAlways",
];

/** What the web's approval panel says when the request cannot be answered. */
export const PROVIDER_GONE = "Provider process is gone — interrupt or restart the run to respond.";

/** What the clients offer when the provider names no options, the primary one first. */
export const DEFAULT_APPROVAL_OPTIONS: ReadonlyArray<ProviderApprovalOption> = [
  { decision: "accept", label: "Approve" },
  { decision: "acceptForSession", label: "Always allow this session" },
  { decision: "decline", label: "Decline" },
  { decision: "cancel", label: "Cancel" },
] as ReadonlyArray<ProviderApprovalOption>;

const DECISIONS = new Set<string>([
  "accept",
  "acceptForSession",
  "acceptAlways",
  "decline",
  "cancel",
]);

/** What kind of permission a request wants (the web's ComposerPendingApprovalPanel titles). */
export function approvalTitle(requestKind: string): string {
  switch (requestKind) {
    case "command":
      return "Command approval";
    case "file-read":
      return "File read approval";
    case "mcp-elicitation":
      return "App access approval";
    case "permission":
      return "App permission approval";
    default:
      return "File change approval";
  }
}

/** How the panel names the check that made a Full access thread ask. */
export function fullAccessExplanation(override: "provider_check" | "ask_rule"): string {
  return override === "provider_check"
    ? "Full access still asks: Claude's own safety check"
    : "Full access still asks: your ask rule";
}

const DECISION_ACTIONS: Record<ProviderApprovalDecision, string> = {
  accept: "approval.approve",
  acceptForSession: "approval.approveSession",
  acceptAlways: "approval.approveSession",
  decline: "approval.decline",
  cancel: "approval.cancel",
};

/** The key that answers with a decision, as the panel shows it; "" with none bound. */
export function approvalKey(
  decision: ProviderApprovalDecision,
  keyName: KeyNameOf = DEFAULT_KEY_NAMES,
): string {
  return keyName(DECISION_ACTIONS[decision]) ?? "";
}

function parseOptions(value: unknown): ReadonlyArray<ProviderApprovalOption> {
  if (!Array.isArray(value)) return DEFAULT_APPROVAL_OPTIONS;
  const options: ProviderApprovalOption[] = [];
  for (const entry of value) {
    if (!entry || typeof entry !== "object") continue;
    const { decision, label, warning } = entry as Record<string, unknown>;
    if (typeof decision !== "string" || !DECISIONS.has(decision) || typeof label !== "string") {
      continue;
    }
    options.push({
      decision,
      label,
      ...(typeof warning === "string" && warning.trim().length > 0 ? { warning } : {}),
    } as ProviderApprovalOption);
  }
  return options.length > 0 ? options : DEFAULT_APPROVAL_OPTIONS;
}

/**
 * Derive the still-open approval requests for a thread from its activity log.
 * Mirrors the web client's logic: an `approval.requested` activity opens a
 * request, and a later `approval.resolved` (or stale-request failure) closes
 * it. Kept intentionally small — the TUI only needs requestId + a label.
 */
export function derivePendingApprovals(
  activities: ReadonlyArray<OrchestrationThreadActivity>,
): PendingApproval[] {
  const open = new Map<string, PendingApproval>();
  const ordered = [...activities].sort((a, b) => {
    const sa = a.sequence ?? -1;
    const sb = b.sequence ?? -1;
    if (sa !== sb) return sa - sb;
    return a.createdAt.localeCompare(b.createdAt);
  });

  for (const activity of ordered) {
    const payload =
      activity.payload && typeof activity.payload === "object"
        ? (activity.payload as Record<string, unknown>)
        : null;
    const requestId = payload && typeof payload.requestId === "string" ? payload.requestId : null;

    if (activity.kind === "approval.requested" && requestId) {
      const requestKind =
        payload && typeof payload.requestKind === "string" ? payload.requestKind : "approval";
      const detail = payload && typeof payload.detail === "string" ? payload.detail : undefined;
      open.set(requestId, {
        requestId,
        requestKind,
        createdAt: askedAt(activity),
        ...(detail ? { detail } : {}),
        options: parseOptions(payload?.options),
        ...(typeof payload?.reason === "string" && payload.reason !== ""
          ? { reason: payload.reason }
          : {}),
        ...(payload?.fullAccessOverride === "provider_check" ||
        payload?.fullAccessOverride === "ask_rule"
          ? { fullAccessOverride: payload.fullAccessOverride }
          : {}),
        notResumable: payload?.notResumable === true,
      });
      continue;
    }

    if (requestId && activity.kind === "approval.resolved") {
      open.delete(requestId);
      continue;
    }

    // A respond failure only closes the request when the provider reports it
    // stale/unknown — a transient failure (network blip) leaves it open so the
    // user can retry, matching the web derivation.
    if (requestId && activity.kind === "provider.approval.respond.failed") {
      const detail = payload && typeof payload.detail === "string" ? payload.detail : undefined;
      if (isStalePendingRequestFailureDetail(detail)) {
        open.delete(requestId);
      }
    }
  }

  return [...open.values()].sort((a, b) => a.createdAt.localeCompare(b.createdAt));
}

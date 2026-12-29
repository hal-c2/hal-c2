import type { OrchestrationV2ThreadShell, ServerProvider } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

/** What a long idle thread can be compacted for, as its row's `compactOffer` says it. */
export interface CompactOffer {
  readonly tokens: number;
  /** When the thread has been idle long enough, as an ISO time. */
  readonly from: string;
  readonly providerInstanceId: string;
}

export function compactOfferOf(
  thread: Pick<OrchestrationV2ThreadShell, "compactOffer">,
): CompactOffer | null {
  const offer = thread.compactOffer;
  return offer === undefined ? null : { ...offer, from: DateTime.formatIso(offer.from) };
}

/**
 * The tokens compacting before the next message would summarise, or null while there is
 * nothing to offer: the thread is not idle long enough yet, the message goes to `provider`,
 * which is not the one that holds the conversation, or the user never compacts idle threads.
 * The MC decides again when the message arrives with `compactFirst`.
 */
export function offeredCompaction(
  offer: CompactOffer | null | undefined,
  provider: Pick<ServerProvider, "instanceId" | "idleCompaction"> | undefined,
  nowMs: number,
): number | null {
  if (!offer || provider?.instanceId !== offer.providerInstanceId) return null;
  if (provider.idleCompaction === undefined || provider.idleCompaction === "off") return null;
  return nowMs >= Date.parse(offer.from) ? offer.tokens : null;
}

/**
 * Whether `text` is an ordinary message or sets a goal: a "/compact", with instructions or not,
 * compacts by itself, and seeing or clearing a goal reads nothing of the history. As the MC's
 * `HalC2.Claude.IdleCompaction.before_message/4`.
 */
export const waitsForCompaction = (text: string): boolean =>
  !/^\s*\/(compact|logout)(\s|$)/i.test(text) &&
  !(
    text.trim().startsWith("/goal") && /^\/goal(\s+(clear|edit|pause|resume))?$/i.test(text.trim())
  );

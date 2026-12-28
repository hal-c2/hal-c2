import type { OrchestrationThreadActivity } from "@hal-c2/contracts";

/** What tells one request from every other: a provider gives an ended one's id to a new one. */
export const requestKey = (request: {
  readonly requestId: string;
  readonly createdAt: string;
}): string => `${request.requestId} ${request.createdAt}`;

/** When the request of `activity` was asked, as the MC keeps it. */
export function askedAt(activity: OrchestrationThreadActivity): string {
  const { askedAt: at } = (activity.payload ?? {}) as { askedAt?: unknown };
  return typeof at === "string" ? at : activity.createdAt;
}

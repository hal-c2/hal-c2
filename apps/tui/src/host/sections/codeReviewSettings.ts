import type { SectionItem } from "../settingsSections.ts";

// What the code-review plugin's settings page says beyond the fields its schema declares
// (its own settings page is Ljós QML, which the terminal cannot build): the warnings the MC
// computes (`settings` call, `reviews` topic) and what the agent and sandbox choices mean.
// The wording is `plugins/code-review/ui/ReviewSettings.qml`'s.

export const CODE_REVIEW = "code-review";

interface Provider {
  readonly instanceId: string;
  readonly name?: string;
  readonly sandboxable?: boolean;
  readonly agentSandboxable?: boolean;
  readonly sandboxRefusal?: string | null;
  /** The models it lists: none while it is not installed there. */
  readonly models?: ReadonlyArray<unknown>;
}

/** What the plugin's `settings` call answers that the schema does not carry. */
export interface CodeReviewFacts {
  readonly providers: ReadonlyArray<Provider>;
  readonly sandboxMachines: Readonly<
    Record<string, { readonly ready?: boolean; readonly reason?: string | null } | null>
  >;
  /** Trusted logins another account holds, or none does, each with the MC's message. */
  readonly trustedWarnings: ReadonlyArray<{ readonly message?: string }>;
}

export const NO_FACTS: CodeReviewFacts = {
  providers: [],
  sandboxMachines: {},
  trustedWarnings: [],
};

const filled = (value: unknown): value is string =>
  typeof value === "string" && value.trim() !== "";

const errors = (texts: ReadonlyArray<string>): SectionItem[] =>
  texts.map((text) => ({ kind: "note", text, tone: "error" }));

/** What to say under the trusted logins. */
export const trustedWarnings = (facts: CodeReviewFacts): SectionItem[] =>
  errors(facts.trustedWarnings.flatMap((warning) => (warning.message ? [warning.message] : [])));

/** What to say under the review sandbox, for the values as the user has them now. */
export function sandboxWarnings(
  values: Readonly<Record<string, unknown>>,
  facts: CodeReviewFacts,
): SectionItem[] {
  const notes: string[] = [];
  const tier = typeof values.sandbox === "string" ? values.sandbox : "os";
  const openShell = tier === "openshell";
  const trustedHere = values.reviewTrustedOnThisMachine === true;
  const provider = facts.providers.find((each) => each.instanceId === values.provider) ?? null;
  const name = provider?.name ?? "";
  if (provider) {
    const sandboxable = openShell
      ? provider.sandboxable !== false
      : provider.agentSandboxable !== false;
    const fails = trustedHere ? "so reviews that need one fail" : "so its reviews fail";
    if (!sandboxable) {
      notes.push(
        openShell
          ? trustedHere
            ? `${name} cannot run in an OpenShell sandbox yet, ${fails}. Pick Claude or Codex, or switch Review sandbox to OS sandbox or MicroVM.`
            : `Every review runs in an OpenShell sandbox, which ${name} cannot run in yet, ${fails}. Pick Claude or Codex, or switch Review sandbox to OS sandbox or MicroVM.`
          : trustedHere
            ? `${name} cannot run in a sandbox yet, ${fails}.`
            : `Every review runs in a sandbox, which ${name} cannot run in yet, ${fails}.`,
      );
    } else if (openShell && provider.sandboxRefusal) {
      notes.push(
        trustedHere
          ? `Reviews that need a sandbox fail with ${name}: ${provider.sandboxRefusal}`
          : `Every review runs in a sandbox, where ${name} fails: ${provider.sandboxRefusal}`,
      );
    }
  }
  if (!provider?.models?.length && !filled(values.model) && notes.length === 0) {
    // A sandbox brings its own agent, but only one installed here says which models it has.
    // Without the facts (an agent named, none listed yet) nothing is claimed.
    const named = provider ? provider.models && name : facts.providers.length > 0;
    const agent = name || (filled(values.provider) ? values.provider : "");
    if (named && agent)
      notes.push(
        `${agent} is not installed on this machine, so ${trustedHere ? "reviews that need a sandbox" : "its reviews"} fail until you type the model to review with in Model.`,
      );
  }
  const machine = facts.sandboxMachines[tier];
  if (!openShell && machine && machine.ready === false && machine.reason)
    notes.push(machine.reason);
  return errors(notes);
}

/** The changes still unsaved once the prompt is reset: all but the prompt's own. */
export const withoutPrompt = (draft: Readonly<Record<string, unknown>>) => {
  const { prompt: _prompt, ...rest } = draft;
  return rest;
};

import { printable } from "../../controlCharacters.ts";
import type { CardReference } from "../secretCard.ts";
import { secretKindName, secretProvidersOf } from "../sections/secrets.ts";
import { readSettings } from "../sections/shared.ts";
import { errorText, type Feature, type FeatureKit, payloadField } from "./kit.ts";

/** What the card on screen offers (`userInput` in the thread view's state). */
interface CardState {
  readonly active?: boolean;
  readonly signIn?: { readonly href: string } | null;
  readonly reference?: { readonly key: string; readonly held: CardReference | null } | null;
}

/**
 * The ways to answer a secret card other than typing: the page the user signs in on, and the
 * reference of a value a secret provider keeps (features/mc/orchestration/mcp-server.feature).
 */
export function createSecretCardFeature(kit: FeatureKit): Feature {
  const card = () => {
    const input = kit.state.get("userInput") as CardState | undefined;
    return input?.active === true ? input : null;
  };

  // The client may run on another machine than the screen, so the page is the terminal's to
  // open (the button is a link too); the key hands over the address, whole.
  const openSignIn = (href: string) => {
    if (kit.copy(href)) kit.status("Link copied: open it in your browser.", "success");
    else kit.status(href, "info");
  };

  const pickReference = async (key: string, held: CardReference | null) => {
    // The machine the agent runs on reads the reference: its providers are the ones to pick from.
    const { shell, detail } = kit.store.getState();
    const home = shell?.projects.find((project) => project.id === detail?.projectId)?.machineId;
    const machines = await kit.machines.read();
    const machine = machines.find((each) => each.id === home) ?? machines.find((m) => m.local);
    if (!machine) return kit.status("This thread's machine cannot be reached.", "error");
    const providers = secretProvidersOf((await readSettings(kit.client, machine)).settings);
    // Answered or closed meanwhile: nothing opens over what the user does now.
    if (card()?.reference?.key !== key) return;
    if (providers.length === 0)
      return kit.status(
        "No secret providers yet: add one on the Secrets page, or type the value.",
        "info",
      );
    const ask = (id: string) => {
      const provider = providers.find((each) => each.id === id)!;
      const label = printable(provider.label);
      kit.ask({
        label: `Reference in ${label}`,
        placeholder: "op://vault/item/field",
        ...(held?.provider === id ? { value: held.reference } : {}),
        onSubmit: (reference) =>
          kit.dispatch("userInput.reference.set", { key, provider: id, reference, label }),
      });
    };
    if (providers.length === 1) return ask(providers[0]!.id);
    kit.menu({
      title: "secret · provider",
      options: providers.map(({ id, kind, label }) => ({
        label: printable(label),
        description: secretKindName(kind),
        value: id,
      })),
      index: Math.max(
        0,
        providers.findIndex(({ id }) => id === held?.provider),
      ),
      onChoose: ask,
    });
  };

  return {
    commands: () => {
      const shown = card();
      return [
        ...(shown?.signIn
          ? [
              {
                id: "secretCard.signIn",
                title: "Open the secret card's sign-in page",
                keywords: "link browser copy address token",
                action: "userInput.signIn.open",
              },
            ]
          : []),
        ...(shown?.reference
          ? [
              {
                id: "secretCard.reference",
                title: "Answer the secret card from a secret provider…",
                keywords: "1password reference vault",
                action: "userInput.reference",
              },
            ]
          : []),
      ];
    },
    dispatch: (action, payload) => {
      const shown = card();
      switch (action) {
        case "userInput.signIn.open":
          if (!shown?.signIn) return false;
          openSignIn(shown.signIn.href);
          return true;
        case "userInput.reference": {
          if (!shown?.reference) return false;
          const { key, held } = shown.reference;
          void kit.track(
            pickReference(key, held).catch((error: unknown) =>
              kit.status(
                `The secret providers could not be read: ${printable(errorText(error))}`,
                "error",
              ),
            ),
          );
          return true;
        }
        // True for a paste the field cannot hold as it is; it takes any other itself.
        case "userInput.secret.paste": {
          const text = payloadField(payload, "text");
          if (!shown || typeof text !== "string" || !/[\r\n]/.test(text.trimEnd())) return false;
          kit.status(
            "Nothing was pasted: that is several lines, and a secret card takes one.",
            "warning",
          );
          return true;
        }
        default:
          return false;
      }
    },
  };
}

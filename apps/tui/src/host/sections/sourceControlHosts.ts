import { oneLine, plainLines } from "../../format.ts";
import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { referenceText, secretSourceRows } from "./providerEntries.ts";
import { type Json, object, type SecretReference, secretReferenceOf } from "./providerInstance.ts";
import { changeSettings, errorText, LOCAL, readSettings } from "./shared.ts";

/** What the settings say of one source control host: never its token, only that there is one. */
export interface HostSignIn {
  readonly host: string;
  readonly provider: string;
  /** The account of a Bitbucket API token; null for any other token. */
  readonly email: string | null;
  readonly token: "saved" | SecretReference | null;
  /** The settings hold something for it, if only its provider. */
  readonly saved: boolean;
}

/** A change to one host, as `SourceControlHostPatch`: a field left out stays, null clears it. */
interface HostPatch {
  readonly provider: string;
  readonly email?: string | null;
  readonly token: { readonly secret: SecretReference } | { readonly value: string };
}

/** A Bitbucket token is one of two kinds; every other host's is a "token". */
export type TokenKind = "token" | "access token" | "API token";

const BITBUCKET = "bitbucket.org";
/** The hosts listed before anything is saved for them. */
const USUAL = ["github.com", BITBUCKET];
/** What the MC can save a token for (`HalC2.SourceControl.HostTokens`). */
const SUPPORTED: Readonly<Record<string, string>> = { github: "GitHub", bitbucket: "Bitbucket" };

/** What `settings` hold for `host`. */
export function signInOf(settings: Json, host: string): HostSignIn {
  const hosts = object(settings.sourceControlHosts);
  const saved = Object.hasOwn(hosts, host);
  const entry = saved ? object(hosts[host]) : {};
  const token = object(entry.token);
  return {
    host,
    provider:
      typeof entry.provider === "string"
        ? entry.provider
        : host === BITBUCKET
          ? "bitbucket"
          : "github",
    email: typeof entry.email === "string" ? entry.email : null,
    token: secretReferenceOf(token.secret) ?? (token.valueRedacted === true ? "saved" : null),
    saved,
  };
}

/** The usual hosts, then the others something is saved for, by name. */
export function hostSignIns(settings: Json): HostSignIn[] {
  const others = Object.keys(object(settings.sourceControlHosts))
    .filter((host) => !USUAL.includes(host))
    .sort();
  return [...USUAL, ...others].map((host) => signInOf(settings, host));
}

/** The host name in what the user typed, which may be the address of a page on it. */
export const hostNameOf = (typed: string): string =>
  typed
    .trim()
    .toLowerCase()
    .replace(/^https?:\/\//, "")
    .replace(/[/?#].*$/, "");

const kindsOf = (signIn: HostSignIn): TokenKind[] =>
  signIn.provider === "bitbucket" ? ["access token", "API token"] : ["token"];

/** Which kind the saved token is: the MC signs in to Bitbucket with an API token by its email. */
const savedKind = (signIn: HostSignIn): TokenKind =>
  signIn.provider !== "bitbucket" ? "token" : signIn.email === null ? "access token" : "API token";

const tokenText = (settings: Json, token: HostSignIn["token"]) =>
  token === null
    ? "not set"
    : token === "saved"
      ? "saved, never shown"
      : referenceText(settings, token);

/** A host as it is drawn: its name is whatever the settings file says. */
const nameText = (host: string) => oneLine(plainLines(host));
const rowOf = (kind: TokenKind) => `host-${kind.replace(" ", "-")}`;
const titled = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);

/**
 * The tokens the MC signs in to source control hosts with (`sourceControlHosts`), on the
 * source control page: a row per host, and a page for the one chosen, where its token is
 * typed in, pointed at a secret provider, or removed with the rest of what is saved for the
 * host. A save names one host and leaves the others alone. `changed` hears of each save.
 */
export function sourceControlHosts(host: SectionHost, changed: () => void) {
  const { client } = host;
  let settings: Json | null = null;
  let error: string | null = null;
  // An MC without `sourceControlHostTokens` would write a token into its settings file.
  let keepsTokens = false;
  let secretRefs = false;
  let open: string | null = null;
  let picker: { readonly kind: TokenKind; readonly email: string | null } | null = null;
  let generation = 0;
  let stopFollowing: (() => void) | null = null;

  const capabilities = async () => {
    const config = (await client.getServerConfig()) as unknown as Json;
    return object(object(config.environment).capabilities);
  };

  const load = () => {
    const asked = ++generation;
    void host.track(
      Promise.all([capabilities(), readSettings(client, LOCAL)]).then(
        ([can, document]) => {
          if (asked !== generation) return;
          keepsTokens = can.sourceControlHostTokens === true;
          secretRefs = can.secretReferences === true;
          settings = document.settings;
          error = null;
          host.refresh();
        },
        (cause: unknown) => {
          if (asked !== generation) return;
          error = errorText(cause);
          host.refresh();
        },
      ),
    );
  };

  /** Sends the change of one host; `expected` refuses when the host is no longer as it was shown. */
  const write = async (name: string, patch: HostPatch | null, expected?: HostSignIn) => {
    // Asked again: the MC may have changed version since the page opened.
    if ((await capabilities()).sourceControlHostTokens !== true) {
      throw new Error("this MC is too old to keep a host's token; update it first");
    }
    await changeSettings(client, LOCAL, (current) => {
      if (expected && JSON.stringify(signInOf(current, name)) !== JSON.stringify(expected)) {
        throw new Error("it was changed from another client meanwhile");
      }
      // A host left out stays as it is, so only this one is named.
      return { ...current, sourceControlHosts: { [name]: patch } };
    });
  };

  const save = (signIn: HostSignIn, saving: Promise<void>, done: string, failed: string) =>
    void host.track(
      saving.then(
        () => {
          host.status(done);
          if (open === signIn.host) picker = null;
          load();
          changed();
        },
        (cause: unknown) => {
          host.status(`${failed}: ${errorText(cause)}`, "error");
          load();
        },
      ),
    );

  const saveToken = (
    signIn: HostSignIn,
    kind: TokenKind,
    email: string | null,
    token: HostPatch["token"],
  ) =>
    save(
      signIn,
      write(signIn.host, {
        provider: signIn.provider,
        ...(kind === "token" ? {} : { email }),
        token,
      }),
      `Saved the ${kind} for ${nameText(signIn.host)}.`,
      `Could not save the ${kind} for ${nameText(signIn.host)}`,
    );

  const typed = (signIn: HostSignIn, kind: TokenKind, email: string | null) => (text: string) => {
    if (text.trim() === "") host.status(`The ${kind} was not changed.`);
    else saveToken(signIn, kind, email, { value: text.trim() });
  };

  const choose = (signIn: HostSignIn, kind: TokenKind) => {
    const from = (email: string | null) => {
      if (!secretRefs) {
        host.ask(
          { label: `${titled(kind)} for ${nameText(signIn.host)}`, trim: false, secret: true },
          typed(signIn, kind, email),
        );
        return;
      }
      picker = { kind, email };
      host.refresh();
      const current = savedKind(signIn) === kind ? signIn.token : null;
      host.select(
        current !== null && current !== "saved" ? `source-${current.provider}` : "source-typed",
      );
    };
    if (kind !== "API token") from(null);
    else {
      host.ask(
        {
          label: "Email of the Atlassian account",
          value: signIn.email ?? "",
          placeholder: "you@example.com",
        },
        (email) => {
          if (email === "") host.status("An API token needs the email of its account.", "warning");
          else from(email);
        },
      );
    }
  };

  const remove = (signIn: HostSignIn) =>
    host.confirm(
      `Remove what is saved for ${nameText(signIn.host)}? Its token is forgotten, and the MC signs in with its environment or command-line tool again.`,
      () => {
        save(
          signIn,
          write(signIn.host, null, signIn),
          `Removed what was saved for ${nameText(signIn.host)}.`,
          `Could not remove what is saved for ${nameText(signIn.host)}`,
        );
      },
    );

  const pickerItems = (signIn: HostSignIn, { kind, email }: NonNullable<typeof picker>) => {
    const current = savedKind(signIn) === kind ? signIn.token : null;
    return secretSourceRows(host, settings ?? {}, {
      name: `${titled(kind)} for ${nameText(signIn.host)}`,
      current: current === "saved" ? null : current,
      typed: typed(signIn, kind, email),
      reference: (secret) => saveToken(signIn, kind, email, { secret }),
    });
  };

  const hostItems = (signIn: HostSignIn): SectionItem[] => {
    const supported = SUPPORTED[signIn.provider] !== undefined;
    const items: SectionItem[] = [{ kind: "heading", text: nameText(signIn.host) }];
    if (!supported) {
      items.push({
        kind: "note",
        text: `This MC does not know ${signIn.provider} hosts. What is saved for this one is kept.`,
      });
    } else if (signIn.token === null) {
      items.push({
        kind: "note",
        text: "No token is saved: the MC signs in with its environment or command-line tool.",
      });
    }
    for (const kind of supported ? kindsOf(signIn) : []) {
      const token = savedKind(signIn) === kind ? signIn.token : null;
      items.push({
        kind: "row",
        id: rowOf(kind),
        label: titled(kind),
        value: tokenText(settings ?? {}, token),
        ...(token === null ? {} : { tone: "success" as const }),
        run: () => choose(signIn, kind),
      });
    }
    if (signIn.saved) {
      items.push(
        { kind: "blank" },
        {
          kind: "row",
          id: "host-remove",
          label: "Remove this host's settings",
          run: () => remove(signIn),
        },
      );
    }
    return items;
  };

  const show = (name: string) => {
    open = name;
    picker = null;
    host.refresh();
  };

  const add = () =>
    host.ask(
      { label: "GitHub Enterprise server", placeholder: "github.example.com" },
      (address) => {
        const name = hostNameOf(address);
        if (name !== "") show(name);
      },
    );

  return {
    open: () => {
      settings = null;
      error = null;
      open = null;
      picker = null;
      stopFollowing?.();
      // Another client may save a host while the page is open.
      stopFollowing = client.subscribeServerSettings?.(load) ?? null;
      load();
    },
    close: () => {
      generation += 1;
      stopFollowing?.();
      stopFollowing = null;
    },
    /** The rows under the tools: each host, and what its token is. */
    rows: (): SectionItem[] => {
      const items: SectionItem[] = [{ kind: "heading", text: "Tokens for hosts" }];
      if (error !== null) {
        items.push({ kind: "note", text: `Could not read them: ${error}`, tone: "error" });
      } else if (settings === null) {
        items.push({ kind: "note", text: "Reading what is saved…" });
      } else if (!keepsTokens) {
        items.push({
          kind: "note",
          text: "This MC is too old to keep a host's token. Update it to save one here.",
        });
      } else {
        for (const signIn of hostSignIns(settings)) {
          items.push({
            kind: "row",
            id: `host:${signIn.host}`,
            label: nameText(signIn.host),
            value: tokenText(settings, signIn.token),
            ...(signIn.token === null ? {} : { tone: "success" as const }),
            run: () => show(signIn.host),
          });
        }
        items.push({
          kind: "row",
          id: "host-add",
          label: "Add a GitHub Enterprise server…",
          run: add,
        });
      }
      return items;
    },
    /** The page of the host chosen; null while the list shows. */
    page: (): SectionItem[] | null => {
      if (open === null || settings === null) return null;
      const signIn = signInOf(settings, open);
      return picker === null ? hostItems(signIn) : pickerItems(signIn, picker);
    },
    back: () => {
      if (picker !== null) {
        const row = rowOf(picker.kind);
        picker = null;
        host.refresh();
        host.select(row);
        return true;
      }
      if (open === null) return false;
      const row = `host:${open}`;
      open = null;
      host.refresh();
      host.select(row);
      return true;
    },
  };
}

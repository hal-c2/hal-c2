// @effect-diagnostics globalErrorInEffectCatch:off globalErrorInEffectFailure:off - an EnvironmentError is thrown on to the caller as is.
import type { EnvironmentMachineKind } from "@hal-c2/contracts";
import * as Effect from "effect/Effect";

import type { TuiOptions } from "./connection.ts";
import {
  EnvironmentError,
  findLocalMc,
  findMc,
  forgetSessions,
  LaunchError,
  learnRoutes,
  type Io,
  type McTarget,
  pairWithEnvironment,
  type PairingInput,
  readRuntimeRecord,
  readSavedSessions,
  type SavedSession,
  savedRoutes,
  signIn,
} from "./mcDiscovery.ts";
import { type LearnedRoute, routeRank, walkRoutes } from "./routes.ts";
import { hostedHere, loopbackHost } from "./thisMachine.ts";

// The environments this terminal client can connect to: the MC on this machine
// and the ones it paired with. One is connected at a time; the others are only
// asked something when `reach` is called for them.

/** How the client gets to an environment. `ssh`: through a port forwarded to this machine. */
export type EnvironmentRoute = "thisMachine" | "link" | "ssh";

export interface KnownEnvironment {
  /** Names it in the calls below, until the next `list`. */
  readonly key: string;
  readonly label: string;
  readonly origin: string;
  readonly route: EnvironmentRoute;
  readonly machine: EnvironmentMachineKind | undefined;
  /** The one the client is connected to. */
  readonly current: boolean;
  /** It can be forgotten: it was paired, and is not the current one. */
  readonly removable: boolean;
  /** It was paired and said who it is, so another address can be added to it. */
  readonly extendable: boolean;
  /** Where else it is tried: the addresses it reported that its session may be used at. */
  readonly learned: ReadonlyArray<LearnedRoute>;
  /** Every address it is known at, `origin` too. */
  readonly origins: ReadonlyArray<string>;
}

export interface Environments {
  /** Every known environment, this machine's first. Reads files only. */
  readonly list: () => Promise<KnownEnvironment[]>;
  /** Signs in to one without connecting to it; rejects with an `EnvironmentError` saying why not. */
  readonly reach: (key: string) => Promise<McTarget>;
  /**
   * Pairs and saves the session. The environment in use stays the current one.
   * With `addTo`, a listed environment's key, the address becomes one of its own.
   */
  readonly pair: (input: PairingInput, addTo?: string) => Promise<McTarget>;
  readonly remove: (key: string) => void;
  /** Connects the client to a target `reach` or `pair` gave, leaving the current environment. */
  readonly open: (target: McTarget) => void;
}

/**
 * What a connection to a paired environment knows of its other addresses, for `connectTui`:
 * where to look for it, and the ones it reports, which are kept for the next time.
 * This machine's own MC is only reached here, with the token in its files.
 */
export function savedAddresses(
  target: McTarget,
  options: Pick<Parameters<typeof createEnvironments>[0], "credentialsPath" | "onTailnet">,
): Pick<TuiOptions, "routes" | "onEndpoints"> {
  if (target.local) return {};
  const routes = () =>
    savedRoutes(options.credentialsPath, target.environmentId, options.onTailnet);
  return {
    routes,
    // A session that was replaced meanwhile says nothing of the one that took its place.
    onEndpoints: ({ origin, bearerToken }, endpoints) => {
      const over = routes().find(
        (route) => route.origin === origin && route.bearerToken === bearerToken,
      );
      if (over !== undefined) learnRoutes(options.credentialsPath, over, endpoints);
    },
  };
}

interface Address extends Partial<SavedSession> {
  readonly origin: string;
  readonly local: boolean;
}

/** `EnvironmentError.problem`s that say more than "nothing answered" when addresses fail differently. */
const tells = (error: unknown) =>
  !(error instanceof EnvironmentError) || error.problem !== "unreachable";

const isPaired = (addresses: ReadonlyArray<Address>) =>
  addresses.some((address) => address.pairedAt !== undefined);
/** Whether another address can be added: this machine's own MC is reached without pairing, at one. */
const extendable = (addresses: ReadonlyArray<Address>) =>
  isPaired(addresses) && addresses.some((address) => address.environmentId !== undefined);

export function createEnvironments(
  options: {
    /** The state and data dirs of the MC on this machine. */
    readonly dirs: { state: string; data: string };
    readonly credentialsPath: string;
    readonly current: () => McTarget;
    readonly open: (target: McTarget) => void;
    readonly thisMachineId: () => Promise<string | null>;
    readonly isAlive?: (pid: number) => boolean;
    /** Whether this machine is on a tailnet; asked of its network interfaces by default. */
    readonly onTailnet?: () => boolean;
  } & Io,
): Environments {
  // What this machine's MC last said about itself, by origin; its sessions are not saved.
  const seen = new Map<string, McTarget>([[options.current().origin, options.current()]]);

  /** The addresses of each environment, one entry per environment however many it has. */
  const known = (): Map<string, Address[]> => {
    const current = options.current();
    seen.set(current.origin, current);
    const saved = readSavedSessions(options.credentialsPath);
    const record = readRuntimeRecord(options.dirs);
    const addresses: Address[] = [
      ...(record ? [{ ...seen.get(record.origin), origin: record.origin, local: true }] : []),
      ...Object.entries(saved)
        .map(([origin, session]) => ({ ...session, origin, local: false }))
        .sort((a, b) => b.pairedAt.localeCompare(a.pairedAt)),
      // A local MC that stopped, or a session another client removed, is still where we are.
      current,
    ];
    const ids = new Map(
      addresses.flatMap((at) => (at.environmentId ? [[at.origin, at.environmentId]] : [])),
    );
    const environments = new Map<string, Address[]>();
    for (const address of addresses) {
      const key = ids.get(address.origin) ?? address.origin;
      const group = environments.get(key) ?? [];
      if (!group.some((at) => at.origin === address.origin)) group.push(address);
      environments.set(key, group);
    }
    return environments;
  };

  const learnedOf = (addresses: ReadonlyArray<Address>) => {
    const id = addresses.find((address) => address.environmentId !== undefined)?.environmentId;
    if (id === undefined) return [];
    return savedRoutes(options.credentialsPath, id, options.onTailnet).flatMap((route) =>
      route.kind === undefined ? [] : [{ ...route, kind: route.kind }],
    );
  };

  const routeOf = ({ origin, machineId }: Address, ours: string | null): EnvironmentRoute => {
    if (hostedHere({ ours, theirs: machineId, own: true, origin })) return "thisMachine";
    return loopbackHost(new URL(origin).hostname) ? "ssh" : "link";
  };

  return {
    list: async () => {
      const ours = await options.thisMachineId();
      const at = options.current();
      const listed = [...known()].map(([key, addresses]): KnownEnvironment => {
        const named = addresses.find((address) => address.label !== undefined);
        const routes = addresses.map((address) => routeOf(address, ours));
        const current = addresses.some(
          (address) => address.origin === at.origin || address.environmentId === at.environmentId,
        );
        const shown = (current && addresses.find((a) => a.origin === at.origin)) || addresses[0]!;
        const route = routes.includes("thisMachine") ? "thisMachine" : routeOf(shown, ours);
        const learned = learnedOf(addresses);
        return {
          key,
          label: named?.label ?? (route === "thisMachine" ? "This machine" : shown.origin),
          origin: shown.origin,
          route,
          machine: addresses.find((address) => address.machine !== undefined)?.machine,
          current,
          removable: !current && isPaired(addresses),
          extendable: extendable(addresses),
          origins: [...addresses, ...learned].map(({ origin }) => origin),
          learned: learned
            .filter(({ origin }) => origin !== shown.origin)
            .map(({ origin, kind }) => ({ origin, kind })),
        };
      });
      const rank = (environment: KnownEnvironment) => (environment.route === "thisMachine" ? 0 : 1);
      return listed.sort((a, b) => rank(a) - rank(b) || a.label.localeCompare(b.label));
    },
    reach: async (key) => {
      const addresses = known().get(key);
      if (!addresses) throw new EnvironmentError("unpaired", "That environment was removed.");
      const own = addresses.map(({ origin, local }) => ({
        origin,
        paired: origin,
        local,
        rank: routeRank(origin),
      }));
      const learned = learnedOf(addresses)
        .filter((route) => !addresses.some(({ origin }) => origin === route.origin))
        .map((route) => ({ ...route, local: false }));
      const routes = [...own, ...learned].sort((a, b) => a.rank - b.rank);
      const attempt = <A>(work: () => Promise<A>) =>
        Effect.tryPromise({
          try: work,
          catch: (error) => (error instanceof LaunchError ? error : new LaunchError(String(error))),
        });
      const walked = await Effect.runPromise(
        Effect.result(
          walkRoutes(routes, {
            probe: ({ origin, local }) =>
              attempt(() => (local ? findLocalMc(options) : findMc([origin], options))),
            use: ({ paired, local }, mc) =>
              attempt(async () => (local ? mc : signIn(mc, paired, options))),
            ends: (error) =>
              error instanceof EnvironmentError &&
              error.problem === "incompatible" &&
              error.environmentId === key,
          }),
        ),
      );
      if (walked._tag === "Failure") {
        const errors = walked.failure.map(({ error }) => error);
        throw errors.find(tells) ?? errors[0];
      }
      if (walked.success.local) seen.set(walked.success.origin, walked.success);
      return walked.success;
    },
    pair: (pair, addTo) =>
      pairWithEnvironment({
        ...options,
        pair,
        // An extendable environment is listed under its id.
        ...(addTo === undefined ? {} : { addTo }),
        knownAt: (id) => {
          const addresses = known().get(id) ?? [];
          return {
            origins: addresses.map((address) => address.origin),
            extendable: extendable(addresses),
          };
        },
      }),
    remove: (key) =>
      forgetSessions(
        options.credentialsPath,
        (known().get(key) ?? []).map((address) => address.origin),
      ),
    open: options.open,
  };
}

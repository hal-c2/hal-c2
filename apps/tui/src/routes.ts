// @effect-diagnostics nodeBuiltinImport:off - the Bun entry decides where a credential may go.
/**
 * The addresses one environment is reached at: which of those its MC reports may be
 * used with a session the client has, and in what order they are tried.
 */
import * as NodeNet from "node:net";
import * as NodeOS from "node:os";

import type { ServerDirectEndpoint } from "@hal-c2/contracts";
import * as Effect from "effect/Effect";
import * as Exit from "effect/Exit";
import * as Queue from "effect/Queue";
import * as Scope from "effect/Scope";

import { loopbackHost } from "./thisMachine.ts";

/** An address and the session that signs in there. */
export interface McAddress {
  /** `http(s)://host:port`, no trailing slash. */
  readonly origin: string;
  readonly bearerToken: string;
}

const subnets = (...cidrs: ReadonlyArray<string>) => {
  const list = new NodeNet.BlockList();
  for (const cidr of cidrs) {
    const [net, prefix] = cidr.split("/") as [string, string];
    list.addSubnet(net, Number(prefix), NodeNet.isIPv6(net) ? "ipv6" : "ipv4");
  }
  return (ip: string) => list.check(ip, NodeNet.isIPv6(ip) ? "ipv6" : "ipv4");
};

/** Tailscale's ranges. The IPv4 one is also carrier NAT's and other VPNs', so it proves nothing. */
const inTailnetRange = subnets("100.64.0.0/10", "fd7a:115c:a1e0::/48");
const inTailscaleIpv6 = subnets("fd7a:115c:a1e0::/48");
const isPrivate = subnets(
  "10.0.0.0/8",
  "172.16.0.0/12",
  "192.168.0.0/16",
  "169.254.0.0/16",
  "fc00::/7",
  "fe80::/10",
);

/**
 * The IP address a URL's hostname is, null for a name. An IPv4 address inside an IPv6
 * one, which a URL writes in hex (`[::ffff:c0a8:114]`), is that IPv4 address.
 */
function ipOf(hostname: string): string | null {
  const bare = hostname.replace(/^\[(.*)\]$/, "$1");
  const mapped = /^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/.exec(bare);
  if (mapped) {
    const [high, low] = [Number.parseInt(mapped[1]!, 16), Number.parseInt(mapped[2]!, 16)];
    return [high >> 8, high & 255, low >> 8, low & 255].join(".");
  }
  return NodeNet.isIP(bare) === 0 ? null : bare;
}

/** An address the client found by asking an environment it was connected to. */
export interface LearnedRoute {
  readonly origin: string;
  readonly kind: ServerDirectEndpoint["kind"];
}

/**
 * A reported address as a route, or null when it is not plainly what the report says:
 * only `http://<IP address>:<port>` of the network it names. A host name is none, as it can
 * resolve to anything by the time the credential is sent.
 */
function plainRoute({ httpBaseUrl, kind }: ServerDirectEndpoint): LearnedRoute | null {
  if (!URL.canParse(httpBaseUrl)) return null;
  const url = new URL(httpBaseUrl);
  const extras = url.username + url.password + url.search + url.hash;
  if (url.protocol !== "http:" || extras !== "" || url.pathname !== "/") return null;
  const ip = ipOf(url.hostname);
  if (ip === null) return null;
  const holds = kind === "tailnet" ? inTailnetRange(ip) : isPrivate(ip) || inTailnetRange(ip);
  return holds ? { origin: url.origin, kind } : null;
}

/**
 * The route the session paired at `paired` may also be used at, or null for none.
 *
 * Every reported address is plain HTTP. On the tailnet that is encrypted all the same. On
 * the local network it is not, so only a session that already goes over one in the clear
 * is lent there; one paired over HTTPS, loopback or the tailnet, or at a name (whose
 * network is not known), is not. No session is lent to loopback or the internet.
 */
export function lentRoute(paired: string, reported: ServerDirectEndpoint): LearnedRoute | null {
  const route = plainRoute(reported);
  if (route === null || route.kind === "tailnet") return route;
  const { protocol, hostname } = new URL(paired);
  const ip = ipOf(hostname);
  const inTheClear = protocol === "http:" && ip !== null && isPrivate(ip) && !inTailnetRange(ip);
  return inTheClear ? route : null;
}

/**
 * Whether this machine is on a tailnet now. Off one, its addresses lead to whoever has them
 * at the internet provider, in the clear, so only an interface that is Tailscale's counts: by
 * its name on Linux and Windows, and on macOS, where it is a `utun` as any VPN's is, by its
 * address in Tailscale's own IPv6 range. That range proves nothing on other interfaces, as
 * the router of a local network can hand out addresses in it.
 */
export const onTailnet = (
  interfaces: Readonly<
    Record<string, ReadonlyArray<{ readonly address: string }> | undefined>
  > = NodeOS.networkInterfaces(),
): boolean =>
  Object.entries(interfaces).some(([name, addresses = []]) => {
    const proof = /^tailscale/i.test(name)
      ? inTailnetRange
      : /^utun\d/.test(name)
        ? inTailscaleIpv6
        : () => false;
    return addresses.some(({ address }) => proof(address));
  });

/** How near an address is, the nearest first: this machine, the local network, the tailnet, others. */
export function routeRank(origin: string, kind?: LearnedRoute["kind"]): number {
  const { hostname } = new URL(origin);
  if (loopbackHost(hostname)) return 0;
  if (kind !== undefined) return kind === "lan" ? 1 : 2;
  const ip = ipOf(hostname);
  if (ip === null ? hostname.endsWith(".ts.net") : inTailnetRange(ip)) return 2;
  const local = ip === null ? /^[^.]+$|\.local$/.test(hostname) : isPrivate(ip);
  return local ? 1 : 3;
}

/** How long a nearer address may be silent before a farther one that answered is taken. */
export const HEAD_START_MS = 500;

/** Why each address was not used, in the order they were given. */
export type WalkFailure<R, E> = ReadonlyArray<{ readonly route: R; readonly error: E }>;

/**
 * Uses the best of `routes`, given best first. All are probed at once; one that answered is
 * used when those before it have failed or their head start is over, so a dead address holds
 * nothing up, and those that answered are used before any that is still silent. `ends` says
 * that a failure is the environment's own, which another address would not change.
 * `soonAgain` says that an address used in vain is worth another try soon: the walk then ends
 * without waiting for those still silent after the head start, which `failures` leaves out.
 */
export const walkRoutes = <R, P, A, E, S>(
  routes: ReadonlyArray<R>,
  options: {
    readonly probe: (route: R) => Effect.Effect<P, E>;
    readonly use: (route: R, probed: P) => Effect.Effect<A, E, S>;
    readonly ends?: (error: E) => boolean;
    readonly soonAgain?: (error: E) => boolean;
  },
): Effect.Effect<A, WalkFailure<R, E>, S> =>
  Effect.gen(function* () {
    const probing = yield* Scope.make();
    const news = yield* Queue.unbounded<"headStartOver" | [number, Exit.Exit<P, E>]>();
    const silent = new Set(routes.keys());
    const answered = new Map<number, P>();
    const failed = new Map<number, E>();
    const failures = () =>
      [...failed]
        .sort(([a], [b]) => a - b)
        .map(([index, error]) => ({ route: routes[index] as R, error }));

    const walk = Effect.gen(function* () {
      for (const [index, route] of routes.entries()) {
        yield* Effect.exit(options.probe(route)).pipe(
          Effect.flatMap((exit) => Queue.offer(news, [index, exit])),
          Effect.forkIn(probing),
        );
      }
      if (routes.length > 1) {
        yield* Effect.sleep(HEAD_START_MS).pipe(
          Effect.andThen(Queue.offer(news, "headStartOver")),
          Effect.forkIn(probing),
        );
      }
      let headStart = true;
      let leavesSilent = false;
      for (;;) {
        const best = Math.min(...answered.keys());
        const ready = answered.size > 0 && !(headStart && [...silent].some((at) => at < best));
        if (ready) {
          const probed = answered.get(best)!;
          answered.delete(best);
          const used = yield* Effect.result(options.use(routes[best]!, probed));
          if (used._tag === "Success") return used.success;
          failed.set(best, used.failure);
          if (options.ends?.(used.failure)) return yield* Effect.fail(failures());
          leavesSilent ||= options.soonAgain?.(used.failure) === true;
        } else if (silent.size === 0 || (leavesSilent && !headStart && answered.size === 0)) {
          return yield* Effect.fail(failures());
        }
        // After a try, what was heard meanwhile; otherwise there is only waiting left.
        const heard = ready ? yield* Queue.clear(news) : yield* Queue.takeAll(news);
        for (const item of heard) {
          if (item === "headStartOver") {
            headStart = false;
            continue;
          }
          const [index, exit] = item;
          silent.delete(index);
          if (Exit.isSuccess(exit)) {
            answered.set(index, exit.value);
            continue;
          }
          const error = yield* Effect.flip(Effect.failCause(exit.cause));
          failed.set(index, error);
          if (options.ends?.(error)) return yield* Effect.fail(failures());
        }
      }
    });
    return yield* walk.pipe(Effect.ensuring(Scope.close(probing, Exit.void)));
  });

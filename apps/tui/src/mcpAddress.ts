import { routeRank } from "./routes.ts";

/** Where the MC at `origin` serves its tools to agents outside HAL-C2. It holds no credential. */
export const mcpAddress = (origin: string): string => `${origin}/mcp`;

/**
 * Which of an environment's addresses to give an agent while none is known to answer: an
 * encrypted one before a plain one, as the agent sends its credential there, then the nearest.
 */
export const firstRanked = (origins: ReadonlyArray<string>): string => {
  const plain = (origin: string) => Number(!origin.startsWith("https:"));
  return origins.toSorted((a, b) => plain(a) - plain(b) || routeRank(a) - routeRank(b))[0]!;
};

/** Quoted for a shell: an address can have characters a shell acts on, as an IPv6 one's brackets. */
const quoted = (word: string) => `'${word.replaceAll("'", "'\\''")}'`;

/** An example of adding the MCP server of the environment `label` to an agent. */
export function mcpCommand(label: string, origin: string): string {
  const name = label.toLowerCase().match(/[a-z0-9]+/g) ?? [];
  return [
    `claude mcp add --transport http ${["hal-c2", ...name].join("-")} ${quoted(mcpAddress(origin))}`,
    `--header "Authorization: Bearer <credential>"`,
  ].join(" ");
}

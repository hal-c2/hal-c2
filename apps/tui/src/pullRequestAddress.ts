import type { PullRequestLinkTarget } from "./featureClient.ts";

/** Where each host's address turns from the repository's name to the pull request's number. */
const ADDRESS =
  /^\/([^/]+(?:\/[^/]+)+?)\/(?:-\/merge_requests|pulls?|pull-requests|pullrequest)\/([1-9]\d{0,8})(?:\/|$)/u;

/**
 * The pull request a web address names, its repository as the address spells it: the MC has the
 * one spelling a repository goes by, and knows the hosts. Null for any other address. What
 * follows the number (a tab, a comment) and an account written into the address are left out.
 */
export function pullRequestAt(address: string): PullRequestLinkTarget | null {
  const url = URL.parse(address.trim());
  if (!url || !/^https?:$/u.test(url.protocol)) return null;
  const found = ADDRESS.exec(url.pathname);
  if (!found) return null;
  const end = found[0].replace(/\/$/u, "");
  return {
    host: url.hostname,
    repository: found[1]!,
    number: Number(found[2]),
    url: `${url.origin}${end}`,
  };
}

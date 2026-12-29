/** Longer than any host makes the address of a commit. */
const MAX_CHARS = 4096;
const HASH_PART = /[/=][0-9a-f]{7,64}(?=[/?#&]|$)/i;

/**
 * Whether a web address has a part that reads as a commit's hash, so that it is worth asking the
 * MC what it is of (`review.getCommitLink`). Which hosts there are, and how each writes a
 * commit's address, is the MC's to know.
 */
export const mayNameCommit = (url: string): boolean =>
  url.length <= MAX_CHARS && /^https?:\/\//i.test(url) && HASH_PART.test(url);

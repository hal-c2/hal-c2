/**
 * The mark a pull request's number is written with, going by its link: GitLab calls
 * them merge requests and writes `!12`, everyone else `#12`. The MC and the QML
 * bricks' linkNames.js keep the same rule.
 */
export const sigil = (url: string | null | undefined): "!" | "#" =>
  /\/-\/merge_requests\/\d+(?:[/?#]|$)/u.test(url ?? "") ? "!" : "#";

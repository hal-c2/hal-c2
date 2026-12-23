.pragma library

// How a pull request link is written, as the MC names it
// (HalC2.Projection.PullRequests.name): GitLab writes a merge request `!12`,
// every other host `#12`. A GitLab, self-managed or not, is known by the link.

function sigil(url) {
    return /\/-\/merge_requests\/\d+(?:[\/?#]|$)/.test(url ?? "") ? "!" : "#";
}

// The repository and number together: `acme/app!12`, or `acme/app #12`.
function named(url, repository, number) {
    const mark = sigil(url);
    return repository + (mark === "!" ? "" : " ") + mark + number;
}

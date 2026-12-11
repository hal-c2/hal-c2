.pragma library

// Wikilinks and page links in Space blocks, shared by desktop (SpaceBlock) and
// phone (SpaceBlockRow). Matches the MC's HalC2.Space.Links parser so code
// spans, fenced code and escaped brackets are never drawn as links.

// `source` with its fenced code, inline code spans and escaped brackets
// blanked, everything else where it was, as the MC's HalC2.Space.Links reads
// it: a span opens and closes on whole runs of backticks of one length, may
// run over lines, and a `[` after an odd run of backslashes is text.
function withoutCode(source) {
    let fence = "";
    const lines = source.split("\n").map(line => {
        if (fence === "") {
            const opened = /^[\t\v\f\r ]{0,3}(`{3,}|~{3,})/.exec(line);
            if (opened === null)
                return line;
            fence = opened[1];
        } else if (new RegExp("^[\\t\\v\\f\\r ]{0,3}" + fence[0] + "{" + fence.length + ",}[\\t\\v\\f\\r ]*$").test(line)) {
            fence = "";
        }
        return " ".repeat(line.length);
    });
    return lines.join("\n")
        .replace(/(^|[^`])(`+)(?!`)[\s\S]*?[^`]\2(?!`)/g, (code, before) => before + " ".repeat(code.length - before.length))
        .replace(/\\+\[/g, run => run.length % 2 === 0 ? "\\".repeat(run.length - 2) + "  " : run);
}

// Draws [[Title]] and [[Title|label]] outside code as links that open the
// page of that title.
function renderWikilinks(source) {
    if (!source || source.indexOf("[[") < 0)
        return source;
    const wikilink = /\[\[([^\]|\r\n]+)(?:\|([^\]\r\n]*))?\]\]/g;
    const masked = withoutCode(source);
    let drawn = "";
    let from = 0;
    for (let found = wikilink.exec(masked); found !== null; found = wikilink.exec(masked)) {
        const title = found[1].trim();
        if (title.length === 0)
            continue;
        const label = (found[2] ?? "").trim() || title;
        drawn += source.slice(from, found.index) + "[" + label + "](hal-c2-space-wiki://" + encodeURIComponent(title) + ")";
        from = found.index + found[0].length;
    }
    return drawn + source.slice(from);
}

// The link a drawn block opens: a wikilink, a `#pageId` page link, the web,
// mail and the app's own. A path or an in-page anchor (`#setup`, not a page
// id's shape) is text to edit.
function openable(link) {
    if (!link)
        return "";
    if (/^hal-c2-space-wiki:\/\//i.test(link))
        return link;
    if (/^#[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(link))
        return link;
    return /^(https?|mailto|hal-c2):/i.test(link) ? link : "";
}

// Parses an openable link into `{ kind: "page", targetPageId, targetTitle }` or
// `{ kind: "external", url }`, or null when empty.
function parseTarget(target) {
    if (!target || target.length === 0)
        return null;
    if (target.startsWith("hal-c2-space-wiki://")) {
        return {
            kind: "page",
            targetPageId: "",
            targetTitle: decodeURIComponent(target.slice("hal-c2-space-wiki://".length))
        };
    }
    if (target.startsWith("#")) {
        return {
            kind: "page",
            targetPageId: target.slice(1),
            targetTitle: ""
        };
    }
    return { kind: "external", url: target };
}

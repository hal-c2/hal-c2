.pragma library

// A message's drawn text for find in thread: the texts of its TextEdits as
// one, and back from a place in it to the edits it is in (FindMarks,
// Timeline).

// {text, parts: [{edit, start, length}]}: `above` and the texts of `edits`,
// a line each. Only the edits' have a part. The word joiners js/markdown.js
// put in are left as marks, which nothing is told apart by: a joiner the
// message has counts, as it does in the MC's search.
function drawn(above, edits) {
    const lines = above.length > 0 ? [above] : [];
    const parts = [];
    let start = above.length > 0 ? above.length + 1 : 0;
    for (const edit of edits) {
        const text = withoutHeld(edit.getText(0, edit.length), edit.html ?? "");
        parts.push({
            edit: edit,
            start: start,
            length: text.length
        });
        lines.push(text);
        start += text.length + 1;
    }
    return {
        text: lines.join("\n"),
        parts: parts
    };
}

// `text`, drawn from `html`, with a combining grapheme joiner, as long, in
// place of each word joiner written there as markdown.js's JOINER.
function withoutHeld(text, html) {
    if (!text.includes("\u2060"))
        return text;
    const held = (html.match(/<[^>]*>|&#8288;|\u2060/g) ?? []).filter(part => part[0] !== "<").map(part => part !== "\u2060");
    let at = 0;
    return text.replace(/\u2060/g, joiner => held[at++] ? "\u034f" : joiner);
}

// Where a match {start, length} of the text is drawn: [{edit, x, y, width,
// height}], one for each line it is on.
function boxes(parts, match) {
    const found = [];
    const end = match.start + match.length;
    for (const part of parts) {
        const from = Math.max(match.start, part.start) - part.start;
        const to = Math.min(end, part.start + part.length) - part.start;
        if (from < to)
            lines(part.edit, from, to, found);
    }
    return found;
}

function lines(edit, from, to, found) {
    const first = edit.positionToRectangle(from);
    const last = edit.positionToRectangle(to);
    const add = (left, right, line) => found.push({
            edit: edit,
            x: Math.min(left, right),
            y: line.y,
            width: Math.abs(right - left),
            height: line.height
        });
    if (Math.abs(first.y - last.y) < 1) {
        add(first.x, last.x, first);
        return;
    }
    let line = first;
    let before = first;
    for (let at = from + 1; at <= to; ++at) {
        const here = edit.positionToRectangle(at);
        if (Math.abs(here.y - line.y) >= 1) {
            // The caret after a line's last letter is on the next line.
            add(line.x, Math.min(edit.width, before.x + before.height / 2), line);
            line = here;
        }
        before = here;
    }
    if (before.x !== line.x)
        add(line.x, before.x, line);
}

// The place in the text of the first line that is not above `y` of `item`.
function lineAt(drawing, item, y) {
    for (const part of drawing.parts) {
        const inside = y - item.mapFromItem(part.edit, 0, 0).y;
        if (inside >= part.edit.height)
            continue;
        if (inside <= 0)
            return part.start;
        const at = part.edit.positionAt(0, inside);
        const line = part.edit.positionToRectangle(at);
        if (line.y >= inside)
            return part.start + at;
        const next = part.edit.positionAt(0, line.y + line.height + 1);
        return part.start + (next > at ? next : part.length);
    }
    return drawing.text.length;
}

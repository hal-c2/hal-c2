// Run from a hal-c2 checkout:
//   ljos test packages/qml/HalC2/Bricks/test/tst_markdownWindowsPaths.qml
import QtQuick
import QtTest
import "../js/markdown.js" as Markdown

// Windows paths in a reply's Markdown (features/timeline/markdown.feature):
// their backslashes are separators, not escapes, in text and in link and
// image destinations, and a one-letter scheme is a drive only before one.
TestCase {
    name: "MarkdownWindowsPaths"

    // The prose HTML of a reply, all of it.
    function html(text) {
        return Markdown.segments(text, {}).map(s => s.html).join("");
    }

    // The links' hrefs, as the brick hands them on (the HTML decoded once).
    function hrefs(text) {
        const out = [];
        const re = /<a href="([^"]*)">/g;
        let match;
        while ((match = re.exec(html(text))) !== null)
            out.push(match[1].replace(/&quot;/g, "\"").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&"));
        return out;
    }

    // The text a reader sees, tags dropped and the HTML decoded once.
    function shown(text) {
        return html(text).replace(/<[^>]*>/g, "").replace(/\u0001[TB]\u0001/g, "").replace(/&quot;/g, "\"").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
    }

    function test_text_keeps_backslashes_data() {
        return [
            { tag: "dot after a separator", text: "Look in C:\\Users\\me\\.t3\\data", shown: "Look in C:\\Users\\me\\.t3\\data" },
            { tag: "punctuation at the first separator", text: "Open C:\\a\\_b", shown: "Open C:\\a\\_b" },
            { tag: "network path", text: "Open \\\\server\\share\\_b now", shown: "Open \\\\server\\share\\_b now" },
            { tag: "escapes elsewhere", text: "A \\*literal\\* star", shown: "A *literal* star" }
        ];
    }
    function test_text_keeps_backslashes(data) {
        compare(shown(data.text), data.shown);
    }

    function test_destinations_keep_separators_data() {
        return [
            { tag: "image", text: "![shot](C:\\Users\\me\\.t3\\shot.png)", href: "C:\\Users\\me\\.t3\\shot.png" },
            { tag: "link", text: "[shot](C:\\Users\\me\\shot.png)", href: "C:\\Users\\me\\shot.png" },
            { tag: "ampersand", text: "[shot](<C:\\R&D folder\\.t3\\shot.png>)", href: "C:\\R&D folder\\.t3\\shot.png" },
            { tag: "reference decodes", text: "![shot](<C:\\R&amp;D folder\\.t3\\shot.png>)", href: "C:\\R&D folder\\.t3\\shot.png" },
            { tag: "reference decodes once", text: "[x](<C:\\R&amp;amp;D\\a.png>)", href: "C:\\R&amp;D\\a.png" },
            { tag: "definition", text: "[shot][s]\n\n[s]: C:\\Users\\me\\.t3\\shot.png", href: "C:\\Users\\me\\.t3\\shot.png" },
            { tag: "forward slashes", text: "[x](C:/work/a.ts)", href: "C:/work/a.ts" },
            { tag: "escapes elsewhere", text: "[x](src/a\\_b.ts)", href: "src/a_b.ts" },
            { tag: "references elsewhere", text: "[x](docs/R&amp;D.md)", href: "docs/R&D.md" },
            { tag: "escaped ampersand stays literal", text: "[x](a\\&amp;b)", href: "a&amp;b" },
            { tag: "escaped ampersand before named references", text: "[x](/f\\&ouml;\\&auml;)", href: "/f&ouml;&auml;" },
            { tag: "escaped ampersand on a drive path", text: "[x](<C:\\R\\&amp;D\\a.png>)", href: "C:\\R\\&amp;D\\a.png" }
        ];
    }
    function test_destinations_keep_separators(data) {
        compare(hrefs(data.text), [data.href]);
    }

    // Upstream #24006: `d:alert(1)` is no file on drive D.
    function test_one_letter_scheme_is_no_link() {
        compare(hrefs("[run](d:alert(1))"), []);
        compare(shown("[run](d:alert(1))"), "run");
        compare(hrefs("[x](C:\\work\\a.ts)"), ["C:\\work\\a.ts"]);
        compare(hrefs("[x](javascript&#58;alert(1))"), []);
    }
}

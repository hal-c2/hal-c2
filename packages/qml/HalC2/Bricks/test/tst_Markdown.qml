// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_Markdown.qml
import QtQuick
import QtTest
import "../js/findText.js" as FindText
import HalC2.Bricks

Item {
    id: test

    width: 600
    height: 400

    Markdown {
        id: markdown

        width: parent.width
    }

    TestCase {
        name: "Markdown"
        when: windowShown

        function find(item, name) {
            if (item.objectName === name)
                return item;
            for (const child of item.children) {
                const found = find(child, name);
                if (found)
                    return found;
            }
            return null;
        }

        // The words a person reads, without the markup or the joiners inline
        // code is drawn with, and again as a reply streams in.
        function test_a_screen_reader_is_given_the_words() {
            markdown.text = "Run **both** suites with `mix test`";
            tryVerify(() => find(markdown, "markdownProse") !== null);
            const prose = find(markdown, "markdownProse");
            compare(prose.Accessible.role, Accessible.StaticText);
            compare(prose.Accessible.name.trim(), "Run both suites with mix test");
            markdown.text = "Run **both** suites with `mix test` & wait";
            tryVerify(() => find(markdown, "markdownProse").Accessible.name.trim() === "Run both suites with mix test & wait");
        }

        // Find in thread sees through the joiners inline code is held together
        // with, and counts one the message has, as the MC's search does.
        function test_find_tells_the_messages_joiners_from_its_own_data() {
            return [
                {
                    tag: "prose",
                    text: "ta\u2060x, `a-b` and `c\u2060-d`",
                    said: "ta\u2060x, a-\u034fb and c\u2060-\u034fd"
                },
                {
                    tag: "a link and an entity",
                    text: "[x\u2060y](https://example.com/a\u2060b) `a&#8288;b`",
                    said: "x\u2060y a&\u034f#\u034f8288;\u034fb"
                },
                {
                    tag: "a table",
                    text: "| `a-b` | c\u2060d |\n| --- | --- |\n| e\u2060f | `g.h` |",
                    said: "a-\u034fb\nc\u2060d\ne\u2060f\ng.\u034fh"
                },
                {
                    tag: "a code block",
                    text: "```\na-b\u2060c\n```",
                    said: "a-b\u2060c"
                }
            ];
        }
        function test_find_tells_the_messages_joiners_from_its_own(data) {
            markdown.text = data.text;
            const said = () => FindText.drawn("", markdown.texts()).text.trim();
            tryVerify(() => said() === data.said, 5000, data.tag);
        }

        // A bare address is one link to its end: "_" and "~" are its own, a
        // sentence's punctuation and the marks around it are not.
        function test_a_bare_address_is_linked_whole_data() {
            return [
                { tag: "underscore", text: "See https://example.com/foo_ for it", link: "https://example.com/foo_" },
                { tag: "tilde", text: "See https://localhost/a~ for it", link: "https://localhost/a~" },
                { tag: "underscores", text: "See https://example.com/a_b_ for it", link: "https://example.com/a_b_" },
                { tag: "dunder", text: "See https://example.com/__init__.py now", link: "https://example.com/__init__.py" },
                { tag: "sentence", text: "See https://example.com/a_. Then", link: "https://example.com/a_" },
                { tag: "italic", text: "_https://example.com/a_ now", link: "https://example.com/a" },
                { tag: "struck", text: "~~https://example.com/a~~ now", link: "https://example.com/a" },
                { tag: "bold", text: "**https://example.com/a** now", link: "https://example.com/a" },
                { tag: "full-width", text: "**http://localhost:18780**（已重启）。", link: "http://localhost:18780" },
                { tag: "ideographic stop", text: "See https://example.com/a。然后", link: "https://example.com/a" },
                { tag: "arabic comma", text: "**https://example.com/a**، ثم", link: "https://example.com/a" },
                { tag: "arabic semicolon", text: "**https://example.com/a؛**", link: "https://example.com/a" },
                { tag: "arabic question mark", text: "https://example.com/a؟", link: "https://example.com/a" },
                { tag: "arabic full stop", text: "https://example.com/a۔", link: "https://example.com/a" },
                { tag: "percent-encoded", text: "See https://example.com/%E3%80%82x now", link: "https://example.com/%E3%80%82x" }
            ];
        }
        function test_a_bare_address_is_linked_whole(data) {
            markdown.text = data.text;
            const links = () => [...(find(markdown, "markdownProse")?.text ?? "").matchAll(/<a href="([^"]*)"[^>]*>(.*?)<\/a>/g)].map(found => `${found[1]} ${found[2].replace(/<[^>]*>/g, "")}`).join();
            tryVerify(() => links() === `${data.link} ${data.link}`, 5000, data.tag);
        }

        // An image alone on its line keeps the line, one in a sentence does not
        // break it.
        function test_an_image_alone_on_its_line_keeps_it_data() {
            return [
                { tag: "below a label", text: "**Shot**\n![a](https://example.com/a.png)", lines: 2 },
                { tag: "between lines", text: "Above\n![a](https://example.com/a.png)\nbelow", lines: 3 },
                { tag: "in a sentence", text: "CI is ![a](https://example.com/a.png) on\nmain.", lines: 1 }
            ];
        }
        function test_an_image_alone_on_its_line_keeps_it(data) {
            markdown.text = data.text;
            const drawn = () => find(markdown, "markdownProse")?.text ?? "";
            tryVerify(() => drawn().includes("a.png") && drawn().split("<br").length === data.lines, 5000, data.tag);
        }
    }
}

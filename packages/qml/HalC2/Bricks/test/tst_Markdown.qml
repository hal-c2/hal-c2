// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_Markdown.qml
import QtQuick
import QtTest
import "../js/findText.js" as FindText
import "../js/markdown.js" as Rendered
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
                { tag: "percent-encoded", text: "See https://example.com/%E3%80%82x now", link: "https://example.com/%E3%80%82x" },
                { tag: "ideographic iteration mark", text: "See https://example.com/人々 now", link: "https://example.com/人々" },
                { tag: "ideographic zero", text: "See https://example.com/二〇二六/a。", link: "https://example.com/二〇二六/a" },
                { tag: "ideographic space", text: "See https://example.com/a\u3000b", link: "https://example.com/a" },
                { tag: "parens", text: "(https://example.com/a_(b)).", link: "https://example.com/a_(b)" },
                { tag: "markup in the word before", text: "x_y,https://example.com/_a_b_ now", link: "https://example.com/_a_b_" }
            ];
        }
        function test_a_bare_address_is_linked_whole(data) {
            markdown.text = data.text;
            const links = () => [...(find(markdown, "markdownProse")?.text ?? "").matchAll(/<a href="([^"]*)"[^>]*>(.*?)<\/a>/g)].map(found => `${found[1]} ${found[2].replace(/<[^>]*>/g, "")}`).join();
            tryVerify(() => links() === `${data.link} ${data.link}`, 5000, data.tag);
        }

        // Markup's "_" is an address's own only as far as the address goes.
        function test_emphasis_starts_where_an_address_has_ended_data() {
            const link = "<a>https://example.com</a>";
            return [
                { tag: "ideographic stop", text: "https://example.com。_next_", html: `${link}。<i>next</i>` },
                { tag: "corner bracket", text: "https://example.com「_next_」", html: `${link}「<i>next</i>」` },
                { tag: "quote", text: "https://example.com\"_next_\"", html: `${link}&quot;<i>next</i>&quot;` },
                { tag: "a stop as a reference", text: "https://example.com&#12290;_next_", html: `${link}。<i>next</i>` },
                { tag: "bold", text: "**https://example.com**_next_", html: `<b>${link}</b><i>next</i>` },
                { tag: "a second address", text: "https://example.com。https://example.com/_a_b", html: `${link}。<a>https://example.com/_a_b</a>` },
                { tag: "an address in italics", text: "_https://example.com/_a_b c_", html: "<i><a>https://example.com/_a_b</a> c</i>" },
                { tag: "letters among the marks", text: "**人々**は", html: "<b>人々</b>は" }
            ];
        }
        function test_emphasis_starts_where_an_address_has_ended(data) {
            const html = Rendered.segments(data.text, {}).map(segment => segment.html).join("");
            compare(html.replace(/<a [^>]*>/g, "<a>").replace(/<\/?p[^>]*>/g, ""), data.html);
        }

        // The characters the expressions are given to test and take in matches
        // while `text` is rendered.
        function read(text) {
            const { exec, test } = RegExp.prototype;
            let count = 0;
            RegExp.prototype.exec = function (given) {
                const match = exec.call(this, given);
                count += match ? match[0].length : 0;
                return match;
            };
            RegExp.prototype.test = function (given) {
                count += String(given).length;
                return test.call(this, given);
            };
            try {
                Rendered.segments(text, {});
            } finally {
                RegExp.prototype.exec = exec;
                RegExp.prototype.test = test;
            }
            return count;
        }

        // Twice the text is about twice the reading, not four times.
        function test_addresses_are_read_once_data() {
            return [
                { tag: "one after another", of: count => "https://x。".repeat(count) },
                { tag: "underscores in one", of: count => "https://x/" + "a_".repeat(count) + "a" },
                { tag: "underscores after one", of: count => "https://x。" + "a_".repeat(count) + "a" }
            ];
        }
        function test_addresses_are_read_once(data) {
            const [once, twice] = [read(data.of(100)), read(data.of(200))];
            verify(once > 100, `${once} read`);
            verify(twice < once * 2.5, `${once} read, then ${twice}`);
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

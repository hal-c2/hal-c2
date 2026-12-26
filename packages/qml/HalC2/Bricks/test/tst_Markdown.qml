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
    }
}

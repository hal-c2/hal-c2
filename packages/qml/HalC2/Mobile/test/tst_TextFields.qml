// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Mobile/test/tst_TextFields.qml
import QtQuick
import QtQuick.Controls.Material
import QtTest
import HalC2.Mobile
import HalC2.Shell

// Every text field of the phone is drawn in the theme's colours, so what it
// holds and its hint read on it.
Item {
    id: test

    width: 412
    height: 800
    Material.theme: Theme.appearance === "dark" ? Material.Dark : Material.Light

    // The tests' theme, whose colours can be set; the shells compile this file too, and
    // theirs has no such member.
    readonly property var theme: Theme

    Component {
        id: pairing

        PairingScreen {}
    }

    Component {
        id: rename

        RenameThreadDialog {}
    }

    Component {
        id: addProject

        AddProjectDialog {}
    }

    Component {
        id: spacePages

        SpacePagesView {
            screen: test
        }
    }

    Component {
        id: spaceText

        SpaceTextDialog {}
    }

    TestCase {
        name: "MobileTextFields"
        when: windowShown

        function luminance(color) {
            const part = c => c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
            return 0.2126 * part(color.r) + 0.7152 * part(color.g) + 0.0722 * part(color.b);
        }

        function contrast(a, b) {
            const [light, dark] = [luminance(a), luminance(b)].sort((x, y) => y - x);
            return (light + 0.05) / (dark + 0.05);
        }

        // The standard theme's colours (themes.json).
        readonly property var standard: ({
                light: {
                    text: "#1a1c1f",
                    inputSurface: "#ffffff",
                    placeholder: "#6b7178"
                },
                dark: {
                    text: "#f2f3f5",
                    inputSurface: "#121317",
                    placeholder: "#808693"
                }
            })

        function cleanup() {
            test.theme.appearance = "dark";
            test.theme.colors = {};
        }

        function test_a_field_takes_the_themes_colours_data() {
            const rows = [];
            for (const appearance of ["light", "dark"])
                for (const [name, component] of [["pairingLink", pairing], ["renameThreadTitle", rename], ["addProjectPath", addProject], ["spaceSearchField", spacePages], ["spaceTextField", spaceText]])
                    rows.push({
                        tag: name + ", " + appearance,
                        name: name,
                        component: component,
                        appearance: appearance
                    });
            return rows;
        }

        function test_a_field_takes_the_themes_colours(data) {
            test.theme.appearance = data.appearance;
            test.theme.colors = standard[data.appearance];
            const shown = createTemporaryObject(data.component, test, {
                width: 412
            });
            verify(shown !== null);
            if (shown.open !== undefined)
                shown.open();
            const field = findChild(shown.contentItem ?? shown, data.name);
            verify(field !== null);
            tryVerify(() => shown.opened !== false);
            waitForRendering(field);
            // Left of the text and of a hint that floats above it.
            const fill = grabImage(field).pixel(5, Math.round(field.height / 2));
            verify(Qt.colorEqual(fill, standard[data.appearance].inputSurface), "its fill is " + fill);
            verify(Qt.colorEqual(field.color, standard[data.appearance].text), "its text is " + field.color);
            const hint = contrast(field.placeholderTextColor, fill);
            verify(hint >= 4.5, "its hint reads at " + hint.toFixed(2) + ":1");
        }
    }
}

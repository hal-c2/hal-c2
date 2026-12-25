// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ProjectIcon.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 100
    height: 100

    ProjectIcon {
        id: icon

        name: "garden-notes"
        raised: "#0affffff"
        icon: ({ kind: "monogram", text: "GN", tint: "#d11b4a" })
    }

    TestCase {
        name: "ProjectIcon"
        when: windowShown

        function luminance(c) {
            const channel = v => v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
            return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b);
        }

        // The minimal example's raised surface is white at 4 %.
        function test_the_letters_stand_out_on_a_translucent_surface() {
            const tile = icon.monogramBackground;
            const letters = icon.monogramForeground;
            compare(tile.a, 1);
            const light = Math.max(luminance(letters), luminance(tile));
            const dark = Math.min(luminance(letters), luminance(tile));
            verify((light + 0.05) / (dark + 0.05) >= 4.5);
        }

        // The mark keeps its size when the system asks for larger text, so
        // its letters do too. A QML test cannot ask for larger text: the
        // shell's hub test `a_project_mark_holds_its_letters_in_larger_text`
        // measures them at twice the size.
        function test_the_letters_keep_to_their_square_data() {
            return [{ tag: "sidebar", size: 14 }, { tag: "default", size: 16 }, { tag: "large", size: 32 }];
        }
        function test_the_letters_keep_to_their_square(row) {
            icon.size = row.size;
            const letters = findChild(icon, "projectIconMonogramText");
            verify(letters.contentWidth > 0);
            verify(letters.contentWidth <= row.size, `${letters.contentWidth} in ${row.size}`);
            compare(letters.font.scaleWithSystem, false);
            compare(findChild(icon, "projectIconEmoji").font.scaleWithSystem, false);
        }
    }
}

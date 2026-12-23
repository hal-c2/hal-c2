// Run from a hal-c2 checkout:
//   ljos test packages/qml/HalC2/Bricks/test/tst_settingsPages.qml
import QtTest
import "../js/lucide.js" as Lucide
import "../js/settingsPages.js" as Pages

// The settings navigation's list. A section without a group lands under the
// first heading and one without an icon draws an empty square, neither with a
// warning, so each section the navigation lists must name both.
TestCase {
    name: "SettingsPages"

    function test_listed_sections_have_a_heading_and_an_icon() {
        const listed = Pages.sections.filter(section => !section.under && !section.prefix);
        verify(listed.length > 0);
        compare(listed.filter(section => Pages.groups.indexOf(section.group) < 0).map(section => section.label), []);
        compare(listed.filter(section => Lucide.path(section.icon) === "").map(section => section.label), []);
    }

    // The desktop's scenario (settings/search-and-navigation.feature) has no
    // rows for these: only the phone publishes what they need.
    function test_the_phones_own_sections_join_their_concern() {
        const rows = Pages.navRows({ notifications: {}, pairing: {}, maintenance: {} });
        const under = group => rows.filter(row => row.group === group).map(row => row.label);
        compare(under("App"), ["General", "Appearance", "Keybindings", "Notifications"]);
        compare(under("Connections"), ["Pairing", "Maintenance"]);
    }
}

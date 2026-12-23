// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_SecretsSettings.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 360
    height: 700

    SecretsSettings {
        id: page

        anchors.fill: parent
    }

    TestCase {
        name: "SecretsSettings"
        when: windowShown

        function holding(account, revealed) {
            Shell.state = Object.assign({}, Shell.state, {
                secretSettings: {
                    ready: true,
                    supported: true,
                    canManage: true,
                    busy: false,
                    providers: [{ id: "op", label: "Work vault", kindLabel: "1Password", account: account, revealed: revealed }]
                }
            });
        }

        // Review of hal-c2#3866: an account longer than the page is cut at the
        // page's edge, with the whole of it as the button's tip.
        function test_a_long_account_stays_on_a_narrow_page() {
            const account = "a-very-long-account-name-for-a-secret-provider@a-very-long-organisation.example.com";
            holding(account, true);
            const row = findChild(page, "secretProvider_op");
            const button = findChild(page, "secretAccount_op");
            verify(row !== null && button !== null);
            compare(button.text, account);
            verify(button.implicitWidth > row.width);
            tryVerify(() => button.width > 0 && button.mapToItem(row, button.width, 0).x <= row.width);
        }

        function test_a_short_account_is_as_wide_as_it_needs() {
            holding("me@example.com", true);
            const button = findChild(page, "secretAccount_op");
            verify(button !== null);
            tryCompare(button, "width", button.implicitWidth);
        }
    }
}

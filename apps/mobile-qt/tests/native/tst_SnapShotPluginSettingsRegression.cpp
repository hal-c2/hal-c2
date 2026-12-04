// The snapshot plugin's pending settings (SnapShotPendingSettings), as the
// desktop's plugin_settings.rs tests them:
//
// - A refused save that carried a key the take-over's fill also carries left
//   its own value showing, though the MC never took it: the key now reads
//   what the fill still carries.
// - A taken save that carried a key the fill also carries kept its value
//   showing after the listing, over a newer listing from another device,
//   until the fill came back: the key now goes to the listing.

#include <QtTest>

#include "SnapShotPluginSettings.h"

class SnapShotPluginSettingsRegression : public QObject {
  Q_OBJECT

private slots:
  void aRefusedSaveGivesWayToTheFillThatCarriesItsKey() {
    SnapShotPendingSettings pending;
    const QString a = QStringLiteral("a");
    pending.save(a, QStringLiteral("sound"), QStringLiteral("x"));
    const auto first = pending.nextSave();
    QVERIFY(first);
    // A save queued behind the one out, then a fill, then the user's flash
    // added to the save that goes first.
    pending.save(a, QStringLiteral("animations"), false);
    pending.takeOver(a, QJsonObject{{QStringLiteral("flash"), true}});
    pending.save(a, QStringLiteral("flash"), false);
    pending.answered(a, first->attempt, std::nullopt);
    const auto save = pending.nextSave();
    QVERIFY(save);
    QCOMPARE(save->settings, (QJsonObject{{QStringLiteral("animations"), false}, {QStringLiteral("flash"), false}}));
    // The MC refuses it: flash reads what the fill still carries, and a key
    // nothing carries reads the listing.
    pending.answered(a, save->attempt, std::nullopt);
    QCOMPARE(pending.value(a, QStringLiteral("flash")), std::optional<QJsonValue>(true));
    QVERIFY(!pending.value(a, QStringLiteral("animations")));
    const auto fill = pending.nextSave();
    QVERIFY(fill && fill->fill);
    pending.answered(a, fill->attempt, std::nullopt);
    QVERIFY(pending.isEmpty());
  }

  void aTakenSaveGivesItsKeyToTheListingWhileTheFillCarriesIt() {
    SnapShotPendingSettings pending;
    const QString a = QStringLiteral("a");
    const QString flash = QStringLiteral("flash");
    pending.save(a, QStringLiteral("sound"), QStringLiteral("x"));
    const auto first = pending.nextSave();
    QVERIFY(first);
    // A save queued before the take-over starts goes first, with the user's
    // flash added to it.
    pending.save(a, QStringLiteral("animations"), false);
    pending.takeOver(a, QJsonObject{{flash, true}});
    pending.save(a, flash, false);
    pending.answered(a, first->attempt, std::nullopt);
    const auto save = pending.nextSave();
    QVERIFY(save && !save->fill);
    // The MC takes it at revision 1: flash reads what the MC holds, then the
    // listing, which shows another device's flash at 2.
    pending.answered(a, save->attempt, QJsonObject{{QStringLiteral("animations"), false}, {flash, false}}, 1);
    QCOMPARE(pending.value(a, flash), std::optional<QJsonValue>(false));
    QVERIFY(pending.listed(a, 1));
    QVERIFY(!pending.value(a, flash));
    const auto fill = pending.nextSave();
    QVERIFY(fill && fill->fill);
    pending.listed(a, 2);
    QVERIFY(!pending.value(a, flash));
  }
};

QTEST_GUILESS_MAIN(SnapShotPluginSettingsRegression)
#include "tst_SnapShotPluginSettingsRegression.moc"

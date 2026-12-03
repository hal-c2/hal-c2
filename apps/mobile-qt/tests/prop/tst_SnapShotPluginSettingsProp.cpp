// The snapshot plugin's pending settings (src/native/SnapShotPluginSettings)
// against two MCs that answer saves in order and list each change they make,
// in order, as the desktop's tests/snap_shot_plugin_settings_prop.rs does:
// whatever order saves, answers, listings, another client's changes and a
// change of MC come in, once every save is answered and every listing heard,
// what the capture controller reads is what its MC holds. So a save is never
// left shadowing the MC, and a refused one never sticks. A save not yet
// answered reads back as saved.
//
// The take-over's laws ride along: an old row moves over a listed default and
// never over a value saved on the plugin, and only a plugin never turned on is
// taken over.

#include "Prop.h"

#include <QQueue>

#include <optional>
#include <tuple>
#include <vector>

#include "SnapShotPluginSettings.h"

namespace {

const QStringList kEnvs{QStringLiteral("a"), QStringLiteral("b")};
const QStringList kKeys{QStringLiteral("enabled"), QStringLiteral("flash"), QStringLiteral("sound")};

enum Kind { Save, Answer, Listing, Elsewhere, Switch, Kinds };

// One step: its kind, then the MC, the key, a value and whether an answer
// is a success, as small numbers RapidCheck prints.
using Op = std::tuple<int, int, int, int, bool>;

struct Mc {
  QJsonObject held{{QStringLiteral("enabled"), 0}, {QStringLiteral("flash"), 0}, {QStringLiteral("sound"), 0}};
  QQueue<QPair<quint64, QJsonObject>> saves;
  QQueue<QJsonObject> listings;

  void change(const QJsonObject& now) {
    if (now == held) return;
    held = now;
    listings.enqueue(held);
  }
};

struct World {
  SnapShotPendingSettings pending;
  Mc mcs[2];
  QJsonObject heard[2]{mcs[0].held, mcs[1].held};
  int current = 0;

  // The controller's follow(): the current MC's listing settles what is
  // pending there.
  void follow() { pending.listed(kEnvs[current], heard[current]); }

  QJsonValue read(const QString& key) const {
    if (const auto value = pending.value(kEnvs[current], key)) return *value;
    return heard[current].value(key);
  }

  void apply(const Op& op) {
    const auto [kind, env, key, value, ok] = op;
    switch (kind) {
      case Save: {
        const auto [attempt, sent] = pending.save(kEnvs[current], kKeys[key], value, heard[current]);
        mcs[current].saves.enqueue({attempt, sent});
        break;
      }
      case Answer: {
        if (mcs[env].saves.isEmpty()) return;
        const auto [attempt, sent] = mcs[env].saves.dequeue();
        if (ok) mcs[env].change(sent);
        // Another MC's listing says nothing of this save.
        pending.answered(kEnvs[env], attempt, ok, env == current ? std::optional(heard[env]) : std::nullopt);
        follow();
        break;
      }
      case Listing:
        if (mcs[env].listings.isEmpty()) return;
        heard[env] = mcs[env].listings.dequeue();
        follow();
        break;
      case Elsewhere: {
        QJsonObject held = mcs[env].held;
        held.insert(kKeys[key], value);
        mcs[env].change(held);
        break;
      }
      case Switch:
        current = env;
        follow();
        break;
    }
  }

  void drain() {
    for (int env = 0; env < 2; ++env)
      while (!mcs[env].saves.isEmpty()) apply({Answer, env, 0, 0, true});
    for (int env = 0; env < 2; ++env)
      while (!mcs[env].listings.isEmpty()) apply({Listing, env, 0, 0, false});
  }
};

rc::Gen<Op> genOp() {
  return rc::gen::tuple(rc::gen::inRange(0, int(Kinds)), rc::gen::inRange(0, 2), rc::gen::inRange(0, 3),
                        rc::gen::inRange(0, 3), rc::gen::arbitrary<bool>());
}

QJsonObject entry(const QString& status, bool granted, const QJsonObject& settings) {
  QJsonArray schema;
  for (const QString& key : kKeys) schema.append(QJsonObject{{QStringLiteral("key"), key}, {QStringLiteral("default"), 0}});
  return {{QStringLiteral("status"), status},
          {QStringLiteral("settings"), settings},
          {QStringLiteral("settingsSchema"), schema},
          {QStringLiteral("permissions"),
           QJsonArray{QJsonObject{{QStringLiteral("id"), QStringLiteral("globalShortcuts")}, {QStringLiteral("granted"), granted}}}}};
}

}  // namespace

class SnapShotPluginSettingsProp : public QObject {
  Q_OBJECT

private slots:
  void theMcGovernsOnceHeardOut() {
    QVERIFY(rc::check("once the MC is heard out, what is read is what it holds", [] {
      const auto ops = *rc::gen::resize(40, rc::gen::container<std::vector<Op>>(genOp()));
      World world;
      for (const Op& op : ops) {
        world.apply(op);
        if (std::get<0>(op) == Save) RC_ASSERT(world.read(kKeys[std::get<2>(op)]) == QJsonValue(std::get<3>(op)));
      }
      world.drain();
      for (const QString& key : kKeys) RC_ASSERT(world.read(key) == world.mcs[world.current].held.value(key));
    }));
  }

  void theTakeOverKeepsWhatWasSavedAndFillsTheRest() {
    QVERIFY(rc::check("an old row fills a key nothing was saved to; a saved value, default included, stays", [] {
      // -1: nothing saved to the key; the listing shows its default, 0.
      const auto saved = *rc::gen::container<std::vector<int>>(3, rc::gen::inRange(-1, 3));
      const auto legacy = *rc::gen::container<std::vector<int>>(3, rc::gen::inRange(0, 3));
      QJsonObject stored;
      QJsonObject listed;
      QList<QPair<QString, QJsonValue>> rows;
      for (int i = 0; i < 3; ++i) {
        listed.insert(kKeys[i], saved[i] < 0 ? 0 : saved[i]);
        if (saved[i] >= 0) stored.insert(kKeys[i], saved[i]);
        rows.append({kKeys[i], legacy[i]});
      }
      const QJsonObject moved = snapShotPlugin::takenOver(entry(QStringLiteral("disabled"), false, listed), stored, rows);
      for (int i = 0; i < 3; ++i) RC_ASSERT(moved.value(kKeys[i]) == QJsonValue(saved[i] < 0 ? legacy[i] : saved[i]));
    }));
    QVERIFY(snapShotPlugin::takesOver(entry(QStringLiteral("disabled"), false, {}), {}));
    QVERIFY(snapShotPlugin::takesOver(entry(QStringLiteral("awaitingConsent"), false, {}), {}));
    QVERIFY(snapShotPlugin::takesOver(entry(QStringLiteral("disabled"), false, {}), {{QStringLiteral("enabled"), true}}));
    // Capture saved off is the user's choice, as is a plugin turned off: it
    // keeps what it was granted, and stays off.
    QVERIFY(!snapShotPlugin::takesOver(entry(QStringLiteral("disabled"), false, {}), {{QStringLiteral("enabled"), false}}));
    QVERIFY(!snapShotPlugin::takesOver(entry(QStringLiteral("disabled"), true, {}), {}));
    QVERIFY(!snapShotPlugin::takesOver(entry(QStringLiteral("running"), true, {}), {}));
    QVERIFY(!snapShotPlugin::takesOver(entry(QStringLiteral("error"), false, {}), {}));
  }
};

HAL_C2_PROP_MAIN(SnapShotPluginSettingsProp)
#include "tst_SnapShotPluginSettingsProp.moc"

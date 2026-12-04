// The snapshot plugin's pending settings (src/native/SnapShotPluginSettings)
// against two MCs that each take saves as they arrive, merge them over what
// they hold, and send the listing of each change before the answer to the
// save that made it (one queue per MC, as the socket writes them), as the
// desktop's tests/snap_shot_plugin_settings_prop.rs does: whatever order
// saves, MC work, deliveries, another client's changes and a change of MC
// come in, once every save is answered and every listing heard, what the
// capture controller reads is what its MC holds. So a save is never left
// shadowing the MC, and a refused one never sticks. Only one save is ever out,
// and with nothing else changing the MC, the last value saved is the one it
// keeps.
//
// And the take-over of a device's old rows: whatever the plugin has saved (a
// saved default included) is kept whatever its listing says, every key it has
// not saved takes the device's row, and a capture switch saved off is never
// taken over.

#include "Prop.h"

#include <QQueue>

#include <optional>
#include <tuple>
#include <variant>
#include <vector>

#include "SnapShotPluginSettings.h"

namespace {

const QStringList kEnvs{QStringLiteral("a"), QStringLiteral("b")};
const QStringList kKeys{QStringLiteral("enabled"), QStringLiteral("flash"), QStringLiteral("sound")};

// Handle: the MC handles the save that reached it, taking it or not.
// Deliver: the client hears the MC's next listing or answer.
enum Kind { Save, Handle, Deliver, Elsewhere, Switch, Kinds };

// One step: its kind, then the MC, the key, a value and whether the MC takes a
// save, as small numbers RapidCheck prints.
using Op = std::tuple<int, int, int, int, bool>;

// A listing, or the answer to save `attempt`.
using Out = std::variant<QJsonObject, quint64>;

struct Mc {
  QJsonObject held{{QStringLiteral("enabled"), 0}, {QStringLiteral("flash"), 0}, {QStringLiteral("sound"), 0}};
  QQueue<SnapShotPendingSettings::Save> saves;
  QQueue<Out> out;

  void change(const QJsonObject& now) {
    if (now == held) return;
    held = now;
    out.enqueue(held);
  }
};

struct World {
  SnapShotPendingSettings pending;
  Mc mcs[2];
  QJsonObject heard[2]{mcs[0].held, mcs[1].held};
  int current = 0;

  void send(const SnapShotPendingSettings::Save& save) { mcs[kEnvs.indexOf(save.environment)].saves.enqueue(save); }

  QJsonValue read(const QString& key) const {
    if (const auto value = pending.value(kEnvs[current], key)) return *value;
    return heard[current].value(key);
  }

  // Saves out: not yet handled, or their answer not yet heard.
  int out() const {
    int count = 0;
    for (const Mc& mc : mcs) {
      count += mc.saves.size();
      for (const Out& o : mc.out) count += std::holds_alternative<quint64>(o);
    }
    return count;
  }

  void apply(const Op& op) {
    const auto [kind, env, key, value, ok] = op;
    switch (kind) {
      case Save:
        if (const auto save = pending.save(kEnvs[current], kKeys[key], value)) send(*save);
        break;
      case Handle: {
        if (mcs[env].saves.isEmpty()) return;
        const auto save = mcs[env].saves.dequeue();
        if (ok) {
          QJsonObject held = mcs[env].held;
          for (auto it = save.settings.begin(); it != save.settings.end(); ++it) held.insert(it.key(), it.value());
          mcs[env].change(held);
        }
        mcs[env].out.enqueue(save.attempt);
        break;
      }
      case Deliver: {
        if (mcs[env].out.isEmpty()) return;
        const Out out = mcs[env].out.dequeue();
        if (const auto* listing = std::get_if<QJsonObject>(&out)) heard[env] = *listing;
        else if (const auto next = pending.answered(kEnvs[env], std::get<quint64>(out))) send(*next);
        break;
      }
      case Elsewhere: {
        QJsonObject held = mcs[env].held;
        held.insert(kKeys[key], value);
        mcs[env].change(held);
        break;
      }
      case Switch:
        current = env;
        break;
    }
  }

  void drain() {
    while (out() > 0 || !mcs[0].out.isEmpty() || !mcs[1].out.isEmpty()) {
      for (int env = 0; env < 2; ++env) {
        apply({Handle, env, 0, 0, true});
        apply({Deliver, env, 0, 0, false});
      }
    }
  }
};

// Steps; without `refusals` every save is taken, and without `others` nothing
// else changes the MC and the client stays on the first.
rc::Gen<Op> genOp(bool refusals, bool others) {
  return rc::gen::tuple(rc::gen::inRange(0, others ? int(Kinds) : int(Elsewhere)), rc::gen::inRange(0, others ? 2 : 1),
                        rc::gen::inRange(0, 3), rc::gen::inRange(0, 3),
                        refusals ? rc::gen::arbitrary<bool>() : rc::gen::just(true));
}

// The take-over's keys and their declared defaults, as the manifest has them;
// values are drawn from the default and two others.
const QList<QPair<QString, int>> kDefaults{{QStringLiteral("enabled"), 0},
                                           {QStringLiteral("flash"), 1},
                                           {QStringLiteral("sound"), 0},
                                           {QStringLiteral("animations"), 1}};

// Value `v` of `key`: the capture switch is a boolean.
QJsonValue val(const QString& key, int v) {
  if (key == QLatin1String("enabled")) return v % 2 == 1;
  return v;
}

QJsonObject entry(const QString& status, bool granted, const QJsonObject& settings) {
  return {{QStringLiteral("status"), status},
          {QStringLiteral("settings"), settings},
          {QStringLiteral("permissions"),
           QJsonArray{QJsonObject{{QStringLiteral("id"), QStringLiteral("globalShortcuts")}, {QStringLiteral("granted"), granted}}}}};
}

}  // namespace

class SnapShotPluginSettingsProp : public QObject {
  Q_OBJECT

private slots:
  void theMcGovernsOnceHeardOut() {
    QVERIFY(rc::check("once the MC is heard out, what is read is what it holds", [] {
      const auto ops = *rc::gen::resize(40, rc::gen::container<std::vector<Op>>(genOp(true, true)));
      World world;
      for (const Op& op : ops) {
        world.apply(op);
        // A save not yet answered reads back as saved.
        if (std::get<0>(op) == Save) RC_ASSERT(world.read(kKeys[std::get<2>(op)]) == QJsonValue(std::get<3>(op)));
        RC_ASSERT(world.out() <= 1);
      }
      world.drain();
      for (const QString& key : kKeys) RC_ASSERT(world.read(key) == world.mcs[world.current].held.value(key));
    }));
  }

  void theLastValueSavedIsTheOneTheMcKeeps() {
    QVERIFY(rc::check("with nothing else changing the MC, the last value saved is kept", [] {
      const auto ops = *rc::gen::resize(40, rc::gen::container<std::vector<Op>>(genOp(false, false)));
      World world;
      QJsonObject last;
      for (const Op& op : ops) {
        world.apply(op);
        if (std::get<0>(op) == Save) last.insert(kKeys[std::get<2>(op)], std::get<3>(op));
      }
      world.drain();
      for (auto it = last.begin(); it != last.end(); ++it) RC_ASSERT(world.mcs[0].held.value(it.key()) == it.value());
      RC_ASSERT(world.pending.isEmpty());
    }));
  }

  void theTakeOverKeepsWhatWasSavedAndFillsTheRest() {
    QVERIFY(rc::check("an old row fills a key nothing was saved to; a saved value, default included, stays", [] {
      const int n = kDefaults.size();
      // -1: nothing saved to the key.
      const auto saved = *rc::gen::container<std::vector<int>>(n, rc::gen::inRange(-1, 3));
      // The listing may lag the document: what it lists is drawn apart.
      const auto listed = *rc::gen::container<std::vector<int>>(n, rc::gen::inRange(0, 3));
      const auto legacy = *rc::gen::container<std::vector<int>>(n, rc::gen::inRange(0, 3));
      QJsonObject stored;
      QJsonObject listing;
      QList<QPair<QString, QJsonValue>> rows;
      for (int i = 0; i < n; ++i) {
        const QString key = kDefaults[i].first;
        listing.insert(key, val(key, listed[i]));
        if (saved[i] >= 0) stored.insert(key, val(key, saved[i]));
        rows.append({key, val(key, legacy[i])});
      }
      const QJsonObject moved = snapShotPlugin::takenOver(stored, rows);
      // The MC merges the save over what it holds.
      QJsonObject after = stored;
      for (auto it = moved.begin(); it != moved.end(); ++it) after.insert(it.key(), it.value());
      for (int i = 0; i < n; ++i) {
        const QString key = kDefaults[i].first;
        RC_ASSERT(after.value(key) == val(key, saved[i] < 0 ? legacy[i] : saved[i]));
        RC_ASSERT(moved.contains(key) == (saved[i] < 0));
      }
      RC_ASSERT(snapShotPlugin::takesOver(entry(QStringLiteral("disabled"), false, listing), stored) ==
                (stored.value(QLatin1String("enabled")) != QJsonValue(false)));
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

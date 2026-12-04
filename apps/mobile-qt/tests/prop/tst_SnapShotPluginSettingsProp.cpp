// The snapshot plugin's pending settings (src/native/SnapShotPluginSettings)
// against two MCs that each take saves as they arrive, merge them over what
// they hold (a take-over only for keys nothing was saved to), move the
// settings revision on, list every change and answer every save, as the
// desktop's
// tests/snap_shot_plugin_settings_prop.rs does. A listing and an answer leave
// the MC from different processes, so the client hears an MC's listings in
// order and its answers in order, but the two in any interleaving.
//
// Whatever order saves, take-overs of the device's old rows, MC work,
// deliveries, another client's changes, the plugin going unlisted and a
// change of MC come in: only one
// save is ever out; the save named as the one carrying a value carries it; and
// once every save is answered and every listing heard, what the capture
// controller reads is what its MC holds, with nothing left pending. So a save
// is never left shadowing the MC, and a refused one never sticks.
//
// On one MC, whatever another client saves meanwhile, a key reads what this
// device last saved while a save the MC has not answered carries it; once the
// MC took that save, what its answer says the MC holds until the listing shows
// it; and from then on the listing, even while the take-over's fill still
// carries the key (the user's saves queued before the take-over started go
// before the fill).
//
// With nothing else changing the MC, every read at every step is what the user
// last saved, or else what the take-over first moved, or else what the MC
// started with: a listing that comes after the answer never shows an older
// value, and the take-over never writes over a key the user saved.
//
// And the take-over of a device's old rows: whatever the plugin has saved (a
// saved default included) is kept whatever its listing says, every key it has
// not saved takes the device's row, and a capture switch saved off is never
// taken over.

#include "Prop.h"

#include <QQueue>

#include <algorithm>

#include <optional>
#include <tuple>
#include <vector>

#include "SnapShotPluginSettings.h"

namespace {

const QStringList kEnvs{QStringLiteral("a"), QStringLiteral("b")};
const QStringList kKeys{QStringLiteral("enabled"), QStringLiteral("flash"), QStringLiteral("sound")};

// TakeOver: the device's old rows (value, row1, row2) go to the plugin, for
// each key it has not saved.
// Handle: the MC handles the save that reached it, taking it or not (`flag`).
// Deliver: the client hears the MC's next answer (`flag`) or listing.
// Elsewhere: another client's save lands on the MC, which lists it. Its values
// (3 to 5) are never this device's (0 to 2), so a value of this device's left
// showing over it is seen.
// Unlist: the MC's plugins are no longer known (it went away, or dropped the
// plugin); a fresh listing follows.
enum Kind { Save, TakeOver, Handle, Deliver, Elsewhere, Switch, Unlist };

// One step: its kind, then the MC, the key, a value, a flag and two more rows,
// as small numbers RapidCheck prints.
using Op = std::tuple<int, int, int, int, bool, int, int>;

struct Mc {
  QJsonObject held{{QStringLiteral("enabled"), 0}, {QStringLiteral("flash"), 0}, {QStringLiteral("sound"), 0}};
  // What was ever saved to it: its settings document.
  QJsonObject document;
  quint64 revision = 0;
  QQueue<SnapShotPendingSettings::Save> saves;
  // Listings and answers sent and not yet heard, each at the revision it was
  // sent at (an answer also with the keys its save carried).
  QQueue<std::pair<QJsonObject, quint64>> listings;
  QQueue<std::tuple<quint64, std::optional<std::pair<QJsonObject, quint64>>, QStringList>> answers;

  // Every change it takes moves the revision on and is listed, as
  // plugins.saveSettings does; one that `fill`s takes only keys nothing was
  // saved to.
  void take(const QJsonObject& settings, bool fill) {
    for (auto it = settings.begin(); it != settings.end(); ++it) {
      if (fill && document.contains(it.key())) continue;
      held.insert(it.key(), it.value());
      document.insert(it.key(), it.value());
    }
    ++revision;
    listings.enqueue({held, revision});
  }

  // Followed again: the listings not yet heard give way to one of now.
  void relist() {
    listings.clear();
    listings.enqueue({held, revision});
  }
};

// A value saved or taken over: the save it goes with, and whether that save
// is still to be answered (a refused one is struck off).
struct Carried {
  quint64 attempt;
  QJsonValue value;
  bool waiting;
};

// A save the MC took and whose answer the client heard before any listing
// showing it: what the answer says the MC holds, at its revision, for the keys
// the save carried.
struct Answered {
  quint64 revision;
  QJsonObject held;
  QStringList keys;
};

struct World {
  SnapShotPendingSettings pending;
  Mc mcs[2];
  // The listing the client last heard from each MC, and its revision.
  QJsonObject heard[2]{mcs[0].held, mcs[1].held};
  quint64 heardRevision[2]{0, 0};
  // On each MC, the save taken and answered that no listing heard shows.
  std::optional<Answered> answered[2];
  int current = 0;
  // Each key's values saved or taken over, oldest first, by MC.
  QHash<QPair<int, QString>, QList<Carried>> carried;

  QJsonValue read(const QString& key) const {
    if (const auto value = pending.value(kEnvs[current], key)) return *value;
    return heard[current].value(key);
  }

  // What the controller sends after each change: the next save, if the one
  // out is settled.
  void flush() {
    while (const auto save = pending.nextSave()) mcs[kEnvs.indexOf(save->environment)].saves.enqueue(*save);
  }

  // Saves out: not yet handled, or their answer not yet heard.
  int out() const {
    int count = 0;
    for (const Mc& mc : mcs) count += mc.saves.size() + mc.answers.size();
    return count;
  }

  void apply(const Op& op) {
    const auto [kind, env, key, value, flag, row1, row2] = op;
    switch (kind) {
      case Save: {
        pending.save(kEnvs[current], kKeys[key], value);
        const auto carrier = pending.carrier(kEnvs[current], kKeys[key]);
        RC_ASSERT(carrier.has_value());
        QList<Carried>& values = carried[{current, kKeys[key]}];
        values.removeIf([&](const Carried& c) { return c.waiting && c.attempt == *carrier; });
        values.append({*carrier, QJsonValue(value), true});
        break;
      }
      case TakeOver: {
        const int rows[3]{value, row1, row2};
        QList<QPair<QString, QJsonValue>> legacy;
        for (int i = 0; i < 3; ++i) legacy.append({kKeys[i], rows[i]});
        const QJsonObject moved = snapShotPlugin::takenOver(mcs[current].document, legacy);
        const auto attempt = pending.takeOver(kEnvs[current], moved);
        for (auto it = moved.begin(); attempt && it != moved.end(); ++it) {
          if (pending.carrier(kEnvs[current], it.key()) != attempt) continue;
          QList<Carried>& values = carried[{current, it.key()}];
          if (std::none_of(values.begin(), values.end(), [&](const Carried& c) { return c.waiting && c.attempt == *attempt; }))
            values.append({*attempt, it.value(), true});
        }
        break;
      }
      case Handle: {
        if (mcs[env].saves.isEmpty()) break;
        const auto save = mcs[env].saves.dequeue();
        for (auto it = carried.cbegin(); it != carried.cend(); ++it) {
          for (const Carried& c : *it)
            if (it.key().first == env && c.waiting && c.attempt == save.attempt) RC_ASSERT(save.settings.value(it.key().second) == c.value);
        }
        std::optional<std::pair<QJsonObject, quint64>> taken;
        if (flag) {
          mcs[env].take(save.settings, save.fill);
          taken = std::pair{mcs[env].held, mcs[env].revision};
        }
        mcs[env].answers.enqueue({save.attempt, taken, save.settings.keys()});
        break;
      }
      case Deliver:
        if (flag) {
          if (mcs[env].answers.isEmpty()) break;
          const auto [attempt, taken, keys] = mcs[env].answers.dequeue();
          RC_ASSERT(pending.waiting(kEnvs[env], attempt));
          if (!taken)
            for (auto it = carried.begin(); it != carried.end(); ++it)
              if (it.key().first == env) it->removeIf([&](const Carried& c) { return c.waiting && c.attempt == attempt; });
          if (taken && taken->second > heardRevision[env]) answered[env] = Answered{taken->second, taken->first, keys};
          if (taken) pending.answered(kEnvs[env], attempt, taken->first, taken->second);
          else pending.answered(kEnvs[env], attempt, std::nullopt);
        } else {
          if (mcs[env].listings.isEmpty()) break;
          const auto [listing, revision] = mcs[env].listings.dequeue();
          pending.listed(kEnvs[env], revision);
          heard[env] = listing;
          heardRevision[env] = revision;
          if (answered[env] && answered[env]->revision <= revision) answered[env].reset();
        }
        break;
      case Elsewhere:
        mcs[env].take({{kKeys[key], value}}, false);
        break;
      case Switch:
        current = env;
        break;
      case Unlist:
        pending.unlisted(kEnvs[env]);
        mcs[env].relist();
        answered[env].reset();
        break;
    }
    flush();
    // A value saved over on another MC is carried by nothing.
    for (auto it = carried.begin(); it != carried.end(); ++it)
      for (Carried& c : *it) c.waiting = c.waiting && pending.waiting(kEnvs[it.key().first], c.attempt);
  }

  // On one MC, whatever other clients save to it: a key whose newest value is
  // still to be answered reads it, so a refused save never shows over a fill
  // that carries its key, nor over a newer save. Any other key reads what the
  // MC held when it took a save carrying the key, until a listing shows that
  // save, and then the listing: a save the MC took never shows over a newer
  // listing, even while the take-over's fill still carries its key.
  void readsWhatIsPending() const {
    for (const QString& key : kKeys) {
      const QList<Carried> values = carried.value({current, key});
      const std::optional<Answered>& taken = answered[current];
      const QJsonValue expected = !values.isEmpty() && values.last().waiting ? values.last().value
                                  : taken && taken->keys.contains(key)       ? taken->held.value(key)
                                                                             : heard[current].value(key);
      RC_ASSERT(read(key) == expected);
    }
  }

  void drain(bool answersFirst) {
    const auto busy = [this] {
      for (const Mc& mc : mcs)
        if (!mc.saves.isEmpty() || !mc.answers.isEmpty() || !mc.listings.isEmpty()) return true;
      return false;
    };
    while (busy()) {
      for (int env = 0; env < 2; ++env) {
        apply({Handle, env, 0, 0, true, 0, 0});
        apply({Deliver, env, 0, 0, answersFirst, 0, 0});
        apply({Deliver, env, 0, 0, !answersFirst, 0, 0});
      }
    }
  }
};

// Steps; without `refusals` every save is taken, without `elsewhere` no other
// client changes the MC, and without `moves` the client stays on the first MC
// and the plugin listed.
rc::Gen<Op> genOp(bool refusals, bool elsewhere, bool moves) {
  const auto kind = moves       ? rc::gen::weightedElement<int>({{4, Save}, {1, TakeOver}, {4, Handle}, {6, Deliver}, {2, Elsewhere}, {1, Switch}, {1, Unlist}})
                    : elsewhere ? rc::gen::weightedElement<int>({{4, Save}, {1, TakeOver}, {4, Handle}, {6, Deliver}, {2, Elsewhere}})
                                : rc::gen::weightedElement<int>({{4, Save}, {1, TakeOver}, {4, Handle}, {6, Deliver}});
  // The flag answers Deliver as well as Handle: refusals only bend Handle.
  return rc::gen::mapcat(kind, [refusals, moves](int k) {
    return rc::gen::tuple(rc::gen::just(k), rc::gen::inRange(0, moves ? 2 : 1), rc::gen::inRange(0, 3),
                          k == Elsewhere ? rc::gen::inRange(3, 6) : rc::gen::inRange(0, 3),
                          refusals || k != Handle ? rc::gen::arbitrary<bool>() : rc::gen::just(true), rc::gen::inRange(0, 3),
                          rc::gen::inRange(0, 3));
  });
}

rc::Gen<Op> genSave() {
  return rc::gen::map(rc::gen::tuple(rc::gen::inRange(0, 3), rc::gen::inRange(0, 3)),
                      [](const std::tuple<int, int>& kv) { return Op{Save, 0, std::get<0>(kv), std::get<1>(kv), false, 0, 0}; });
}

// The plugin's first listing on one MC: the user saves a few settings, one
// going out and the rest queued, as the take-over of the device's old rows
// starts, then saves more, so the user's saves go before the fill; then the MC
// works through them, taking every save, while another client saves too.
rc::Gen<std::vector<Op>> genStartup() {
  const auto takeOver = rc::gen::map(rc::gen::tuple(rc::gen::inRange(0, 3), rc::gen::inRange(0, 3), rc::gen::inRange(0, 3)),
                                     [](const std::tuple<int, int, int>& rows) {
                                       return Op{TakeOver, 0, 0, std::get<0>(rows), false, std::get<1>(rows), std::get<2>(rows)};
                                     });
  const auto kind = rc::gen::weightedElement<int>({{1, Save}, {1, TakeOver}, {4, Handle}, {6, Deliver}, {3, Elsewhere}});
  const auto then = rc::gen::mapcat(kind, [](int k) {
    return rc::gen::tuple(rc::gen::just(k), rc::gen::just(0), rc::gen::inRange(0, 3),
                          k == Elsewhere ? rc::gen::inRange(3, 6) : rc::gen::inRange(0, 3),
                          k == Handle ? rc::gen::just(true) : rc::gen::arbitrary<bool>(), rc::gen::inRange(0, 3), rc::gen::inRange(0, 3));
  });
  return rc::gen::mapcat(rc::gen::tuple(rc::gen::inRange(2, 5), rc::gen::inRange(1, 3), rc::gen::inRange(16, 48)),
                         [=](const std::tuple<int, int, int>& sizes) {
                           const auto [before, after, rest] = sizes;
                           return rc::gen::map(rc::gen::tuple(rc::gen::container<std::vector<Op>>(before, genSave()), takeOver,
                                                              rc::gen::container<std::vector<Op>>(after, genSave()),
                                                              rc::gen::container<std::vector<Op>>(rest, then)),
                                               [](const std::tuple<std::vector<Op>, Op, std::vector<Op>, std::vector<Op>>& parts) {
                                                 auto ops = std::get<0>(parts);
                                                 ops.push_back(std::get<1>(parts));
                                                 ops.insert(ops.end(), std::get<2>(parts).begin(), std::get<2>(parts).end());
                                                 ops.insert(ops.end(), std::get<3>(parts).begin(), std::get<3>(parts).end());
                                                 return ops;
                                               });
                         });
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
      const auto ops = *rc::gen::resize(48, rc::gen::container<std::vector<Op>>(genOp(true, true, true)));
      const bool answersFirst = *rc::gen::arbitrary<bool>();
      World world;
      for (const Op& op : ops) {
        world.apply(op);
        // A save not yet answered reads back as saved.
        if (std::get<0>(op) == Save) RC_ASSERT(world.read(kKeys[std::get<2>(op)]) == QJsonValue(std::get<3>(op)));
        RC_ASSERT(world.out() <= 1);
        // Nothing saved shows over an MC that does not list the plugin.
        if (std::get<0>(op) == Unlist)
          for (const QString& key : kKeys) RC_ASSERT(!world.pending.value(kEnvs[std::get<1>(op)], key).has_value());
      }
      world.drain(answersFirst);
      for (const QString& key : kKeys) RC_ASSERT(world.read(key) == world.mcs[world.current].held.value(key));
      RC_ASSERT(world.pending.isEmpty());
    }));
  }

  void aKeyReadsWhatIsPendingThenWhatTheMcHolds() {
    QVERIFY(rc::check("a key reads what is pending, then what the MC took, then the listing", [] {
      const auto ops = *rc::gen::resize(48, rc::gen::container<std::vector<Op>>(genOp(true, true, false)));
      const bool answersFirst = *rc::gen::arbitrary<bool>();
      World world;
      for (const Op& op : ops) {
        world.apply(op);
        world.readsWhatIsPending();
      }
      world.drain(answersFirst);
      RC_ASSERT(world.pending.isEmpty());
    }));
  }

  void aTakenSaveGivesItsKeyToTheListingWhileTheFillCarriesIt() {
    QVERIFY(rc::check("a taken save gives its key to the listing while the take-over's fill carries it", [] {
      const auto ops = *genStartup();
      const bool answersFirst = *rc::gen::arbitrary<bool>();
      World world;
      for (const Op& op : ops) {
        world.apply(op);
        world.readsWhatIsPending();
      }
      world.drain(answersFirst);
      RC_ASSERT(world.pending.isEmpty());
    }));
  }

  void theLastValueSavedIsTheOneReadAtEveryStep() {
    QVERIFY(rc::check("with nothing else changing the MC, the last value saved is read at every step", [] {
      const auto ops = *rc::gen::resize(48, rc::gen::container<std::vector<Op>>(genOp(false, false, false)));
      const bool answersFirst = *rc::gen::arbitrary<bool>();
      World world;
      const QJsonObject start = world.mcs[0].held;
      QJsonObject saved;
      QJsonObject taken;
      const auto check = [&] {
        for (const QString& key : kKeys) {
          const QJsonValue expected = saved.contains(key) ? saved.value(key) : taken.contains(key) ? taken.value(key) : start.value(key);
          RC_ASSERT(world.read(key) == expected);
        }
      };
      for (const Op& op : ops) {
        world.apply(op);
        const auto [kind, env, key, value, flag, row1, row2] = op;
        if (kind == Save) saved.insert(kKeys[key], value);
        // Each key neither saved nor taken over before takes its row; the
        // rest keep what they had.
        if (kind == TakeOver) {
          const int rows[3]{value, row1, row2};
          for (int i = 0; i < 3; ++i)
            if (!saved.contains(kKeys[i]) && !taken.contains(kKeys[i])) taken.insert(kKeys[i], rows[i]);
        }
        check();
      }
      world.drain(answersFirst);
      check();
      for (const QString& key : kKeys) RC_ASSERT(world.mcs[0].held.value(key) == world.read(key));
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

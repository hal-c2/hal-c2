// WorkspaceController's workspace trust: a project action runs only in a
// project the user trusts. Three threads: one in a project marked untrusted,
// one in a project recorded before trust existed (no flag, so trusted), one
// naming a project the shell does not list. Another client marks either project
// trusted or untrusted; the user goes between the threads, runs an action, and
// accepts or declines the question it asks; the MC accepts or refuses the
// update that trusts the project.
//
// The model is each project's trust and the question showing. What the
// workspace publishes as projectTrusted is the open thread's project's trust,
// and an unknown project is never trusted. An action in an untrusted project
// opens no terminal and asks to trust it (the newest question replaces the
// one showing); in an unknown project it asks nothing and says the project is
// not loaded. Accepting asks the MC to trust the project the question was
// about, whichever thread is open by then; declining asks nothing; a refused
// update leaves the project as it was and says so.

#include "Prop.h"

#include <QJsonArray>
#include <QTemporaryDir>
#include <QTimeZone>

#include <algorithm>
#include <array>
#include <memory>
#include <optional>

#include "FakeMc.h"
#include "McClient.h"
#include "NativeShell.h"
#include "NavigationController.h"
#include "SettingsController.h"
#include "ShellBridge.h"
#include "ShellStore.h"
#include "ToastController.h"

namespace prop = halc2::prop;

namespace {

const QString kAt = QStringLiteral("2026-12-01T09:00:00Z");
const QString kNotLoaded = QStringLiteral("This project is not loaded yet.");
const QString kFailed = QStringLiteral("Failed to trust project");
const QDateTime kEpoch(QDate(2026, 12, 1), QTime(9, 0), QTimeZone::UTC);

// Thread i is in project i: p1, p2, and p9 the shell does not list.
const std::array<QString, 3> kProjects{QStringLiteral("p1"), QStringLiteral("p2"), QStringLiteral("p9")};
const std::array<QString, 3> kThreads{QStringLiteral("t1"), QStringLiteral("t2"), QStringLiteral("t9")};

struct Model {
  // p1's and p2's trust.
  std::array<bool, 2> trusted{false, true};
  // The open thread: -1 none.
  int route = -1;
  // The project the question showing is about: -1 none.
  int asking = -1;
  bool refusing = false;
  int updates = 0;

  bool trustedAt(int which) const { return which < 2 && trusted[which]; }
};

struct Sut {
  QTemporaryDir home;
  FakeMc mc;
  ShellBridge bridge;
  std::unique_ptr<NativeShell> native;
  bool refusing = false;

  Sut() {
    mc.projects.insert(kProjects[0], project(0, false));
    mc.projects.insert(kProjects[1], project(1, std::nullopt));
    for (int i = 0; i < 3; ++i) mc.threads.insert(kThreads[i], thread(i));
    mc.onRpc(QStringLiteral("projects.mutate"), [this](const FakeMc::Rpc& rpc) {
      if (refusing) {
        mc.refuse(rpc, QStringLiteral("disk full"));
        return;
      }
      const int which = rpc.payload.value(QLatin1String("projectId")).toString() == kProjects[0] ? 0 : 1;
      mark(which, rpc.payload.value(QLatin1String("trusted")).toBool());
      mc.reply(rpc, QJsonObject());
    });
    native = std::make_unique<NativeShell>(&bridge);
    native->client()->setRetryDelays({20});
    native->setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    native->controller<SettingsController>()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    native->restoreWindows();
    native->open(mc.origin(), QStringLiteral("mc-token"));
    RC_ASSERT(prop::until([this] { return native->isActive() && native->store()->synchronized(); }));
    native->controller<ToastController>()->setClock([] { return kEpoch; });
  }

  static QJsonObject project(int which, std::optional<bool> trusted) {
    const QJsonObject script{{QStringLiteral("id"), QStringLiteral("test")},
                             {QStringLiteral("name"), QStringLiteral("Test")},
                             {QStringLiteral("command"), QStringLiteral("npm test")},
                             {QStringLiteral("icon"), QStringLiteral("test")},
                             {QStringLiteral("runOnWorktreeCreate"), false}};
    QJsonObject row{{QStringLiteral("id"), kProjects[which]},
                    {QStringLiteral("title"), kProjects[which]},
                    {QStringLiteral("workspaceRoot"), QStringLiteral("/work/") + kProjects[which]},
                    {QStringLiteral("createdAt"), kAt},
                    {QStringLiteral("updatedAt"), kAt},
                    {QStringLiteral("scripts"), QJsonArray{script}}};
    if (trusted) row.insert(QStringLiteral("trusted"), *trusted);
    return row;
  }
  static QJsonObject thread(int which) {
    return {{QStringLiteral("id"), kThreads[which]},
            {QStringLiteral("title"), kThreads[which]},
            {QStringLiteral("projectId"), kProjects[which]},
            {QStringLiteral("createdAt"), kAt},
            {QStringLiteral("updatedAt"), kAt}};
  }
  static QString keyOf(int which) { return QStringLiteral("env-a:") + kThreads[which]; }

  // What the MC's projection does with an update, told to the shell.
  void mark(int which, bool trusted) {
    const QJsonObject row = project(which, trusted);
    mc.projects.insert(kProjects[which], row);
    mc.sendRow(kProjects[which], row, QStringLiteral("project"));
  }

  QVariantMap workspace() const { return bridge.state()->value(QStringLiteral("workspace")).toMap(); }
  QVariantMap question() const { return bridge.state()->value(QStringLiteral("confirmation")).toMap(); }
  int calls(const QString& method) const {
    return int(std::count_if(mc.calls.cbegin(), mc.calls.cend(), [&method](const FakeMc::Rpc& call) { return call.method == method; }));
  }
  std::pair<QString, QString> newestToast() const {
    const QVariantList items = bridge.state()->value(QStringLiteral("toasts")).toMap().value(QStringLiteral("items")).toList();
    if (items.isEmpty()) return {};
    const QVariantMap first = items.first().toMap();
    return {first.value(QStringLiteral("id")).toString(), first.value(QStringLiteral("title")).toString()};
  }

  // A round trip through the MC: what the shell asked before is in.
  void sync() {
    auto done = std::make_shared<bool>(false);
    native->client()->call(native.get(), mc.environmentId, QStringLiteral("test.barrier"), QJsonValue::Null,
                           [done](const QJsonValue&, const std::optional<QString>&) { *done = true; });
    RC_ASSERT(prop::until([done] { return *done; }));
  }

  // The workspace shows the open thread's trust, and the MC was asked as often as the model says.
  void shows(const Model& model) {
    sync();
    if (model.route >= 0) {
      RC_ASSERT(prop::until([&] {
        const QVariantMap shown = workspace();
        return shown.value(QStringLiteral("threadKey")) == keyOf(model.route) &&
               shown.value(QStringLiteral("projectTrusted")).toBool() == model.trustedAt(model.route);
      }));
    }
    RC_ASSERT(calls(QStringLiteral("projects.mutate")) == model.updates);
    RC_ASSERT(question().isEmpty() == (model.asking < 0));
  }
};

using Command = rc::state::Command<Model, Sut>;

struct Go : Command {
  explicit Go(const Model&) {}
  int which = *rc::gen::inRange(0, 3);
  void apply(Model& model) const override { model.route = which; }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    sut.native->controller<NavigationController>()->open(NavigationController::Route::thread(Sut::keyOf(which)));
    sut.shows(next);
  }
  void show(std::ostream& os) const override { os << "Go(" << kThreads[which].toStdString() << ")"; }
};

// Another client marks a project trusted or untrusted.
struct Mark : Command {
  explicit Mark(const Model&) {}
  int which = *rc::gen::inRange(0, 2);
  bool trusted = *rc::gen::arbitrary<bool>();
  void apply(Model& model) const override { model.trusted[which] = trusted; }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    sut.mark(which, trusted);
    sut.shows(next);
  }
  void show(std::ostream& os) const override { os << "Mark(" << kProjects[which].toStdString() << ", " << trusted << ")"; }
};

struct Run : Command {
  explicit Run(const Model&) {}
  void checkPreconditions(const Model& model) const override { RC_PRE(model.route >= 0); }
  void apply(Model& model) const override {
    if (model.route < 2 && !model.trusted[model.route]) model.asking = model.route;
  }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    const int terminals = sut.calls(QStringLiteral("terminal.open"));
    const QString before = sut.question().value(QStringLiteral("requestId")).toString();
    const QString toastBefore = sut.newestToast().first;
    sut.bridge.dispatch(QStringLiteral("workspace.runScript"), QVariantMap{{QStringLiteral("scriptId"), QStringLiteral("test")}});
    sut.shows(next);
    const QString after = sut.question().value(QStringLiteral("requestId")).toString();
    if (model.trustedAt(model.route)) {
      RC_ASSERT(after == before);
      return;
    }
    RC_ASSERT(sut.calls(QStringLiteral("terminal.open")) == terminals);
    if (model.route == 2) {
      RC_ASSERT(after == before);
      const auto [toastId, title] = sut.newestToast();
      RC_ASSERT(toastId != toastBefore);
      RC_ASSERT(title == kNotLoaded);
    } else {
      RC_ASSERT(after != before);
      RC_ASSERT(sut.question().value(QStringLiteral("title")).toString() == QStringLiteral("Trust %1?").arg(kProjects[model.route]));
    }
  }
  void show(std::ostream& os) const override { os << "Run"; }
};

struct Answer : Command {
  explicit Answer(const Model&) {}
  bool accepted = *rc::gen::arbitrary<bool>();
  void checkPreconditions(const Model& model) const override { RC_PRE(model.asking >= 0); }
  void apply(Model& model) const override {
    if (accepted) {
      model.updates++;
      if (!model.refusing) model.trusted[model.asking] = true;
    }
    model.asking = -1;
  }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    const QString toastBefore = sut.newestToast().first;
    sut.bridge.dispatch(QStringLiteral("confirmation.answer"), QVariantMap{{QStringLiteral("requestId"), sut.question().value(QStringLiteral("requestId"))},
                                                                          {QStringLiteral("accepted"), accepted}});
    if (accepted) {
      RC_ASSERT(prop::until([&] { return sut.calls(QStringLiteral("projects.mutate")) == next.updates; }));
      const QJsonObject update = sut.mc.calls.last().payload;
      RC_ASSERT(update.value(QStringLiteral("projectId")).toString() == kProjects[model.asking]);
      RC_ASSERT(update.value(QStringLiteral("trusted")).toBool());
    }
    sut.shows(next);
    if (accepted && model.refusing) {
      RC_ASSERT(prop::until([&] { return sut.newestToast().first != toastBefore; }));
      RC_ASSERT(sut.newestToast().second == kFailed);
    }
  }
  void show(std::ostream& os) const override { os << "Answer(" << (accepted ? "accept" : "decline") << ")"; }
};

// Whether the MC refuses the next updates.
struct Refuse : Command {
  explicit Refuse(const Model&) {}
  bool refusing = *rc::gen::arbitrary<bool>();
  void apply(Model& model) const override { model.refusing = refusing; }
  void run(const Model&, Sut& sut) const override { sut.refusing = refusing; }
  void show(std::ostream& os) const override { os << "Refuse(" << refusing << ")"; }
};

}  // namespace

class WorkspaceTrustProp : public QObject {
  Q_OBJECT

private slots:
  void model() {
    QVERIFY(rc::check("a project action runs only where the user trusts the project, however trust changes", [] {
      Model initial;
      Sut sut;
      rc::state::check(initial, sut, rc::state::gen::execOneOfWithArgs<Go, Go, Mark, Run, Run, Answer, Refuse>());
    }));
  }
};

HAL_C2_PROP_MAIN(WorkspaceTrustProp)
#include "tst_WorkspaceTrustProp.moc"

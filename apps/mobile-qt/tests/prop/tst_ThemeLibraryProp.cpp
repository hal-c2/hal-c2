// This device's saved themes (ThemeController: saveCustom, duplicate,
// duplicateStandard, removeCustom) against a model of which themes are saved.
// The user saves new themes under names that collide with each other and with
// the built-ins, duplicates any theme offered and the standard look, removes
// saved themes, edit them in place, paste theme files in, flip the system between
// light and dark, and (once) an old install has a saved theme that took the standard look's id. After every step
// the saved ids are the ones the model says, each is stored once, a theme saved
// or duplicated as new never takes the standard look's id or an id already
// stored, and a copy of the standard look draws the standard colors whatever is
// saved.
//
// The editor and the import dialog against the Theme editor plugin they belong
// to (followEditorPlugin), on a fake MC that starts and stops it: whatever the
// user had open, an import that failed or waits on a conflict included, is
// closed and forgotten once the plugin stops, and starting it again opens
// nothing.

#include "Prop.h"

#include <QJsonDocument>
#include <QTemporaryDir>

#include <memory>

#include "FakeMc.h"
#include "McClient.h"
#include "McPluginController.h"
#include "NativeShell.h"
#include "ShellStore.h"
#include "SettingsController.h"
#include "ShellBridge.h"
#include "ThemeController.h"

namespace prop = halc2::prop;

namespace {

const QString kStandard = QStringLiteral("hal-c2");
const QStringList kNames{QStringLiteral("Aurora"), QStringLiteral("HAL-C2"), QStringLiteral("Aurora copy"), QStringLiteral("Nord"),
                         QStringLiteral("Default")};

struct Model {
  QStringList builtIns;   // the ids the built-in themes offer
  int saved = 0;          // how many themes are stored on this device
  bool imposter = false;  // an old install's saved theme was put in, once
  int imports = 0;        // theme files pasted in, which name the next one
};

// The app's theme controller on a home of its own, with the system light.
struct Sut {
  QTemporaryDir home;
  ShellBridge bridge;
  NativeShell native{&bridge};
  QMap<bool, QVariantMap> standard;  // by whether the system is dark: the standard look's colors

  Sut() {
    settings()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    for (const bool dark : {false, true}) {
      themes()->setSystemDark(dark);
      standard.insert(dark, themes()->draft(kStandard).value(QStringLiteral("colors")).toMap());
    }
    themes()->setSystemDark(false);
  }

  SettingsController* settings() { return native.controller<SettingsController>(); }
  ThemeController* themes() { return native.controller<ThemeController>(); }

  QJsonArray stored() { return settings()->deviceSettings().value(QStringLiteral("customThemes")).toArray(); }
  QStringList storedIds() {
    QStringList ids;
    for (const QJsonValue& value : stored()) ids.append(value.toObject().value(QLatin1String("id")).toString());
    return ids;
  }
  QStringList builtInIds() {
    QStringList ids;
    for (const QVariant& entry : themes()->available()) {
      const QVariantMap map = entry.toMap();
      if (map.value(QStringLiteral("source")) == QLatin1String("builtIn")) ids.append(map.value(QStringLiteral("id")).toString());
    }
    return ids;
  }
};

QVariantMap draft(const QString& label, const QString& appearance) {
  return {{QStringLiteral("label"), label},
          {QStringLiteral("appearance"), appearance},
          {QStringLiteral("colors"), QVariantMap{{QStringLiteral("canvas"), QStringLiteral("#101010")}, {QStringLiteral("accent"), QStringLiteral("#ff8800")}}}};
}

using Command = rc::state::Command<Model, Sut>;

// Each stored id is stored once, and as many are stored as the model says.
void verify(const Model& m, Sut& sut) {
  const QStringList ids = sut.storedIds();
  RC_ASSERT(QSet<QString>(ids.begin(), ids.end()).size() == ids.size());
  RC_ASSERT(int(ids.size()) == m.saved);
}

// What a new id may not be: one stored, a built-in's, or the standard look's.
void checkNew(const Model& m, const QStringList& before, const QString& id) {
  RC_ASSERT(!id.isEmpty());
  RC_ASSERT(id != kStandard);
  RC_ASSERT(!before.contains(id));
  RC_ASSERT(!m.builtIns.contains(id));
}

// A new theme under a name that may be taken.
struct Save : Command {
  QString name;
  bool darkTheme;
  explicit Save(const Model&) : name(kNames.at(*rc::gen::inRange<int>(0, int(kNames.size())))), darkTheme(*rc::gen::arbitrary<bool>()) {}
  void apply(Model& m) const override { m.saved++; }
  void run(const Model& m0, Sut& sut) const override {
    const QStringList before = sut.storedIds();
    const QString id = sut.themes()->saveCustom(draft(name, darkTheme ? QStringLiteral("dark") : QStringLiteral("light")));
    checkNew(m0, before, id);
    Model expected = m0;
    apply(expected);
    verify(expected, sut);
  }
  void show(std::ostream& os) const override { os << "Save(" << name.toStdString() << (darkTheme ? ", dark" : ", light") << ")"; }
};

// An editable copy of any theme offered: a built-in, or one saved. The standard
// look is copied by DuplicateStandard, so an imposter's id is not offered here.
struct Duplicate : Command {
  int pick;
  explicit Duplicate(const Model&) : pick(*rc::gen::inRange<int>(0, 1000)) {}
  void apply(Model& m) const override { m.saved++; }
  void run(const Model& m0, Sut& sut) const override {
    const QStringList before = sut.storedIds();
    QStringList offered = m0.builtIns + before;
    offered.removeAll(kStandard);
    const QString source = offered.at(pick % offered.size());
    const QString id = sut.themes()->duplicate(source);
    checkNew(m0, before, id);
    Model expected = m0;
    apply(expected);
    verify(expected, sut);
  }
  void show(std::ostream& os) const override { os << "Duplicate(" << pick << ")"; }
};

// A copy of the standard look as drawn now, whatever themes are saved.
struct DuplicateStandard : Command {
  void apply(Model& m) const override { m.saved++; }
  void run(const Model& m0, Sut& sut) const override {
    const QStringList before = sut.storedIds();
    const QString id = sut.themes()->duplicateStandard();
    checkNew(m0, before, id);
    RC_ASSERT(sut.themes()->draft(id).value(QStringLiteral("colors")).toMap() == sut.standard.value(sut.themes()->appearance() == QLatin1String("dark")));
    Model expected = m0;
    apply(expected);
    verify(expected, sut);
  }
  void show(std::ostream& os) const override { os << "DuplicateStandard"; }
};

struct Remove : Command {
  int pick;
  explicit Remove(const Model&) : pick(*rc::gen::inRange<int>(0, 1000)) {}
  void checkPreconditions(const Model& m) const override { RC_PRE(m.saved > 0); }
  void apply(Model& m) const override { m.saved--; }
  void run(const Model& m0, Sut& sut) const override {
    const QStringList before = sut.storedIds();
    RC_ASSERT(sut.themes()->removeCustom(before.at(pick % before.size())));
    Model expected = m0;
    apply(expected);
    verify(expected, sut);
  }
  void show(std::ostream& os) const override { os << "Remove(" << pick << ")"; }
};

struct SetDark : Command {
  bool dark;
  explicit SetDark(const Model&) : dark(*rc::gen::arbitrary<bool>()) {}
  void apply(Model&) const override {}
  void run(const Model& m0, Sut& sut) const override {
    sut.themes()->setSystemDark(dark);
    verify(m0, sut);
  }
  void show(std::ostream& os) const override { os << "SetDark(" << dark << ")"; }
};

// A saved theme edited in place: its draft carries its id, so nothing new is stored
// and the ids stay the same, an imposter's among them.
struct Edit : Command {
  int pick;
  explicit Edit(const Model&) : pick(*rc::gen::inRange<int>(0, 1000)) {}
  void checkPreconditions(const Model& m) const override { RC_PRE(m.saved > 0); }
  void apply(Model&) const override {}
  void run(const Model& m0, Sut& sut) const override {
    const QStringList before = sut.storedIds();
    const QString target = before.at(pick % before.size());
    QVariantMap edited = draft(QStringLiteral("Edited"), QStringLiteral("dark"));
    edited.insert(QStringLiteral("id"), target);
    RC_ASSERT(sut.themes()->saveCustom(edited) == target);
    RC_ASSERT(sut.storedIds() == before);
    verify(m0, sut);
  }
  void show(std::ostream& os) const override { os << "Edit(" << pick << ")"; }
};

// A theme file pasted in under a name of its own, sometimes asking for the standard
// look's id: it is added, or refused for that id.
struct Import : Command {
  int n;
  bool claimsStandard;
  explicit Import(const Model& m) : n(m.imports), claimsStandard(*rc::gen::arbitrary<bool>()) {}
  void apply(Model& m) const override {
    m.imports++;
    if (!claimsStandard) m.saved++;
  }
  void run(const Model& m0, Sut& sut) const override {
    const QStringList before = sut.storedIds();
    QJsonObject file{{QStringLiteral("version"), 1},
                     {QStringLiteral("name"), QStringLiteral("Imported %1").arg(n)},
                     {QStringLiteral("appearance"), QStringLiteral("dark")},
                     {QStringLiteral("colors"), QJsonObject{{QStringLiteral("canvas"), QStringLiteral("#101010")}}}};
    if (claimsStandard) file.insert(QStringLiteral("id"), kStandard);
    RC_ASSERT(sut.themes()->importText(QString::fromUtf8(QJsonDocument(file).toJson())) == !claimsStandard);
    sut.themes()->clearImport();
    if (!claimsStandard) {
      QStringList fresh = sut.storedIds();
      for (const QString& id : before) fresh.removeOne(id);
      RC_ASSERT(fresh.size() == 1);
      checkNew(m0, before, fresh.first());
    }
    Model expected = m0;
    apply(expected);
    verify(expected, sut);
  }
  void show(std::ostream& os) const override { os << "Import(" << n << (claimsStandard ? ", hal-c2" : "") << ")"; }
};

// An install from before the standard look's id was kept from new themes.
struct Imposter : Command {
  void checkPreconditions(const Model& m) const override { RC_PRE(!m.imposter); }
  void apply(Model& m) const override {
    m.imposter = true;
    m.saved++;
  }
  void run(const Model& m0, Sut& sut) const override {
    QJsonObject device = sut.settings()->deviceSettings();
    QJsonArray saved = device.value(QStringLiteral("customThemes")).toArray();
    saved.append(QJsonObject{{QStringLiteral("id"), kStandard},
                             {QStringLiteral("label"), QStringLiteral("Imposter")},
                             {QStringLiteral("appearance"), QStringLiteral("dark")},
                             {QStringLiteral("colors"), QJsonObject{{QStringLiteral("canvas"), QStringLiteral("#112233")}}}});
    device.insert(QStringLiteral("customThemes"), saved);
    sut.settings()->setDeviceSettings(device);
    // With no theme chosen, the no-id draft is the standard look drawn, not the imposter.
    sut.themes()->choose(QString());
    {
      const QVariantMap noId = sut.themes()->draft(QString());
      RC_ASSERT(noId.value(QStringLiteral("id")).toString().isEmpty());
      RC_ASSERT(noId.value(QStringLiteral("colors")).toMap() ==
                sut.standard.value(sut.themes()->appearance() == QLatin1String("dark")));
    }
    Model expected = m0;
    apply(expected);
    verify(expected, sut);
  }
  void show(std::ostream& os) const override { os << "Imposter"; }
};

// The editor's draft against its open/closed state. `editing` and `opened` name the draft by its
// label; kBase is the draft the toggle opens on. Closing drops the draft, but a close by a press
// outside (hideEditor) keeps it when it differs from what the editor opened on.
const QString kBase = QStringLiteral("<base>");

struct EditorModel {
  bool open = false;
  QString editing;  // empty: no draft
  QString opened;
};

using EditorCommand = rc::state::Command<EditorModel, Sut>;

void verifyEditor(const EditorModel& m, Sut& sut) {
  RC_ASSERT(sut.themes()->editorOpen() == m.open);
  const QVariantMap held = sut.themes()->editing();
  if (m.editing.isEmpty()) {
    RC_ASSERT(held.isEmpty());
  } else if (m.editing == kBase) {
    RC_ASSERT(!held.isEmpty());
  } else {
    RC_ASSERT(held == draft(m.editing, QStringLiteral("dark")));
  }
}

struct ToggleEditor : EditorCommand {
  void apply(EditorModel& m) const override {
    if (m.open) {
      m.open = false;
      m.editing.clear();
      m.opened.clear();
      return;
    }
    if (m.editing.isEmpty()) m.editing = m.opened = kBase;
    m.open = true;
  }
  void run(const EditorModel& m0, Sut& sut) const override {
    sut.themes()->setEditorOpen(!m0.open);
    EditorModel expected = m0;
    apply(expected);
    verifyEditor(expected, sut);
  }
  void show(std::ostream& os) const override { os << "ToggleEditor"; }
};

struct OpenOn : EditorCommand {
  QString label;
  explicit OpenOn(const EditorModel&) : label(kNames.at(*rc::gen::inRange<int>(0, int(kNames.size())))) {}
  void apply(EditorModel& m) const override {
    m.open = true;
    m.editing = m.opened = label;
  }
  void run(const EditorModel& m0, Sut& sut) const override {
    sut.themes()->edit(draft(label, QStringLiteral("dark")));
    EditorModel expected = m0;
    apply(expected);
    verifyEditor(expected, sut);
  }
  void show(std::ostream& os) const override { os << "OpenOn(" << label.toStdString() << ")"; }
};

struct Change : EditorCommand {
  QString label;
  explicit Change(const EditorModel&) : label(kNames.at(*rc::gen::inRange<int>(0, int(kNames.size())))) {}
  void checkPreconditions(const EditorModel& m) const override { RC_PRE(m.open); }
  void apply(EditorModel& m) const override { m.editing = label; }
  void run(const EditorModel& m0, Sut& sut) const override {
    sut.themes()->setEditing(draft(label, QStringLiteral("dark")));
    EditorModel expected = m0;
    apply(expected);
    verifyEditor(expected, sut);
  }
  void show(std::ostream& os) const override { os << "Change(" << label.toStdString() << ")"; }
};

struct HideEditor : EditorCommand {
  void checkPreconditions(const EditorModel& m) const override { RC_PRE(m.open); }
  void apply(EditorModel& m) const override {
    m.open = false;
    if (m.editing == m.opened) m.editing.clear();
  }
  void run(const EditorModel& m0, Sut& sut) const override {
    sut.themes()->hideEditor();
    EditorModel expected = m0;
    apply(expected);
    verifyEditor(expected, sut);
  }
  void show(std::ostream& os) const override { os << "HideEditor"; }
};

// --- The Theme editor plugin starting and stopping ---------------------------------------

const QString kPlugin = QStringLiteral("theme-editor");

struct PluginModel {
  bool running = true;
  bool editor = false;     // the editor is open
  bool dialog = false;     // the import dialog is open
  bool error = false;      // an import stopped, saying why
  bool conflict = false;   // an import waits on a theme already installed
  bool installed = false;  // the theme file the user imports has been added
};

// The app's theme controller in a shell on a fake MC whose Theme editor plugin
// the commands start and stop.
struct PluginSut {
  QTemporaryDir home;
  FakeMc mc;
  std::unique_ptr<ShellBridge> bridge;
  std::unique_ptr<NativeShell> native;
  QSet<int> shapes;  // the `plugins` shapes the shell follows
  bool running = true;

  PluginSut() {
    mc.onShape(QStringLiteral("plugins"), [this](int id, const QJsonObject&) {
      shapes.insert(id);
      announce(id);
    });
    mc.onRpc(QStringLiteral("plugins.file"), [this](const FakeMc::Rpc& rpc) { mc.refuse(rpc, QStringLiteral("no files")); });
  }

  void announce(int id) {
    const QJsonObject plugin{{QStringLiteral("id"), kPlugin},
                             {QStringLiteral("name"), QStringLiteral("Theme editor")},
                             {QStringLiteral("status"), running ? QStringLiteral("running") : QStringLiteral("stopped")},
                             {QStringLiteral("revision"), QStringLiteral("r1")}};
    mc.send({{QStringLiteral("t"), QStringLiteral("plugins")}, {QStringLiteral("id"), id}, {QStringLiteral("plugins"), QJsonArray{plugin}}});
  }

  // A fresh shell on a fresh home, the plugin running.
  void reset() {
    native.reset();
    bridge.reset();
    QDir(home.path()).removeRecursively();
    shapes.clear();
    running = true;
    bridge = std::make_unique<ShellBridge>();
    native = std::make_unique<NativeShell>(bridge.get());
    native->setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    settings()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    native->restoreWindows();
    native->open(mc.origin(), QStringLiteral("mc-token"));
    if (!prop::until([this] { return native->isActive() && native->store()->synchronized(); })) qFatal("the shell did not start");
    if (!prop::until([this] { return plugins()->isRunning(kPlugin); })) qFatal("the plugin did not start");
  }

  // The MC says the plugin started or stopped, and the shell has heard it.
  void setRunning(bool on) {
    running = on;
    for (const int id : std::as_const(shapes)) announce(id);
    RC_ASSERT(prop::until([this, on] { return plugins()->isRunning(kPlugin) == on; }));
  }

  SettingsController* settings() { return native->controller<SettingsController>(); }
  ThemeController* themes() { return native->controller<ThemeController>(); }
  McPluginController* plugins() { return native->controller<McPluginController>(); }
};

using PluginCommand = rc::state::Command<PluginModel, PluginSut>;

void verifyPlugin(const PluginModel& m, PluginSut& sut) {
  ThemeController* themes = sut.themes();
  RC_ASSERT(sut.plugins()->isRunning(kPlugin) == m.running);
  RC_ASSERT(themes->editorOpen() == m.editor);
  RC_ASSERT(themes->importOpen() == m.dialog);
  RC_ASSERT(themes->importError().isEmpty() == !m.error);
  RC_ASSERT(themes->importConflicts().isEmpty() == !m.conflict);
  // What the plugin's parts showed went with it.
  if (!m.running) {
    RC_ASSERT(!themes->editorOpen());
    RC_ASSERT(!themes->importOpen());
    RC_ASSERT(themes->importError().isEmpty());
    RC_ASSERT(themes->importConflicts().isEmpty());
  }
}

// Runs `act` on the shell, then checks it against the model `command` makes of `m0`.
template <typename C, typename Act>
void step(const C& command, const PluginModel& m0, PluginSut& sut, Act act) {
  act();
  PluginModel expected = m0;
  command.apply(expected);
  verifyPlugin(expected, sut);
}

struct StopPlugin : PluginCommand {
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(m.running); }
  void apply(PluginModel& m) const override {
    m.running = m.editor = m.dialog = m.error = m.conflict = false;
  }
  void run(const PluginModel& m0, PluginSut& sut) const override { step(*this, m0, sut, [&] { sut.setRunning(false); }); }
  void show(std::ostream& os) const override { os << "StopPlugin"; }
};

struct StartPlugin : PluginCommand {
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(!m.running); }
  void apply(PluginModel& m) const override { m.running = true; }
  void run(const PluginModel& m0, PluginSut& sut) const override { step(*this, m0, sut, [&] { sut.setRunning(true); }); }
  void show(std::ostream& os) const override { os << "StartPlugin"; }
};

// The editor's toggle, offered only while the plugin runs.
struct TogglePluginEditor : PluginCommand {
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(m.running); }
  void apply(PluginModel& m) const override { m.editor = !m.editor; }
  void run(const PluginModel& m0, PluginSut& sut) const override {
    step(*this, m0, sut, [&] { sut.themes()->setEditorOpen(!m0.editor); });
  }
  void show(std::ostream& os) const override { os << "ToggleEditor"; }
};

// Appearance's Import theme, shown only while the plugin runs.
struct OpenImport : PluginCommand {
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(m.running); }
  void apply(PluginModel& m) const override {
    m.dialog = true;
    m.error = m.conflict = false;
  }
  void run(const PluginModel& m0, PluginSut& sut) const override {
    step(*this, m0, sut, [&] {
      sut.themes()->clearImport();
      sut.themes()->setImportOpen(true);
    });
  }
  void show(std::ostream& os) const override { os << "OpenImport"; }
};

// The dialog closed by the user: a conflict still waiting is cancelled.
struct CloseImport : PluginCommand {
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(m.running && m.dialog); }
  void apply(PluginModel& m) const override {
    m.dialog = false;
    if (m.conflict) m.error = m.conflict = false;
  }
  void run(const PluginModel& m0, PluginSut& sut) const override {
    step(*this, m0, sut, [&] {
      sut.themes()->setImportOpen(false);
      if (!sut.themes()->importConflicts().isEmpty()) sut.themes()->resolveImport(QStringLiteral("cancel"));
    });
  }
  void show(std::ostream& os) const override { os << "CloseImport"; }
};

// Something pasted into the dialog that is no theme file.
struct ImportBroken : PluginCommand {
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(m.running && m.dialog); }
  void apply(PluginModel& m) const override {
    m.error = true;
    m.conflict = false;
  }
  void run(const PluginModel& m0, PluginSut& sut) const override {
    step(*this, m0, sut, [&] { RC_ASSERT(!sut.themes()->importText(QStringLiteral("{ not a theme"))); });
  }
  void show(std::ostream& os) const override { os << "ImportBroken"; }
};

// One theme file pasted into the dialog: added the first time, a conflict after.
struct ImportTheme : PluginCommand {
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(m.running && m.dialog); }
  void apply(PluginModel& m) const override {
    m.error = false;
    m.conflict = m.installed;
    m.installed = true;
  }
  void run(const PluginModel& m0, PluginSut& sut) const override {
    step(*this, m0, sut, [&] {
      const QJsonObject file{{QStringLiteral("version"), 1},
                             {QStringLiteral("id"), QStringLiteral("mine")},
                             {QStringLiteral("name"), QStringLiteral("Mine")},
                             {QStringLiteral("appearance"), QStringLiteral("dark")},
                             {QStringLiteral("colors"), QJsonObject{{QStringLiteral("canvas"), QStringLiteral("#101010")}}}};
      RC_ASSERT(sut.themes()->importText(QString::fromUtf8(QJsonDocument(file).toJson())) == !m0.installed);
    });
  }
  void show(std::ostream& os) const override { os << "ImportTheme"; }
};

// The conflict answered: update, copy or cancel.
struct ResolveImport : PluginCommand {
  QString choice = *rc::gen::element(QStringLiteral("update"), QStringLiteral("copy"), QStringLiteral("cancel"));
  void checkPreconditions(const PluginModel& m) const override { RC_PRE(m.running && m.dialog && m.conflict); }
  void apply(PluginModel& m) const override { m.error = m.conflict = false; }
  void run(const PluginModel& m0, PluginSut& sut) const override {
    step(*this, m0, sut, [&] { sut.themes()->resolveImport(choice); });
  }
  void show(std::ostream& os) const override { os << "ResolveImport(" << choice.toStdString() << ")"; }
};

}  // namespace

class ThemeLibraryProp : public QObject {
  Q_OBJECT

private slots:
  void library() {
    QVERIFY(rc::check("saved themes keep their ids unique, and never take the standard look's", [] {
      Sut sut;
      Model model;
      model.builtIns = sut.builtInIds();
      rc::state::check(model, sut, rc::state::gen::execOneOfWithArgs<Save, Save, Duplicate, Duplicate, DuplicateStandard, Remove, SetDark, Imposter, Edit, Import>());
    }));
  }

  void editor() {
    QVERIFY(rc::check("the editor keeps its changes across a press outside, and lets them go any other way", [] {
      Sut sut;
      EditorModel model;
      rc::state::check(model, sut, rc::state::gen::execOneOfWithArgs<ToggleEditor, ToggleEditor, OpenOn, Change, Change, HideEditor>());
    }));
  }

  void plugin() {
    PluginSut sut;
    QVERIFY(rc::check("what the Theme editor plugin showed closes when it stops, and stays closed when it starts", [&sut] {
      sut.reset();
      rc::state::check(PluginModel{}, sut,
                       rc::state::gen::execOneOfWithArgs<StopPlugin, StartPlugin, TogglePluginEditor, OpenImport, OpenImport, CloseImport,
                                                         ImportBroken, ImportTheme, ImportTheme, ResolveImport>());
    }));
  }
};

HAL_C2_PROP_MAIN(ThemeLibraryProp)
#include "tst_ThemeLibraryProp.moc"

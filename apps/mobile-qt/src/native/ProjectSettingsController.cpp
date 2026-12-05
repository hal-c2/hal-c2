// Settings → Project: the picked logical project's name and icon, which
// every checkout in the scope takes (`project.update` on each, in turn), its
// workspace trust, checkouts and removing them (ProjectController asks first), and how new
// threads start: the model, permissions, workspace, worktree submodules and
// where sessions load the project's environment from, and whether its agents
// run in the sandbox and which more hosts they reach, as the project's overrides or, with no project picked, the environments'
// defaults (kept off General, whose page holds
// only this device's settings).
//
// Publishes `projectSettings`: {open, status (pick | empty | missing |
// checkout-missing | ready), message (what shows instead of the project),
// name, icon: {label, emoji, custom}, checkouts: [{key, environment, path}]
// (listed when there are several), note (where its other settings are), removal:
// {title, description, button},
// available (an environment is connected), and each default (model,
// permissions, workspace, submodules, environment): {value, label, mixed, resettable},
// the model's also {automatic, none (no providers), models: [{key, label}],
// inheritance (while inspected): {layers: [{key, label, value, effective}],
// overridingProjects: [{projectId, environmentId, title, value}]}},
// and the others' {options: [{value, label, description}]}, the environment's
// also {file} (the dotenv file, relative to the checkout)}, and sandbox:
// {value, label, options, mixed, resettable, hosts: [host], hostsMixed, reason}.
//
// Actions (`projectSettings.`): `rename {title}`, `icon {emoji | icon |
// faviconPath}` (without one, back to automatic), `remove {key}` (one checkout, else every
// checkout in the scope), `model {key}` ("" for automatic), `permissions
// {value}`, `workspace {value}`, `submodules {value}`, `environment {value}`,
// `environmentFile {file}` ("" for .env), `sandbox {value}` ("off", "os" or
// "microvm"; legacy booleans accepted),
// `allowedHosts {hosts}` (one text, hosts separated by commas, spaces or
// lines), `reset {key}` (model | permissions | workspace | submodules |
// environment | sandbox), `inspect {key}` ("model" shows where
// the default model comes from, anything else hides it), `clearOverride
// {environmentId, projectId}` (a project's model override, from the
// environment's view).

#include <QJsonArray>
#include <QJsonObject>
#include <QPointer>
#include <QRegularExpression>
#include <QVariantMap>

#include <functional>

#include "NativeController.h"
#include "NativeShell.h"
#include "NavigationController.h"
#include "McClient.h"
#include "ProjectController.h"
#include "SettingsScopeController.h"
#include "ShellBridge.h"
#include "ShellStore.h"
#include "SidebarController.h"
#include "ToastController.h"

namespace {

const QString kKey = QStringLiteral("projectSettings");
const QString kSection = QStringLiteral("/settings/projects");
const QString kModel = QStringLiteral("defaultModelSelection");
const QString kEnvironmentFile = QStringLiteral("projectEnvironmentFile");
const QString kDefaultEnvironmentFile = QStringLiteral(".env");
// Never file-backed: a checkout must not turn its own sandbox off.
const QString kSandbox = QStringLiteral("agentSandbox");
const QString kAllowedHosts = QStringLiteral("agentSandboxAllowedHosts");

QString at(const QJsonObject& object, const char* key) {
  return object.value(QLatin1String(key)).toString();
}

// The hosts a typed list names: split on commas, spaces and lines, each once,
// in the order typed. The MC judges what each one allows.
QJsonArray parseHosts(const QString& typed) {
  QStringList hosts;
  static const QRegularExpression separators(QStringLiteral("[,\\s]+"));
  for (const QString& host : typed.split(separators, Qt::SkipEmptyParts)) {
    if (!hosts.contains(host)) hosts.append(host);
  }
  return QJsonArray::fromStringList(hosts);
}

struct Option {
  QString value, label, description;
};

// A default a row edits: its settings key, its choices, and what applies
// when the environment leaves it unset. A file-backed one's unset defers to the
// checkout's hal-c2.json, so resetting the environment's value clears it rather
// than writing the built-in.
struct Choice {
  QString key;
  QString builtIn;
  QList<Option> options;
  bool fileBacked = true;
};

const QHash<QString, Choice>& choices() {
  static const QHash<QString, Choice> map{
      {QStringLiteral("permissions"),
       {QStringLiteral("defaultRuntimeMode"),
        QStringLiteral("full-access"),
        {{QStringLiteral("approval-required"), QStringLiteral("Supervised"), QStringLiteral("Ask before commands and file changes.")},
         {QStringLiteral("auto-accept-edits"), QStringLiteral("Auto-accept edits"), QStringLiteral("Auto-approve edits, ask before other actions.")},
         {QStringLiteral("auto"), QStringLiteral("Auto"), QStringLiteral("Supported providers approve routine actions; others still ask.")},
         {QStringLiteral("full-access"), QStringLiteral("Full access"), QStringLiteral("Allow commands and edits without prompts.")}},
        false}},
      {QStringLiteral("workspace"),
       {QStringLiteral("defaultThreadEnvMode"),
        QStringLiteral("local"),
        {{QStringLiteral("local"), QStringLiteral("Current checkout"), {}}, {QStringLiteral("worktree"), QStringLiteral("New worktree"), {}}}}},
      {QStringLiteral("submodules"),
       {QStringLiteral("worktreeSubmodules"),
        QStringLiteral("recursive"),
        {{QStringLiteral("recursive"), QStringLiteral("Recursive"), {}},
         {QStringLiteral("top-level"), QStringLiteral("Top level only"), {}},
         {QStringLiteral("none"), QStringLiteral("Skip"), {}}}}},
      // Never file-backed: a checkout must not turn on running its own configuration.
      {QStringLiteral("environment"),
       {QStringLiteral("projectEnvironment"),
        QStringLiteral("off"),
        {{QStringLiteral("off"), QStringLiteral("Off"), QStringLiteral("Agents get only the environment's own variables.")},
         {QStringLiteral("auto"), QStringLiteral("mise and direnv"), QStringLiteral("What mise and an allowed .envrc set in the thread's checkout.")},
         {QStringLiteral("dotenv"), QStringLiteral("A dotenv file"), QStringLiteral("The variables of one file in the thread's checkout.")}},
        false}},
  };
  return map;
}

// The project's value of `key` (its override), else the environment's.
QJsonValue effective(const QJsonObject& settings, const QString& projectId, const QString& key) {
  if (!projectId.isEmpty()) {
    const QJsonValue own = SettingsScopeController::overrideOf(settings, projectId, key);
    if (!own.isUndefined()) return own;
  }
  return settings.value(key);
}

QString keyOf(const QJsonObject& selection) {
  return selection.isEmpty() ? QString() : at(selection, "instanceId") + QLatin1Char(':') + at(selection, "model");
}

QString providerName(const QJsonObject& entry) {
  return at(entry, "displayName").isEmpty() ? at(entry, "instanceId") : at(entry, "displayName");
}

// The providers a new thread can start with.
QJsonArray usable(const QJsonArray& providers) {
  QJsonArray result;
  for (const QJsonValue& value : providers) {
    const QJsonObject entry = value.toObject();
    if (!entry.value(QLatin1String("enabled")).toBool(true) || !entry.value(QLatin1String("installed")).toBool(true)) continue;
    if (at(entry, "availability") == QLatin1String("unavailable")) continue;
    result.append(entry);
  }
  return result;
}

bool offers(const QJsonArray& providers, const QString& instanceId, const QString& model) {
  for (const QJsonValue& value : usable(providers)) {
    const QJsonObject entry = value.toObject();
    if (at(entry, "instanceId") != instanceId) continue;
    for (const QJsonValue& slug : entry.value(QLatin1String("models")).toArray()) {
      if (at(slug.toObject(), "slug") == model) return true;
    }
  }
  return false;
}

// What the icon row says: the chosen icon, the chosen file, or Automatic.
QString iconLabel(const QJsonObject& row) {
  const QJsonObject icon = row.value(QLatin1String("projectIcon")).toObject();
  const QString monogram = at(icon, "monogramText").isEmpty() ? at(icon, "text") : at(icon, "monogramText");
  if (at(icon, "kind") == QLatin1String("emoji")) return at(icon, "emoji");
  if (!monogram.isEmpty()) return monogram + QStringLiteral(" · ") + at(icon, "color");
  if (at(icon, "kind") == QLatin1String("lucide")) return at(icon, "name") + QStringLiteral(" · ") + at(icon, "color");
  return at(row, "faviconPath").isEmpty() ? QStringLiteral("Automatic") : at(row, "faviconPath");
}

}  // namespace

class ProjectSettingsController : public QObject, public NativeController {
public:
  ProjectSettingsController(ShellBridge* bridge, McClient* client, ShellStore* store, QObject* parent)
      : QObject(parent), m_bridge(bridge), m_client(client), m_store(store) {}

  void activate() override {
    if (m_active) return;
    m_active = true;
    auto* navigation = NativeShell::of(this)->controller<NavigationController>();
    const auto route = [this, navigation] {
      const bool open = navigation->route().kind == QLatin1String("settings") && navigation->route().section == kSection;
      if (open == m_open) return;
      m_open = open;
      publish();
    };
    connect(navigation, &NavigationController::changed, this, route);
    // A window restored on this page has its route before this activates.
    route();
    connect(scope(), &SettingsScopeController::changed, this, &ProjectSettingsController::publish);
    // Names, icons and checkouts arrive as rows.
    connect(m_store, &ShellStore::changed, this, [this] {
      QMetaObject::invokeMethod(this, &ProjectSettingsController::publish, Qt::QueuedConnection);
    });
    publish();
  }

  bool handle(const QString& action, const QVariant& payload) override {
    if (!m_active || !action.startsWith(kKey + QLatin1Char('.'))) return false;
    const QString name = action.mid(kKey.size() + 1);
    const QVariantMap input = payload.toMap();
    if (!m_open) return true;
    if (name == QLatin1String("rename")) {
      rename(input.value(QStringLiteral("title")).toString().trimmed());
    } else if (name == QLatin1String("icon")) {
      // An emoji typed here, an icon as the picker made it (IdentityController),
      // or an image file of the project; none of them is back to automatic.
      const QString emoji = input.value(QStringLiteral("emoji")).toString().trimmed();
      const QJsonObject picked = QJsonObject::fromVariantMap(input.value(QStringLiteral("icon")).toMap());
      const QString image = input.value(QStringLiteral("faviconPath")).toString().trimmed();
      update({{QStringLiteral("projectIcon"), !picked.isEmpty() ? QJsonValue(picked)
                                              : emoji.isEmpty() ? QJsonValue(QJsonValue::Null)
                                                                : QJsonValue(QJsonObject{{QStringLiteral("kind"), QStringLiteral("emoji")},
                                                                                         {QStringLiteral("emoji"), emoji}})},
              {QStringLiteral("faviconPath"), image.isEmpty() ? QJsonValue(QJsonValue::Null) : QJsonValue(image)}},
             QStringLiteral("Failed to update project icon"));
    } else if (name == QLatin1String("remove")) {
      remove(input.value(QStringLiteral("key")).toString());
    } else if (name == QLatin1String("trust")) {
      update({{QStringLiteral("trusted"), input.value(QStringLiteral("value")).toBool()}}, QStringLiteral("Failed to update project trust"));
    } else if (name == QLatin1String("model")) {
      setModel(input.value(QStringLiteral("key")).toString());
    } else if (name == QLatin1String("sandbox")) {
      const QVariant saved = input.value(QStringLiteral("value"));
      const QString named = saved.toString();
      const QString tier = named == QLatin1String("microvm") ? QStringLiteral("microvm")
                           : named == QLatin1String("off") || (named.isEmpty() && !saved.toBool()) ? QStringLiteral("off")
                                                                                                  : QStringLiteral("os");
      set(kSandbox, tier);
    } else if (name == QLatin1String("allowedHosts")) {
      set(kAllowedHosts, parseHosts(input.value(QStringLiteral("hosts")).toString()));
    } else if (name == QLatin1String("environmentFile")) {
      const QString file = input.value(QStringLiteral("file")).toString().trimmed();
      set(kEnvironmentFile, file.isEmpty() ? kDefaultEnvironmentFile : file);
    } else if (choices().contains(name)) {
      const Choice& choice = choices().value(name);
      const QString value = input.value(QStringLiteral("value")).toString();
      if (std::none_of(choice.options.cbegin(), choice.options.cend(), [&value](const Option& option) { return option.value == value; })) {
        return true;
      }
      set(choice.key, value);
    } else if (name == QLatin1String("reset")) {
      reset(input.value(QStringLiteral("key")).toString());
    } else if (name == QLatin1String("inspect")) {
      // Where a default comes from ("model"); anything else closes it.
      m_inspecting = input.value(QStringLiteral("key")).toString() == QLatin1String("model") ? QStringLiteral("model") : QString();
      publish();
    } else if (name == QLatin1String("clearOverride")) {
      // One project's override of the default model, from the environment's view.
      const QString projectId = input.value(QStringLiteral("projectId")).toString();
      const QString environmentId = input.value(QStringLiteral("environmentId")).toString();
      if (projectId.isEmpty() || scope()->projectScope() || !scope()->targets().contains(environmentId)) return true;
      const QJsonObject held = scope()->settings(environmentId).value_or(QJsonObject());
      scope()->write([projectId, held](QJsonObject settings, const QString&) {
        // Only the environment that holds it.
        if (settings != held) return settings;
        return SettingsScopeController::withOverride(settings, projectId, kModel, QJsonValue(QJsonValue::Undefined));
      });
    }
    return true;
  }

private:
  SettingsScopeController* scope() const { return NativeShell::of(this)->controller<SettingsScopeController>(); }
  ToastController* toasts() const { return NativeShell::of(this)->controller<ToastController>(); }

  // The picked project's checkouts in the scope, and whether others lie
  // outside it; none when no project is picked or it is gone.
  QList<sidebar::Project> members(bool* others = nullptr) const {
    const sidebar::ProjectGroup* group = NativeShell::of(this)->sidebar()->group(scope()->projectKey());
    QList<sidebar::Project> result;
    if (group == nullptr) return result;
    const QString environment = scope()->environmentFilter();
    for (const sidebar::Project& member : group->members) {
      if (environment.isEmpty() || member.environmentId == environment) result.append(member);
    }
    if (others) *others = result.size() < group->members.size();
    return result;
  }

  QString displayName() const {
    const sidebar::ProjectGroup* group = NativeShell::of(this)->sidebar()->group(scope()->projectKey());
    return group ? group->summary.value(QStringLiteral("displayName")).toString() : QString();
  }

  void rename(const QString& title) {
    if (title.isEmpty()) {
      toasts()->show(QStringLiteral("warning"), QStringLiteral("Project title cannot be empty"));
      publish();
      return;
    }
    const QList<sidebar::Project> checkouts = members();
    if (std::all_of(checkouts.cbegin(), checkouts.cend(), [&title](const sidebar::Project& member) { return member.title == title; })) return;
    update({{QStringLiteral("title"), title}}, QStringLiteral("Failed to rename project"));
  }

  // A name or icon is each checkout's own field, so it goes to every one;
  // one on an environment that is not connected stops it before it starts.
  void update(const QJsonObject& fields, const QString& failureTitle) {
    const QList<sidebar::Project> checkouts = members();
    if (checkouts.isEmpty()) return;
    for (const sidebar::Project& member : checkouts) {
      if (m_store->environmentOnline(member.environmentId)) continue;
      toasts()->error(failureTitle, QStringLiteral("Connect %1 and try again.").arg(scope()->label(member.environmentId)));
      publish();
      return;
    }
    send(checkouts, fields, failureTitle, checkouts.size() > 1);
  }

  void send(QList<sidebar::Project> rest, const QJsonObject& fields, const QString& failureTitle, bool several) {
    if (rest.isEmpty()) return;
    const sidebar::Project member = rest.takeFirst();
    QJsonObject command = fields;
    command.insert(QStringLiteral("type"), QStringLiteral("project.update"));
    command.insert(QStringLiteral("projectId"), member.id);
    const QPointer<ProjectSettingsController> self(this);
    m_client->call(this, member.environmentId, QStringLiteral("projects.mutate"), command,
                   [self, rest, fields, failureTitle, several, member](const QJsonValue&, const std::optional<QString>& error) {
                     if (!self) return;
                     if (error) {
                       // Earlier checkouts took it; say where it stopped.
                       self->toasts()->error(several ? QStringLiteral("%1 on %2").arg(failureTitle, self->scope()->label(member.environmentId))
                                                     : failureTitle,
                                             *error);
                       self->publish();
                       return;
                     }
                     self->send(rest, fields, failureTitle, several);
                   });
  }

  void remove(const QString& key) {
    bool others = false;
    const QList<sidebar::Project> checkouts = members(&others);
    QStringList keys;
    QString title = displayName();
    for (const sidebar::Project& member : checkouts) {
      if (!key.isEmpty() && member.key() != key) continue;
      keys.append(member.key());
      if (!key.isEmpty()) title = member.title;
    }
    if (keys.isEmpty()) return;
    const bool whole = keys.size() == checkouts.size();
    NativeShell::of(this)->controller<ProjectController>()->askToRemove(
        keys, others || !whole ? QStringLiteral("checkout") : QStringLiteral("project"), title);
  }

  // Writes `key` for the scope: the project's override, or the environments' value.
  void set(const QString& key, const QJsonValue& value, const QString& failureTitle = {}) {
    scope()->write(
        [key, value](QJsonObject settings, const QString& projectId) {
          if (!projectId.isEmpty()) return SettingsScopeController::withOverride(settings, projectId, key, value);
          settings.insert(key, value);
          return settings;
        },
        failureTitle);
  }

  // A model every selected environment can start threads with, or automatic.
  void setModel(const QString& key) {
    if (key.isEmpty()) {
      set(kModel, QJsonValue::Null);
      return;
    }
    const qsizetype colon = key.indexOf(QLatin1Char(':'));
    if (colon <= 0) return;
    const QString instanceId = key.left(colon);
    const QString model = key.mid(colon + 1);
    for (const QString& environmentId : scope()->targets()) {
      if (offers(scope()->providers(environmentId), instanceId, model)) continue;
      toasts()->error(QStringLiteral("Default model not saved"),
                      QStringLiteral("This model is unavailable on %1. Select that environment to choose its model separately.")
                          .arg(scope()->label(environmentId)));
      publish();
      return;
    }
    set(kModel, QJsonObject{{QStringLiteral("instanceId"), instanceId}, {QStringLiteral("model"), model}});
  }

  void reset(const QString& name) {
    QString key;
    QJsonValue value = QJsonValue::Null;
    if (name == QLatin1String("model")) {
      key = kModel;
    } else if (name == QLatin1String("sandbox")) {
      key = kSandbox;
      value = QStringLiteral("off");
    } else if (choices().contains(name)) {
      const Choice& choice = choices().value(name);
      key = choice.key;
      if (!choice.fileBacked) value = choice.builtIn;
    } else {
      return;
    }
    scope()->write([key, value](QJsonObject settings, const QString& projectId) {
      if (!projectId.isEmpty()) return SettingsScopeController::withOverride(settings, projectId, key, QJsonValue(QJsonValue::Undefined));
      settings.insert(key, value);
      return settings;
    });
  }

  // Whether the row has something to reset: a project's override, or an
  // environment value off its default.
  bool resettable(const QString& key, const QJsonValue& fallback) const {
    const auto reading = scope()->read([key, fallback](const QJsonObject& settings, const QString& projectId) {
      if (!projectId.isEmpty()) return QJsonValue(!SettingsScopeController::overrideOf(settings, projectId, key).isUndefined());
      const QJsonValue value = settings.value(key);
      return QJsonValue(!value.isUndefined() && !value.isNull() && value != fallback);
    });
    return reading.mixed || reading.value.toBool();
  }

  QVariantMap choiceRow(const QString& name) const {
    const Choice& choice = choices().value(name);
    const auto reading = scope()->read([&choice](const QJsonObject& settings, const QString& projectId) {
      const QJsonValue value = effective(settings, projectId, choice.key);
      return value.isString() ? value : QJsonValue(choice.builtIn);
    });
    const QString value = reading.mixed || scope()->targets().isEmpty() ? QString() : reading.value.toString();
    QString label = scope()->targets().isEmpty() ? QStringLiteral("Unavailable") : QStringLiteral("Mixed");
    QVariantList options;
    for (const Option& option : choice.options) {
      if (option.value == value) label = option.label;
      options.append(QVariantMap{{QStringLiteral("value"), option.value},
                                 {QStringLiteral("label"), option.label},
                                 {QStringLiteral("description"), option.description}});
    }
    return {{QStringLiteral("value"), value},
            {QStringLiteral("label"), label},
            {QStringLiteral("mixed"), reading.mixed},
            {QStringLiteral("resettable"), resettable(choice.key, choice.fileBacked ? QJsonValue(QJsonValue::Null) : QJsonValue(choice.builtIn))},
            {QStringLiteral("options"), options}};
  }

  // The saved containment tier, its allowed hosts, and why a checkout's
  // owning MC cannot make it, as that MC names on its project row.
  QVariantMap sandboxRow(const QList<sidebar::Project>& checkouts) const {
    const auto reading = scope()->read([](const QJsonObject& settings, const QString& projectId) {
      const QJsonValue saved = effective(settings, projectId, kSandbox);
      const QString tier = saved.toBool() || saved == QJsonValue(QStringLiteral("os")) ? QStringLiteral("os")
                           : saved == QJsonValue(QStringLiteral("microvm")) ? QStringLiteral("microvm")
                                                                            : QStringLiteral("off");
      return QJsonValue(tier);
    });
    const QString value = reading.mixed ? QString() : reading.value.toString(QStringLiteral("off"));
    const QString label = reading.mixed ? QStringLiteral("Mixed")
                          : value == QLatin1String("os") ? QStringLiteral("OS sandbox")
                          : value == QLatin1String("microvm") ? QStringLiteral("MicroVM")
                                                              : QStringLiteral("Off");
    const auto hosts = scope()->read([](const QJsonObject& settings, const QString& projectId) {
      const QJsonValue value = effective(settings, projectId, kAllowedHosts);
      return value.isArray() ? value : QJsonValue(QJsonArray());
    });
    QString reason;
    for (const sidebar::Project& member : checkouts) {
      const QJsonObject state = m_store->projectRow(member.environmentId, member.id).value(QLatin1String("agentSandbox")).toObject();
      reason = state.value(QLatin1String("on")).toBool() ? state.value(QLatin1String("reason")).toString() : QString();
      if (!reason.isEmpty()) break;
    }
    const QVariantList options{
        QVariantMap{{QStringLiteral("value"), QStringLiteral("off")}, {QStringLiteral("label"), QStringLiteral("Off")}},
        QVariantMap{{QStringLiteral("value"), QStringLiteral("os")}, {QStringLiteral("label"), QStringLiteral("OS sandbox")}},
        QVariantMap{{QStringLiteral("value"), QStringLiteral("microvm")}, {QStringLiteral("label"), QStringLiteral("MicroVM")}},
    };
    return {{QStringLiteral("value"), value},
            {QStringLiteral("label"), label},
            {QStringLiteral("options"), options},
            {QStringLiteral("mixed"), reading.mixed},
            {QStringLiteral("reason"), reason},
            {QStringLiteral("resettable"), resettable(kSandbox, QJsonValue(QStringLiteral("off")))},
            {QStringLiteral("hosts"), hosts.mixed ? QVariantList() : hosts.value.toArray().toVariantList()},
            {QStringLiteral("hostsMixed"), hosts.mixed}};
  }

  QVariantMap modelRow() const {
    const auto reading = scope()->read([](const QJsonObject& settings, const QString& projectId) {
      const QJsonValue value = effective(settings, projectId, kModel);
      return value.isObject() ? value : QJsonValue(QJsonValue::Null);
    });
    const QStringList targets = scope()->targets();
    const QString key = reading.mixed ? QString() : keyOf(reading.value.toObject());
    QVariantList models;
    QString label = targets.isEmpty() ? QStringLiteral("Unavailable") : reading.mixed ? QStringLiteral("Mixed") : QStringLiteral("Automatic");
    if (!targets.isEmpty()) {
      for (const QJsonValue& value : usable(scope()->providers(targets.first()))) {
        const QJsonObject entry = value.toObject();
        for (const QJsonValue& slug : entry.value(QLatin1String("models")).toArray()) {
          const QJsonObject model = slug.toObject();
          if (model.value(QLatin1String("isLegacy")).toBool()) continue;
          const QString modelKey = at(entry, "instanceId") + QLatin1Char(':') + at(model, "slug");
          const QString text = providerName(entry) + QStringLiteral(" · ") + (at(model, "name").isEmpty() ? at(model, "slug") : at(model, "name"));
          if (modelKey == key) label = text;
          models.append(QVariantMap{{QStringLiteral("key"), modelKey}, {QStringLiteral("label"), text}});
        }
      }
    }
    // A model no provider offers now still names itself.
    if (!key.isEmpty() && label == QLatin1String("Automatic")) label = key + QStringLiteral(" (Unavailable)");
    QVariantMap row{{QStringLiteral("value"), key},
                    {QStringLiteral("label"), label},
                    {QStringLiteral("mixed"), reading.mixed},
                    {QStringLiteral("automatic"), !reading.mixed && key.isEmpty()},
                    {QStringLiteral("none"), !targets.isEmpty() && models.isEmpty()},
                    {QStringLiteral("resettable"), resettable(kModel, QJsonValue(QJsonValue::Null))},
                    {QStringLiteral("models"), models}};
    if (m_inspecting == QLatin1String("model") && !targets.isEmpty()) row.insert(QStringLiteral("inheritance"), modelInheritance(targets.first(), models));
    return row;
  }

  // Where the first selected environment's default model comes from (the
  // layers it resolves through, top down, the
  // first one set being in effect; and from an environment's view, the
  // projects that override it.
  QVariantMap modelInheritance(const QString& environmentId, const QVariantList& models) const {
    const QJsonObject settings = scope()->settings(environmentId).value_or(QJsonObject());
    const auto named = [&models](const QJsonValue& value) {
      const QString key = keyOf(value.toObject());
      for (const QVariant& model : models) {
        if (model.toMap().value(QStringLiteral("key")) == key) return model.toMap().value(QStringLiteral("label")).toString();
      }
      return key;
    };
    const QString projectId = scope()->projectOn(environmentId);
    const QJsonValue own = projectId.isEmpty() ? QJsonValue(QJsonValue::Undefined) : SettingsScopeController::overrideOf(settings, projectId, kModel);
    const bool projectSet = own.isObject();
    const bool environmentSet = settings.value(kModel).isObject();
    const QString inherits = QStringLiteral("Inherits");
    const auto layer = [](const QString& key, const QString& label, const QString& value, bool effective) {
      return QVariantMap{{QStringLiteral("key"), key}, {QStringLiteral("label"), label}, {QStringLiteral("value"), value}, {QStringLiteral("effective"), effective}};
    };
    QVariantList layers;
    if (!projectId.isEmpty()) layers.append(layer(QStringLiteral("project"), QStringLiteral("Project"), projectSet ? named(own) : inherits, projectSet));
    layers.append(layer(QStringLiteral("environment"), scope()->label(environmentId), environmentSet ? named(settings.value(kModel)) : inherits,
                        !projectSet && environmentSet));
    // The checkout's hal-c2.json names no model: the layer is there, and inherits.
    if (!projectId.isEmpty()) layers.append(layer(QStringLiteral("hal-c2.json"), QStringLiteral("hal-c2.json"), inherits, false));
    layers.append(layer(QStringLiteral("built-in"), QStringLiteral("Default"), QStringLiteral("Automatic"), !projectSet && !environmentSet));
    QVariantList overriding;
    if (projectId.isEmpty()) {
      const QJsonObject overrides = settings.value(QLatin1String("projectSettingsOverrides")).toObject();
      for (auto it = overrides.constBegin(); it != overrides.constEnd(); ++it) {
        const QJsonValue value = it.value().toObject().value(kModel);
        if (!value.isObject()) continue;
        const QString title = at(m_store->projectRow(environmentId, it.key()), "title");
        overriding.append(QVariantMap{{QStringLiteral("projectId"), it.key()}, {QStringLiteral("environmentId"), environmentId},
                                      {QStringLiteral("title"), title.isEmpty() ? it.key() : title}, {QStringLiteral("value"), named(value)}});
      }
    }
    return {{QStringLiteral("layers"), layers}, {QStringLiteral("overridingProjects"), overriding}};
  }

  // What shows in place of the project, "" when it shows.
  std::pair<QString, QString> status(const QList<sidebar::Project>& checkouts) const {
    if (!scope()->projectScope()) {
      if (NativeShell::of(this)->sidebar()->groups().isEmpty()) {
        return {QStringLiteral("empty"), QStringLiteral("Add a project from the sidebar to configure it here.")};
      }
      return {QStringLiteral("pick"), QStringLiteral("Choose a project to manage its name, icon, checkouts and actions.")};
    }
    if (NativeShell::of(this)->sidebar()->group(scope()->projectKey()) == nullptr) {
      return {QStringLiteral("missing"), QStringLiteral("This project is no longer available.")};
    }
    if (checkouts.isEmpty()) {
      return {QStringLiteral("checkout-missing"), QStringLiteral("This checkout is no longer available in the selected project and environment.")};
    }
    return {QStringLiteral("ready"), {}};
  }

  void publish() {
    if (!m_active) return;
    if (!m_open) {
      m_bridge->publish(kKey, QVariantMap{{QStringLiteral("open"), false}});
      return;
    }
    bool others = false;
    const QList<sidebar::Project> checkouts = members(&others);
    const auto [state, message] = status(checkouts);
    QVariantMap published{{QStringLiteral("open"), true},
                          {QStringLiteral("status"), state},
                          {QStringLiteral("message"), message},
                          {QStringLiteral("available"), !scope()->targets().isEmpty()},
                          {QStringLiteral("model"), modelRow()}};
    for (const QString& name : {QStringLiteral("permissions"), QStringLiteral("workspace"), QStringLiteral("submodules"), QStringLiteral("environment")}) {
      published.insert(name, choiceRow(name));
    }
    QVariantMap environment = published.value(QStringLiteral("environment")).toMap();
    const auto file = scope()->read([](const QJsonObject& settings, const QString& projectId) {
      const QString value = effective(settings, projectId, kEnvironmentFile).toString().trimmed();
      return QJsonValue(value.isEmpty() ? kDefaultEnvironmentFile : value);
    });
    environment.insert(QStringLiteral("file"), file.mixed ? QString() : file.value.toString());
    published.insert(QStringLiteral("environment"), environment);
    published.insert(QStringLiteral("sandbox"), sandboxRow(checkouts));
    if (state == QLatin1String("ready")) {
      published.insert(QStringLiteral("note"), QStringLiteral("Can't find a setting? Keep this project picked above and hop to any other settings page."));
      // The icon of the first checkout whose environment is connected.
      sidebar::Project representative = checkouts.first();
      for (const sidebar::Project& member : checkouts) {
        if (m_store->environmentOnline(member.environmentId)) {
          representative = member;
          break;
        }
      }
      const QJsonObject row = m_store->projectRow(representative.environmentId, representative.id);
      bool custom = false;
      QVariantList listed;
      for (const sidebar::Project& member : checkouts) {
        const QJsonObject own = m_store->projectRow(member.environmentId, member.id);
        custom = custom || !own.value(QLatin1String("projectIcon")).isNull() && !own.value(QLatin1String("projectIcon")).isUndefined() ||
                 !at(own, "faviconPath").isEmpty();
        listed.append(QVariantMap{{QStringLiteral("key"), member.key()},
                                  {QStringLiteral("environment"), scope()->label(member.environmentId)},
                                  {QStringLiteral("path"), member.workspaceRoot}});
      }
      const int count = int(checkouts.size());
      published.insert(QStringLiteral("name"), displayName());
      published.insert(QStringLiteral("trusted"), std::all_of(checkouts.cbegin(), checkouts.cend(), [](const sidebar::Project& member) { return member.trusted; }));
      published.insert(QStringLiteral("icon"),
                       QVariantMap{{QStringLiteral("label"), iconLabel(row)},
                                   {QStringLiteral("emoji"), at(row.value(QLatin1String("projectIcon")).toObject(), "emoji")},
                                   {QStringLiteral("custom"), custom}});
      published.insert(QStringLiteral("checkouts"), listed);
      published.insert(
          QStringLiteral("removal"),
          QVariantMap{
              {QStringLiteral("title"), others ? QStringLiteral("Remove checkout")
                                        : count > 1 ? QStringLiteral("Remove this project everywhere")
                                                    : QStringLiteral("Remove project")},
              {QStringLiteral("description"),
               others ? QStringLiteral("Deletes the selected machine's checkout entries and their threads. Other machines and files on disk are not touched.")
               : count > 1
                   ? QStringLiteral("Deletes all %1 checkout entries and their threads on every machine. Files on disk are not touched.").arg(count)
                   : QStringLiteral("Deletes the project entry and its threads. Files on disk are not touched.")},
              {QStringLiteral("button"), others ? QStringLiteral("Remove checkout")
                                         : count > 1 ? QStringLiteral("Remove all entries")
                                                     : QStringLiteral("Remove project")}});
    }
    m_bridge->publish(kKey, published);
  }

  ShellBridge* m_bridge;
  McClient* m_client;
  ShellStore* m_store;
  bool m_active = false;
  bool m_open = false;
  // The default whose inheritance is shown ("model"), or none.
  QString m_inspecting;
};

namespace {

const NativeControllerRegistrar<ProjectSettingsController> registrar(QStringLiteral("projectSettings"), {kKey});

}  // namespace

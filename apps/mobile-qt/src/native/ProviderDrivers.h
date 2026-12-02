#pragma once

#include <QJsonObject>
#include <QJsonValue>
#include <QList>
#include <QPair>
#include <QSet>
#include <QString>
#include <QStringList>

// The provider drivers a user can add an instance of, with the settings each
// one's form shows. A driver's fields come from its plugin manifest, which
// the MC sends on each provider entry as `instanceSettings`
// (`manifestFields`); the table below is only the fallback for an MC (or a
// driver) that declares none, in the wording the manifests use.
namespace ProviderDrivers {

// One setting of a driver's `config` blob.
struct Field {
  QString key;
  QString label;
  QString description;
  QString placeholder;
  // text | password | select
  QString control = QStringLiteral("text");
  // A select's choices, {value, label}; the first is the default.
  QList<QPair<QString, QString>> options;
  // An emptied field is kept as "" rather than removed.
  bool keepEmpty = false;
  // The manifest declares a boolean: it edits as text (`true`/`false`)
  // and saves as a JSON boolean, the only kind the MC takes for it.
  bool boolean = false;
  // The manifest declares a number: it edits as text and saves as a
  // JSON number, the only kind the MC takes for it.
  bool number = false;
};

// An environment variable the driver's form asks for by name.
struct Variable {
  QString name;
  QString label;
  QString description;
  QString placeholder;
  bool sensitive = false;
};

// A custom model option the driver reads, and its usual choices
// (descriptor presets by kind).
struct Option {
  QString id;
  QString label;
  // select | boolean
  QString type;
  // {id, label}; `defaultChoice` names the default.
  QList<QPair<QString, QString>> choices;
  QString defaultChoice;
};

struct Driver {
  QString id;
  QString label;
  // "Early Access" and the like.
  QString badge;
  // Whether HAL-C2 lists an instance named after the driver without one
  // being added.
  bool builtIn = true;
  QList<Field> fields;
  QList<Variable> variables;
  QList<Option> options;
};

const QList<Driver>& all();
const Driver* find(const QString& id);

// The fields a provider entry's `instanceSettings` declare, in order: what
// the driver's plugin manifest says its instances need, which the MC also
// validates a save against. Hidden fields are saved, never shown.
QList<Field> manifestFields(const QJsonObject& entry);
// A driver's form fields: its manifest's, when `entry` declares any at
// all (a hidden-only declaration's form is empty), and the static
// table's otherwise.
QList<Field> formFields(const QString& driver, const QJsonObject& entry);

// What a field's typed text saves as: a JSON boolean for a boolean field
// (`true`/`false`, trimmed, any case), a JSON number for a number field
// (trimmed, finite), and the text itself otherwise — including words a
// boolean or number cannot take, which the MC then refuses.
QJsonValue fieldValue(const Field& field, const QString& text);

// A label as an instance id suffix: lower case, runs of other characters as
// one "_", at most 48 characters.
QString slug(const QString& label);
// The id for a new instance labelled `label`: the driver alone for its own
// label or none, else "<driver>_<slug>", numbered "_2", "_3", … past the taken
// ones; the ACP Registry has no instance of its own, so "acpRegistry_custom".
QString deriveId(const QString& driver, const QString& label, const QSet<QString>& taken);
// Why `id` cannot name a new instance, or empty.
QString validateId(const QString& id, const QSet<QString>& taken);

}  // namespace ProviderDrivers

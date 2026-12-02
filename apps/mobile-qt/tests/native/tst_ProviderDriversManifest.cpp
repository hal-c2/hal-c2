// A driver's form fields come from its plugin manifest, as the MC sends
// them on a provider entry (`instanceSettings`): order, wording, secret and
// choice controls and `clearWhenEmpty` are the manifest's, hidden fields are
// not shown, and the static table is only the fallback.

#include <QJsonArray>
#include <QJsonObject>
#include <QTest>

#include "ProviderDrivers.h"

namespace {

QJsonObject grokEntry() {
  return QJsonObject{{QStringLiteral("instanceId"), QStringLiteral("grok")},
                     {QStringLiteral("driver"), QStringLiteral("grok")},
                     {QStringLiteral("instanceSettings"),
                      QJsonArray{
                          QJsonObject{{QStringLiteral("key"), QStringLiteral("apiKey")},
                                      {QStringLiteral("label"), QStringLiteral("xAI API key")},
                                      {QStringLiteral("type"), QStringLiteral("secret")},
                                      {QStringLiteral("placeholder"), QStringLiteral("Optional")},
                                      {QStringLiteral("clearWhenEmpty"), QStringLiteral("omit")},
                                      {QStringLiteral("order"), 1}},
                          QJsonObject{{QStringLiteral("key"), QStringLiteral("binaryPath")},
                                      {QStringLiteral("label"), QStringLiteral("Grok binary")},
                                      {QStringLiteral("type"), QStringLiteral("text")},
                                      {QStringLiteral("description"), QStringLiteral("From the manifest.")},
                                      {QStringLiteral("placeholder"), QStringLiteral("grok")},
                                      {QStringLiteral("clearWhenEmpty"), QStringLiteral("persist")},
                                      {QStringLiteral("order"), 0}},
                          QJsonObject{{QStringLiteral("key"), QStringLiteral("enabled")},
                                      {QStringLiteral("label"), QStringLiteral("enabled")},
                                      {QStringLiteral("type"), QStringLiteral("boolean")},
                                      {QStringLiteral("hidden"), true}},
                          QJsonObject{{QStringLiteral("key"), QStringLiteral("authMethod")},
                                      {QStringLiteral("label"), QStringLiteral("Sign-in method")},
                                      {QStringLiteral("type"), QStringLiteral("choice")},
                                      {QStringLiteral("options"),
                                       QJsonArray{QJsonObject{{QStringLiteral("value"), QStringLiteral("oauth")},
                                                              {QStringLiteral("label"), QStringLiteral("OAuth")}}}},
                                      {QStringLiteral("order"), 2}},
                      }}};
}

QJsonObject grokEntryWithDisabledChoice() {
  const QJsonObject legacy{{QStringLiteral("value"), QStringLiteral("legacy")},
                           {QStringLiteral("label"), QStringLiteral("Legacy")},
                           {QStringLiteral("disabled"), true}};
  const QJsonObject oauth{{QStringLiteral("value"), QStringLiteral("oauth")},
                          {QStringLiteral("label"), QStringLiteral("OAuth")}};
  const QJsonObject mode{{QStringLiteral("key"), QStringLiteral("mode")},
                         {QStringLiteral("label"), QStringLiteral("Mode")},
                         {QStringLiteral("type"), QStringLiteral("choice")},
                         {QStringLiteral("options"), QJsonArray{legacy, oauth}},
                         {QStringLiteral("order"), 4}};
  QJsonObject entry = grokEntry();
  QJsonArray settings = entry.value(QStringLiteral("instanceSettings")).toArray();
  settings.append(mode);
  entry.insert(QStringLiteral("instanceSettings"), settings);
  return entry;
}

QJsonObject hiddenOnlyEntry() {
  const QJsonObject field{{QStringLiteral("key"), QStringLiteral("apiKey")},
                          {QStringLiteral("label"), QStringLiteral("API key")},
                          {QStringLiteral("type"), QStringLiteral("secret")},
                          {QStringLiteral("hidden"), true}};
  return QJsonObject{{QStringLiteral("instanceSettings"), QJsonArray{field}}};
}

}  // namespace

class ProviderDriversManifest : public QObject {
  Q_OBJECT
 private slots:
  void manifestFieldsWinInTheirOrder() {
    const QList<ProviderDrivers::Field> fields = ProviderDrivers::formFields(QStringLiteral("grok"), grokEntry());
    QCOMPARE(fields.size(), 3);
    QCOMPARE(fields.at(0).key, QStringLiteral("binaryPath"));
    QCOMPARE(fields.at(0).label, QStringLiteral("Grok binary"));
    QCOMPARE(fields.at(0).description, QStringLiteral("From the manifest."));
    QVERIFY(fields.at(0).keepEmpty);
    QCOMPARE(fields.at(1).key, QStringLiteral("apiKey"));
    QCOMPARE(fields.at(1).control, QStringLiteral("password"));
    QCOMPARE(fields.at(2).key, QStringLiteral("authMethod"));
    QCOMPARE(fields.at(2).control, QStringLiteral("select"));
    QCOMPARE(fields.at(2).options.first().first, QStringLiteral("oauth"));
  }

  void aVisibleBooleanFieldSavesAsAJsonBoolean() {
    QJsonObject entry = grokEntry();
    QJsonArray settings = entry.value(QStringLiteral("instanceSettings")).toArray();
    settings.append(QJsonObject{{QStringLiteral("key"), QStringLiteral("telemetry")},
                                {QStringLiteral("label"), QStringLiteral("Telemetry")},
                                {QStringLiteral("type"), QStringLiteral("boolean")},
                                {QStringLiteral("order"), 3}});
    entry.insert(QStringLiteral("instanceSettings"), settings);

    const QList<ProviderDrivers::Field> fields = ProviderDrivers::formFields(QStringLiteral("grok"), entry);
    const ProviderDrivers::Field& boolean = fields.constLast();
    QCOMPARE(boolean.key, QStringLiteral("telemetry"));
    QVERIFY(boolean.boolean);
    QCOMPARE(ProviderDrivers::fieldValue(boolean, QStringLiteral("true")), QJsonValue(true));
    QCOMPARE(ProviderDrivers::fieldValue(boolean, QStringLiteral(" False ")), QJsonValue(false));
    QCOMPARE(ProviderDrivers::fieldValue(boolean, QString()), QJsonValue(QString()));
    // A word a boolean cannot take is passed on for the MC to refuse.
    QCOMPARE(ProviderDrivers::fieldValue(boolean, QStringLiteral("yes")), QJsonValue(QStringLiteral("yes")));

    const ProviderDrivers::Field& text = fields.constFirst();
    QVERIFY(!text.boolean);
    QCOMPARE(ProviderDrivers::fieldValue(text, QStringLiteral("true")), QJsonValue(QStringLiteral("true")));
  }

  void aVisibleNumberFieldSavesAsAJsonNumber() {
    QJsonObject entry = grokEntry();
    QJsonArray settings = entry.value(QStringLiteral("instanceSettings")).toArray();
    settings.append(QJsonObject{{QStringLiteral("key"), QStringLiteral("retries")},
                                {QStringLiteral("label"), QStringLiteral("Retries")},
                                {QStringLiteral("type"), QStringLiteral("number")},
                                {QStringLiteral("order"), 3}});
    entry.insert(QStringLiteral("instanceSettings"), settings);

    const QList<ProviderDrivers::Field> fields = ProviderDrivers::formFields(QStringLiteral("grok"), entry);
    const ProviderDrivers::Field& number = fields.constLast();
    QCOMPARE(number.key, QStringLiteral("retries"));
    QVERIFY(number.number);
    QCOMPARE(ProviderDrivers::fieldValue(number, QStringLiteral(" 3 ")), QJsonValue(3));
    QCOMPARE(ProviderDrivers::fieldValue(number, QStringLiteral("2.5")), QJsonValue(2.5));
    // A word a number cannot take is passed on for the MC to refuse.
    QCOMPARE(ProviderDrivers::fieldValue(number, QStringLiteral("many")), QJsonValue(QStringLiteral("many")));
    QCOMPARE(ProviderDrivers::fieldValue(number, QString()), QJsonValue(QString()));

    const ProviderDrivers::Field& text = fields.constFirst();
    QVERIFY(!text.number);
    QCOMPARE(ProviderDrivers::fieldValue(text, QStringLiteral("3")), QJsonValue(QStringLiteral("3")));
  }

  void disabledManifestOptionsAreNotOffered() {
    const QList<ProviderDrivers::Field> fields =
        ProviderDrivers::formFields(QStringLiteral("grok"), grokEntryWithDisabledChoice());
    QCOMPARE(fields.constLast().options.size(), 1);
    QCOMPARE(fields.constLast().options.first().first, QStringLiteral("oauth"));
  }

  void aHiddenOnlyDeclarationShowsNoStaticForm() {
    // A declaration whose fields are all hidden is still a declaration:
    // the static table's Grok binary field must not reappear in its place.
    QVERIFY(ProviderDrivers::formFields(QStringLiteral("grok"), hiddenOnlyEntry()).isEmpty());
  }

  void theStaticTableIsOnlyTheFallback() {
    const QList<ProviderDrivers::Field> fields = ProviderDrivers::formFields(QStringLiteral("grok"), QJsonObject{});
    QCOMPARE(fields.size(), 1);
    QCOMPARE(fields.first().key, QStringLiteral("binaryPath"));
    QCOMPARE(fields.first().label, QStringLiteral("Binary path"));
  }
};

QTEST_MAIN(ProviderDriversManifest)
#include "tst_ProviderDriversManifest.moc"

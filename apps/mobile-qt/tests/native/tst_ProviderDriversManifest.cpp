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

  void theStaticTableIsOnlyTheFallback() {
    const QList<ProviderDrivers::Field> fields = ProviderDrivers::formFields(QStringLiteral("grok"), QJsonObject{});
    QCOMPARE(fields.size(), 1);
    QCOMPARE(fields.first().key, QStringLiteral("binaryPath"));
    QCOMPARE(fields.first().label, QStringLiteral("Binary path"));
  }
};

QTEST_MAIN(ProviderDriversManifest)
#include "tst_ProviderDriversManifest.moc"

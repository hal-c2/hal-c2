// What tests/prop/tst_SpaceSearchLinksProp.cpp found in SpaceSearch and SpaceLinks.

#include <QtTest>

#include "SpaceController.h"

class SpaceSearchLinksRegression : public QObject {
  Q_OBJECT

private slots:
  // Opening another page's links kept the last page's rows until the new answer
  // came, so the panel listed the wrong page's backlinks under the new page.
  void anotherPageStartsEmpty() {
    SpaceLinks links;
    const auto first = links.open(QStringLiteral("space-1"), QStringLiteral("page-2"));
    QVERIFY(first.has_value());
    links.receivePage(first->token,
                      {{QStringLiteral("outgoing"), QJsonArray{QJsonObject{{QStringLiteral("targetTitle"), QStringLiteral("page-2")}}}},
                       {QStringLiteral("backlinks"), QJsonArray{QJsonObject{{QStringLiteral("sourceTitle"), QStringLiteral("page-2")}}}}});
    QCOMPARE(links.backlinks()->rowCount(), 1);

    // A refresh of the same page keeps what it shows until the answer comes.
    QVERIFY(links.refreshPage(QStringLiteral("space-1")).has_value());
    QCOMPARE(links.backlinks()->rowCount(), 1);

    QVERIFY(links.open(QStringLiteral("space-1"), QStringLiteral("page-1")).has_value());
    QCOMPARE(links.outgoing()->rowCount(), 0);
    QCOMPARE(links.backlinks()->rowCount(), 0);
    QVERIFY(links.loading());
  }

  // A refused search left the last query's results under "Search failed.", as if
  // they matched the query typed now.
  void aFailedSearchShowsNoResults() {
    SpaceSearch search;
    const auto alpha = search.run(QStringLiteral("space-1"), QStringLiteral("alpha"));
    QVERIFY(alpha.has_value());
    search.receive(alpha->token, {{QStringLiteral("results"), QJsonArray{QJsonObject{{QStringLiteral("pageId"), QStringLiteral("page-1")}}}}});
    QCOMPARE(search.results()->rowCount(), 1);

    // Typing on keeps the last results until the next answer comes.
    const auto beta = search.run(QStringLiteral("space-1"), QStringLiteral("beta"));
    QVERIFY(beta.has_value());
    QCOMPARE(search.results()->rowCount(), 1);

    search.failedRequest(beta->token);
    QVERIFY(search.failed());
    QCOMPARE(search.results()->rowCount(), 0);
  }
};

QTEST_GUILESS_MAIN(SpaceSearchLinksRegression)
#include "tst_SpaceSearchLinksRegression.moc"

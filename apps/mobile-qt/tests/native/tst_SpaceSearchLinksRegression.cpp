// What tests/prop/tst_SpaceSearchLinksProp.cpp and review found in SpaceSearch and
// SpaceLinks.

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

  // A wikilink opened whichever page of its title the hash gave first, not the
  // one the MC counts as the link's target: the oldest live one.
  void aTitleOpensItsOldestLivePage() {
    const auto page = [](const QString& title, const QString& createdAt, const QString& parent = {},
                         const QString& trashedAt = {}) {
      return QJsonObject{{QStringLiteral("title"), title},
                         {QStringLiteral("createdAt"), createdAt},
                         {QStringLiteral("parentPageId"), parent},
                         {QStringLiteral("trashedAt"), trashedAt}};
    };
    QHash<QString, QJsonObject> pages{
        {QStringLiteral("bin"), page(QStringLiteral("Bin"), QStringLiteral("2026-01-01"), {}, QStringLiteral("2026-02-01"))},
        // Older than every other Plan, but under a page in the trash.
        {QStringLiteral("under"), page(QStringLiteral("Plan"), QStringLiteral("2026-01-02"), QStringLiteral("bin"))},
        {QStringLiteral("b-first"), page(QStringLiteral("Plan"), QStringLiteral("2026-01-03"))},
        {QStringLiteral("blank"), page(QString(), QStringLiteral("2026-01-09"))},
    };
    // Same age as "b-first", so the id decides; the rest are younger.
    pages.insert(QStringLiteral("c-tie"), page(QStringLiteral("plan"), QStringLiteral("2026-01-03")));
    for (int i = 0; i < 20; ++i) {
      pages.insert(QStringLiteral("a-%1").arg(i), page(QStringLiteral(" PLAN "), QStringLiteral("2026-01-04")));
    }

    QCOMPARE(SpaceLinks::resolve(pages, {}, QStringLiteral("Plan")).pageId, QStringLiteral("b-first"));
    QCOMPARE(SpaceLinks::resolve(pages, {}, QStringLiteral("untitled")).pageId, QStringLiteral("blank"));
    const auto under = SpaceLinks::resolve(pages, QStringLiteral("under"), {});
    QVERIFY(under.pageId.isEmpty());
    QVERIFY(under.trashed);
    QVERIFY(SpaceLinks::resolve(pages, {}, QStringLiteral("Bin")).trashed);
    const auto gone = SpaceLinks::resolve(pages, {}, QStringLiteral("Gone"));
    QVERIFY(gone.pageId.isEmpty());
    QVERIFY(!gone.trashed);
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

  // Each refresh discarded the search still out and asked again, so writes faster
  // than the MC answered kept the results from ever showing. Now a refresh waits for
  // the answer and asks once more after it.
  void aRefreshWhileAskingAsksOnceMoreAfterTheAnswer() {
    const QString space = QStringLiteral("space-1");
    SpaceSearch search;
    const auto first = search.run(space, QStringLiteral("alpha"));
    QVERIFY(first.has_value());
    QVERIFY(!search.refresh(space).has_value());
    QVERIFY(!search.refresh(space).has_value());
    const auto again = search.receive(first->token, {{QStringLiteral("results"), QJsonArray{QJsonObject{{QStringLiteral("pageId"), QStringLiteral("page-1")}}}}});
    QCOMPARE(search.results()->rowCount(), 1);
    QVERIFY(again.has_value());
    QVERIFY(search.loading());
    QVERIFY(!search.receive(again->token, {}).has_value());

    SpaceLinks links;
    const auto dead = links.refreshDead(space);
    QVERIFY(dead.has_value());
    QVERIFY(!links.refreshDead(space).has_value());
    QVERIFY(links.receiveDead(dead->token, {}).has_value());

    const auto page = links.open(space, QStringLiteral("page-1"));
    QVERIFY(page.has_value());
    QVERIFY(!links.refreshPage(space).has_value());
    QVERIFY(links.receivePage(page->token, {}).has_value());
  }

  // A refusal of a question since asked again was said as a toast, though nothing
  // the user sees came from it.
  void anOlderQuestionsRefusalIsNobodysNews() {
    const QString space = QStringLiteral("space-1");
    SpaceSearch search;
    const auto alpha = search.run(space, QStringLiteral("alpha"));
    const auto beta = search.run(space, QStringLiteral("beta"));
    QVERIFY(!search.failedRequest(alpha->token));
    QVERIFY(!search.failed());
    QVERIFY(search.failedRequest(beta->token));

    SpaceLinks links;
    const auto first = links.open(space, QStringLiteral("page-1"));
    const auto second = links.open(space, QStringLiteral("page-2"));
    QVERIFY(!links.failedPage(first->token));
    QVERIFY(links.failedPage(second->token));
  }

  // A refused dead-link question said nothing in the panel, so a stale count looked
  // current.
  void aDeadLinkRefusalShowsUntilTheyAreRead() {
    const QString space = QStringLiteral("space-1");
    SpaceLinks links;
    const auto first = links.refreshDead(space);
    QVERIFY(links.failedDead(first->token));
    QVERIFY(links.failed());
    const auto second = links.refreshDead(space);
    QVERIFY(second.has_value());
    QVERIFY(links.failed());
    links.receiveDead(second->token, {{QStringLiteral("deadLinks"), QJsonArray{}}});
    QVERIFY(!links.failed());
  }
};

QTEST_GUILESS_MAIN(SpaceSearchLinksRegression)
#include "tst_SpaceSearchLinksRegression.moc"

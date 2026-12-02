// A Space's search and its links (SpaceSearch, SpaceLinks) as the user types, opens
// and closes the links and the MC writes, against a model of what they should see.
//
// Each answer the fake MC sends says what it was asked and how many writes it had
// seen. The user types queries, clears the search, opens and closes a page's links
// and leaves the Space while the MC writes (each write refreshed, as the controller
// does) and answers come late, out of order, or as refusals. After each step the
// search shows only rows for the query typed now (or, while a newer one is out, the
// last one's), none once a search is refused, the links only the shown page's,
// a spinner only while the newest question is out, and no answer older than the
// Space's dead links already shown replaces them. A refresh while its question is out
// asks nothing then and once more after the answer, so writes faster than the MC
// answers never keep a list from showing; a refusal of a question since asked again
// is nobody's news. Once a refresh is asked and every answer comes in, newest first,
// each list is the MC's answer as it is now.

#include "Prop.h"

#include <QAbstractItemModelTester>

#include <vector>

#include "SpaceController.h"

namespace {

const QString kSpace = QStringLiteral("space-1");
const QStringList kQueries{QString(), QStringLiteral("alpha"), QStringLiteral(" alpha "), QStringLiteral("beta"), QStringLiteral("  ")};
const QStringList kPages{QStringLiteral("page-1"), QStringLiteral("page-2")};

struct Model {
  QString query;
  QString shown;
  int writes = 0;
};

enum class Kind { Search, Page, Dead };

struct Sut {
  struct Waiting {
    Kind kind;
    int token;
    QJsonObject answer;
  };

  SpaceSearch search;
  SpaceLinks links;
  QAbstractItemModelTester results{search.results()};
  QAbstractItemModelTester outgoing{links.outgoing()};
  QAbstractItemModelTester backlinks{links.backlinks()};
  QAbstractItemModelTester dead{links.deadLinks()};
  std::vector<Waiting> waiting;
  // The newest question of each kind still out (0 for none), and whether the last
  // question of each was refused.
  int liveSearch = 0;
  int livePage = 0;
  int liveDead = 0;
  bool searchRefused = false;
  bool pageRefused = false;
  bool deadRefused = false;
  // How many writes the dead links shown had seen, -1 before any.
  int deadSeen = -1;
};

using Command = rc::state::Command<Model, Sut>;

// What the MC says, naming what it was asked and the writes it had seen.
QJsonObject answerTo(const Model& model, Kind kind, const QJsonObject& payload) {
  const QString seen = QString::number(model.writes);
  switch (kind) {
    case Kind::Search:
      return {{QStringLiteral("results"),
               QJsonArray{QJsonObject{{QStringLiteral("pageId"), QStringLiteral("page-1")},
                                      {QStringLiteral("title"), payload.value(QLatin1String("query")).toString()},
                                      {QStringLiteral("snippet"), seen},
                                      {QStringLiteral("matchedIn"), QStringLiteral("title")}}}}};
    case Kind::Page: {
      const QString page = payload.value(QLatin1String("pageId")).toString();
      return {{QStringLiteral("outgoing"), QJsonArray{QJsonObject{{QStringLiteral("blockId"), QStringLiteral("b1")},
                                                                  {QStringLiteral("raw"), seen},
                                                                  {QStringLiteral("targetTitle"), page}}}},
              {QStringLiteral("backlinks"), QJsonArray{QJsonObject{{QStringLiteral("sourcePageId"), QStringLiteral("page-3")},
                                                                   {QStringLiteral("sourceTitle"), page},
                                                                   {QStringLiteral("snippet"), seen}}}}};
    }
    case Kind::Dead:
      return {{QStringLiteral("deadLinks"), QJsonArray{QJsonObject{{QStringLiteral("raw"), seen}}}}};
  }
  return {};
}

template <typename Next>
void ask(const Model& model, Sut& sut, Kind kind, const Next& request) {
  if (!request) return;
  RC_ASSERT(request->payload.value(QLatin1String("spaceId")).toString() == kSpace);
  if (kind == Kind::Search) {
    sut.liveSearch = request->token;
    sut.searchRefused = false;
  } else if (kind == Kind::Page) {
    sut.livePage = request->token;
    sut.pageRefused = false;
  } else {
    sut.liveDead = request->token;
  }
  sut.waiting.push_back({kind, request->token, answerTo(model, kind, request->payload)});
}

QStringList column(SpaceRows* rows, const QString& key) {
  QStringList values;
  for (const QVariantMap& row : rows->rows()) values.append(row.value(key).toString());
  return values;
}

void check(const Model& model, Sut& sut) {
  const QString query = model.query.trimmed();
  RC_ASSERT(sut.search.query() == model.query);
  RC_ASSERT(sut.search.active() == !query.isEmpty());
  RC_ASSERT(sut.search.loading() == (sut.liveSearch != 0));
  RC_ASSERT(sut.search.failed() == sut.searchRefused);
  // The last query's rows stay while a newer one is out, so typing doesn't flicker;
  // otherwise every row is the current query's.
  if (sut.liveSearch == 0)
    for (const QString& title : column(sut.search.results(), QStringLiteral("title"))) RC_ASSERT(title == query);
  if (sut.searchRefused) RC_ASSERT(sut.search.results()->rowCount() == 0);
  if (query.isEmpty()) RC_ASSERT(sut.search.results()->rowCount() == 0);

  RC_ASSERT(sut.links.shown() == !model.shown.isEmpty());
  RC_ASSERT(sut.links.pageId() == model.shown);
  RC_ASSERT(sut.links.loading() == (sut.livePage != 0));
  RC_ASSERT(sut.links.failed() == (sut.pageRefused || sut.deadRefused));
  for (const QString& page : column(sut.links.outgoing(), QStringLiteral("targetTitle"))) RC_ASSERT(page == model.shown);
  for (const QString& page : column(sut.links.backlinks(), QStringLiteral("sourceTitle"))) RC_ASSERT(page == model.shown);

  const QStringList dead = column(sut.links.deadLinks(), QStringLiteral("raw"));
  RC_ASSERT(dead.size() <= 1);
  const int seen = dead.isEmpty() ? -1 : dead.first().toInt();
  RC_ASSERT(seen <= model.writes);
  if (seen >= 0) {
    RC_ASSERT(seen >= sut.deadSeen);
    sut.deadSeen = seen;
  }
}

// The MC answers one question; an answer asks what a refresh wanted meanwhile, and a
// refusal is said only for the question asked last, as the controller does.
void answer(const Model& model, Sut& sut, size_t index, bool refuse) {
  const Sut::Waiting waiting = sut.waiting.at(index);
  sut.waiting.erase(sut.waiting.begin() + static_cast<std::ptrdiff_t>(index));
  const auto settle = [&](int& live, bool* refused) {
    const bool current = waiting.token == live;
    if (current) {
      live = 0;
      if (refused) *refused = refuse;
    }
    return current;
  };
  switch (waiting.kind) {
    case Kind::Search: {
      const bool current = settle(sut.liveSearch, &sut.searchRefused);
      if (refuse) {
        RC_ASSERT(sut.search.failedRequest(waiting.token) == current);
      } else {
        const auto next = sut.search.receive(waiting.token, waiting.answer);
        if (!current) RC_ASSERT(!next);
        ask(model, sut, Kind::Search, next);
      }
      break;
    }
    case Kind::Page: {
      const bool current = settle(sut.livePage, &sut.pageRefused);
      if (refuse) {
        RC_ASSERT(sut.links.failedPage(waiting.token) == current);
      } else {
        const auto next = sut.links.receivePage(waiting.token, waiting.answer);
        if (!current) RC_ASSERT(!next);
        ask(model, sut, Kind::Page, next);
      }
      break;
    }
    case Kind::Dead: {
      const bool current = settle(sut.liveDead, nullptr);
      if (refuse) {
        RC_ASSERT(sut.links.failedDead(waiting.token) == current);
        if (current) sut.deadRefused = true;
      } else {
        if (current) sut.deadRefused = false;
        const auto next = sut.links.receiveDead(waiting.token, waiting.answer);
        if (!current) RC_ASSERT(!next);
        ask(model, sut, Kind::Dead, next);
      }
      break;
    }
  }
}

// What the controller asks after the MC writes, or the user refreshes the links. A
// question already out is not asked again yet.
void refresh(const Model& model, Sut& sut) {
  const auto coalesced = [&](Kind kind, int live, const auto& request) {
    if (live != 0) RC_ASSERT(!request);
    ask(model, sut, kind, request);
  };
  coalesced(Kind::Dead, sut.liveDead, sut.links.refreshDead(kSpace));
  coalesced(Kind::Search, sut.liveSearch, sut.search.refresh(kSpace));
  coalesced(Kind::Page, sut.livePage, sut.links.refreshPage(kSpace));
}

struct Type : Command {
  QString query = kQueries.at(*rc::gen::inRange<qsizetype>(0, kQueries.size()));

  void apply(Model& model) const override { model.query = query; }
  void run(const Model& before, Sut& sut) const override {
    const Model model = nextState(before);
    if (query.trimmed().isEmpty()) {
      sut.liveSearch = 0;
      sut.searchRefused = false;
    }
    ask(model, sut, Kind::Search, sut.search.run(kSpace, query));
    check(model, sut);
  }
  void show(std::ostream& os) const override { os << "Type(\"" << query.toStdString() << "\")"; }
};

struct ClearSearch : Command {
  void apply(Model& model) const override { model.query.clear(); }
  void run(const Model& before, Sut& sut) const override {
    sut.liveSearch = 0;
    sut.searchRefused = false;
    sut.search.clear();
    check(nextState(before), sut);
  }
  void show(std::ostream& os) const override { os << "ClearSearch"; }
};

struct OpenLinks : Command {
  QString page = kPages.at(*rc::gen::inRange<qsizetype>(0, kPages.size()));

  void apply(Model& model) const override { model.shown = page; }
  void run(const Model& before, Sut& sut) const override {
    const Model model = nextState(before);
    ask(model, sut, Kind::Page, sut.links.open(kSpace, page));
    check(model, sut);
  }
  void show(std::ostream& os) const override { os << "OpenLinks(" << page.toStdString() << ")"; }
};

struct CloseLinks : Command {
  void apply(Model& model) const override { model.shown.clear(); }
  void run(const Model& before, Sut& sut) const override {
    sut.livePage = 0;
    sut.pageRefused = false;
    sut.links.close();
    check(nextState(before), sut);
  }
  void show(std::ostream& os) const override { os << "CloseLinks"; }
};

// The user leaves the Space and comes back: everything shown goes, and the
// controller asks for the dead links again.
struct Leave : Command {
  void apply(Model& model) const override {
    model.query.clear();
    model.shown.clear();
  }
  void run(const Model& before, Sut& sut) const override {
    const Model model = nextState(before);
    sut.liveSearch = sut.livePage = sut.liveDead = 0;
    sut.searchRefused = sut.pageRefused = sut.deadRefused = false;
    sut.deadSeen = -1;
    sut.search.clear();
    sut.links.reset();
    ask(model, sut, Kind::Dead, sut.links.refreshDead(kSpace));
    check(model, sut);
  }
  void show(std::ostream& os) const override { os << "Leave"; }
};

struct Write : Command {
  void apply(Model& model) const override { model.writes++; }
  void run(const Model& before, Sut& sut) const override {
    const Model model = nextState(before);
    refresh(model, sut);
    check(model, sut);
  }
  void show(std::ostream& os) const override { os << "Write"; }
};

struct Answer : Command {
  int pick = *rc::gen::inRange(0, 8);
  bool refuse = *rc::gen::weightedElement<bool>({{1, true}, {4, false}});

  void run(const Model& model, Sut& sut) const override {
    if (!sut.waiting.empty()) answer(model, sut, static_cast<size_t>(pick) % sut.waiting.size(), refuse);
    check(model, sut);
  }
  void show(std::ostream& os) const override { os << "Answer(" << pick << (refuse ? " refused)" : ")"); }
};

// A refresh, then every answer in, newest first: each list is the MC's as it is now.
struct Settle : Command {
  void run(const Model& model, Sut& sut) const override {
    refresh(model, sut);
    while (!sut.waiting.empty()) answer(model, sut, sut.waiting.size() - 1, false);
    check(model, sut);
    const QString seen = QString::number(model.writes);
    RC_ASSERT(!sut.search.loading());
    RC_ASSERT(!sut.links.loading());
    RC_ASSERT(!sut.links.failed());
    RC_ASSERT(column(sut.links.deadLinks(), QStringLiteral("raw")) == QStringList{seen});
    const QString query = model.query.trimmed();
    RC_ASSERT(column(sut.search.results(), QStringLiteral("snippet")) == (query.isEmpty() ? QStringList{} : QStringList{seen}));
    RC_ASSERT(column(sut.links.outgoing(), QStringLiteral("raw")) == (model.shown.isEmpty() ? QStringList{} : QStringList{seen}));
    RC_ASSERT(sut.links.backlinks()->rowCount() == (model.shown.isEmpty() ? 0 : 1));
  }
  void show(std::ostream& os) const override { os << "Settle"; }
};

}  // namespace

class SpaceSearchLinksProp : public QObject {
  Q_OBJECT

private slots:
  void searchAndLinks() {
    QVERIFY(rc::check("search and links show what was asked last, whatever order the answers come in", [] {
      Model model;
      Sut sut;
      rc::state::check(model, sut,
                       rc::state::gen::execOneOfWithArgs<Type, Type, ClearSearch, OpenLinks, CloseLinks, Leave, Write, Write, Answer, Answer,
                                                         Answer, Settle>());
    }));
  }
};

HAL_C2_PROP_MAIN(SpaceSearchLinksProp)
#include "tst_SpaceSearchLinksProp.moc"

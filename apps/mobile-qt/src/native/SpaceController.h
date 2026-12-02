#pragma once

#include <QAbstractListModel>
#include <QDateTime>
#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QList>
#include <QObject>
#include <QSet>
#include <QString>
#include <QTimer>
#include <QVariantMap>

#include <functional>
#include <optional>

#include "NativeController.h"

class McClient;
class ShellBridge;
class ShellStore;

// One stream of a Space as the MC sends it (the `spaces` index, or a
// `space:<id>`): its entities by kind and id, and where a `sub` resumes. A
// snapshot replaces the copy once its last part lands; events apply
// HalC2.Patch in log order and skip what the copy already holds (a frame sent
// again on a reconnect); a catch-up split over frames is applied as one.
class SpaceStream {
public:
  // The `sub` resume: no offset without a copy, else its offset and handle.
  // Starts a catch-up.
  QJsonObject subscribing();
  // Applies a frame; true when an entity changed.
  bool receive(const QJsonObject& frame);
  void clear() { *this = SpaceStream(); }

  bool live() const { return m_live; }
  bool hasCopy() const { return m_offset >= 0; }
  qint64 offset() const { return m_offset; }
  const QHash<QString, QJsonObject>& of(const QString& kind) const;
  QJsonObject entity(const QString& kind, const QString& id) const { return of(kind).value(id); }

private:
  bool events(const QJsonArray& events);

  QHash<QString, QHash<QString, QJsonObject>> m_entities;
  QHash<QString, QHash<QString, QJsonObject>> m_incoming;
  QList<QJsonArray> m_catchUp;
  qint64 m_offset = -1;
  QString m_handle;
  bool m_catchingUp = false;
  bool m_live = false;
};

// A list of rows keyed by their `id`, each a map of the roles it names.
// setRows changes it in place: rows that went are removed, rows that came are
// inserted, a row that moved is moved, and only a row whose roles changed is
// redrawn, so delegates (a block being edited) keep their state.
class SpaceRows : public QAbstractListModel {
  Q_OBJECT
  Q_PROPERTY(int count READ rowCount NOTIFY countChanged)

public:
  SpaceRows(const QList<QByteArray>& roles, QObject* parent = nullptr);

  void setRows(const QList<QVariantMap>& rows);
  const QList<QVariantMap>& rows() const { return m_rows; }
  Q_INVOKABLE int indexOf(const QString& id) const;
  Q_INVOKABLE QVariantMap get(int row) const { return m_rows.value(row); }

  int rowCount(const QModelIndex& parent = QModelIndex()) const override;
  QVariant data(const QModelIndex& index, int role) const override;
  QHash<int, QByteArray> roleNames() const override;

signals:
  void countChanged();

private:
  QList<QByteArray> m_roles;
  QList<QVariantMap> m_rows;
};

// A page's history as the user looks through it: its versions a stretch at a
// time, and the one being read. The MC keeps it (features/space/page-history.feature)
// and it is never on the stream, so this holds only what was asked for. It sends
// nothing itself: what changes it hands back the request to send, whose answer
// comes back with its token. An answer to anything since replaced is dropped, and
// only one stretch is asked for at a time, so a refresh wanted meanwhile follows
// the answer, however many were wanted.
//
// Rows:
//   versions {id, version, at, byAgent, byUpdate, byFile, threadTitle, restoredFromAt}:
//            newest first, the first being the page as it is now; byFile when the
//            project file it is wrote it
//   blocks   the version being read, as SpacePages' blocks
class SpaceHistory : public QObject {
  Q_OBJECT
  Q_PROPERTY(bool shown READ shown NOTIFY changed)
  Q_PROPERTY(QString pageId READ pageId NOTIFY changed)
  Q_PROPERTY(SpaceRows* versions READ versions CONSTANT)
  Q_PROPERTY(SpaceRows* blocks READ blocks CONSTANT)
  Q_PROPERTY(bool loading READ loading NOTIFY changed)
  // The last stretch asked for did not come.
  Q_PROPERTY(bool failed READ failed NOTIFY changed)
  Q_PROPERTY(bool hasMore READ hasMore NOTIFY changed)
  // A version was chosen; `version` is {version, at, title} once it has come.
  Q_PROPERTY(bool reading READ reading NOTIFY changed)
  Q_PROPERTY(QVariantMap version READ version NOTIFY changed)

public:
  struct Request {
    int token = 0;
    QJsonObject payload;
  };
  using Next = std::optional<Request>;

  // `imageFields` is what a block showing an image says of it (SpacePages::imageFields).
  SpaceHistory(std::function<QString(const QString& pageId)> titleOf,
               std::function<QVariantMap(const QString& imageId)> imageFields, QObject* parent = nullptr);

  bool shown() const { return !m_pageId.isEmpty(); }
  QString pageId() const { return m_pageId; }
  SpaceRows* versions() const { return m_versions; }
  SpaceRows* blocks() const { return m_blocks; }
  bool loading() const { return m_listToken != 0; }
  bool failed() const { return m_failed; }
  bool hasMore() const { return m_nextBefore >= 0; }
  bool reading() const { return m_reading; }
  QVariantMap version() const { return m_version; }

  // Starts over on the newest versions of `pageId`.
  Next open(const QString& pageId);
  void close();
  // The next stretch, when there is one and none is on its way.
  Next more();
  // The versions held, anew: the page was written. Waits for a stretch on its way.
  Next refresh();
  // The answer to a `space.page.history`, and what to ask next.
  Next receive(int token, const QJsonObject& result);
  Next failed(int token);

  // Asks for one version to read, and leaves the one being read.
  Request read(qint64 version);
  void stopReading();
  // The answer to a `space.page.version`. A failed one goes back to the list.
  void receiveVersion(int token, const QJsonObject& result);
  void failedVersion(int token);
  // The images of the version being read, which want addresses as the page's own do.
  QStringList imagesRead() const;
  // The version's rows anew: a title, an image or its address moved on.
  void repaint();

signals:
  void changed();
  // A version with images came: they want addresses.
  void imagesArrived();

private:
  Next settled();

  std::function<QString(const QString&)> m_titleOf;
  std::function<QVariantMap(const QString&)> m_imageFields;
  SpaceRows* m_versions;
  SpaceRows* m_blocks;
  QString m_pageId;
  int m_tokens = 0;
  int m_listToken = 0;
  int m_readToken = 0;
  bool m_appending = false;
  bool m_stale = false;
  bool m_failed = false;
  bool m_reading = false;
  qint64 m_nextBefore = -1;
  bool m_refreshing = false;
  QVariantMap m_version;
  QJsonArray m_read;
};

// Full-text search state for the open Space (`space.search`), exposed as `Spaces.search`.
class SpaceSearch : public QObject {
  Q_OBJECT
  Q_PROPERTY(QString query READ query NOTIFY changed)
  Q_PROPERTY(bool active READ active NOTIFY changed)
  Q_PROPERTY(bool loading READ loading NOTIFY changed)
  Q_PROPERTY(bool failed READ failed NOTIFY changed)
  Q_PROPERTY(SpaceRows* results READ results CONSTANT)

public:
  struct Request {
    int token = 0;
    QJsonObject payload;
  };
  using Next = std::optional<Request>;

  explicit SpaceSearch(QObject* parent = nullptr);

  QString query() const { return m_query; }
  bool active() const { return !m_query.trimmed().isEmpty(); }
  bool loading() const { return m_loading; }
  bool failed() const { return m_failed; }
  SpaceRows* results() const { return m_results; }

  Next run(const QString& spaceId, const QString& query);
  // Asks again for the query, or, while it is out, once more after its answer: a slow
  // MC still answers instead of every refresh discarding the answer before it lands.
  Next refresh(const QString& spaceId);
  void clear();
  // Takes the answer; returns what a refresh asked for meanwhile.
  Next receive(int token, const QJsonObject& result);
  // Whether the refused question was the one asked last: an older one's is nobody's news.
  bool failedRequest(int token);

signals:
  void changed();

private:
  SpaceRows* m_results;
  QString m_query;
  QString m_spaceId;
  int m_token = 0;
  bool m_loading = false;
  bool m_again = false;
  bool m_failed = false;
};

// Page link graph (outgoing links, backlinks, Space dead links), exposed as `Spaces.links`.
class SpaceLinks : public QObject {
  Q_OBJECT
  Q_PROPERTY(bool shown READ shown NOTIFY changed)
  Q_PROPERTY(QString pageId READ pageId NOTIFY changed)
  Q_PROPERTY(bool loading READ loading NOTIFY changed)
  Q_PROPERTY(bool failed READ failed NOTIFY changed)
  Q_PROPERTY(int deadCount READ deadCount NOTIFY changed)
  Q_PROPERTY(SpaceRows* outgoing READ outgoing CONSTANT)
  Q_PROPERTY(SpaceRows* backlinks READ backlinks CONSTANT)
  Q_PROPERTY(SpaceRows* deadLinks READ deadLinks CONSTANT)

public:
  struct Request {
    int token = 0;
    QJsonObject payload;
  };
  using Next = std::optional<Request>;

  explicit SpaceLinks(QObject* parent = nullptr);

  // The page a link opens among `pages`: a live page's id, or none with
  // `trashed` set when the only pages it names are hidden by the trash.
  struct Target {
    QString pageId;
    bool trashed = false;
  };
  // Resolved as the MC's HalC2.Space.Links does: by id, else the oldest live
  // page of the title, ignoring case, by `createdAt` then id.
  static Target resolve(const QHash<QString, QJsonObject>& pages, const QString& targetPageId, const QString& targetTitle);

  bool shown() const { return m_shown; }
  QString pageId() const { return m_pageId; }
  bool loading() const { return m_loading; }
  // The page's links, or the Space's dead links, could not be read; a dead-link refusal
  // stays until the dead links are read again.
  bool failed() const { return m_failed || m_deadFailed; }
  int deadCount() const { return m_deadLinks->rowCount(); }
  SpaceRows* outgoing() const { return m_outgoing; }
  SpaceRows* backlinks() const { return m_backlinks; }
  SpaceRows* deadLinks() const { return m_deadLinks; }

  Next open(const QString& spaceId, const QString& pageId);
  // Each refresh asks again, or, while its question is out, once more after the answer.
  Next refreshPage(const QString& spaceId);
  Next refreshDead(const QString& spaceId);
  void close();
  void reset();
  // Each receive returns what a refresh asked for meanwhile; each failed whether the
  // refused question was the one asked last.
  Next receivePage(int token, const QJsonObject& result);
  bool failedPage(int token);
  Next receiveDead(int token, const QJsonObject& result);
  bool failedDead(int token);

signals:
  void changed();

private:
  SpaceRows* m_outgoing;
  SpaceRows* m_backlinks;
  SpaceRows* m_deadLinks;
  QString m_pageId;
  QString m_pageSpaceId;
  QString m_deadSpaceId;
  bool m_shown = false;
  bool m_loading = false;
  bool m_failed = false;
  bool m_pageAgain = false;
  bool m_deadLoading = false;
  bool m_deadAgain = false;
  bool m_deadFailed = false;
  int m_pageToken = 0;
  int m_deadToken = 0;
};

// The project sections of the Space sidebar (features/space/project-files.feature): one
// for each project of the MC with Space files, in the order its projects are given, each
// holding its files as a tree by folder. A section and each folder start collapsed; which
// the user expanded are `expandedProjects` and `expandedFolders`, for the client to
// remember across restarts. A project with no files, or not answered for yet, has no
// section.
//
// Rows {id, kind (project, folder, file), projectId, path, name, depth, expanded, pageId}:
// a project's row, then, while it is expanded, its folders and files depth first, a
// folder's folders before its files, each by name, and a folder's own only while it is
// expanded too. `path` is a folder's or a file's path in the project, `pageId` a file's
// page ("" before it is opened).
class SpaceProjects : public SpaceRows {
  Q_OBJECT

public:
  struct Project {
    QString id;
    QString title;
  };

  explicit SpaceProjects(QObject* parent = nullptr);

  // Shown by title, whatever order they come in.
  void setProjects(QList<Project> projects);
  // The project's Space files, path to page id, as its `space.files.list` last said.
  void setFiles(const QString& projectId, const QHash<QString, QString>& pages);
  void setExpanded(const QString& projectId, bool expanded);
  bool isExpanded(const QString& projectId) const { return m_expanded.contains(projectId); }
  // A folder by its path in the project, as its row says it.
  void setFolderExpanded(const QString& projectId, const QString& path, bool expanded);
  // The section and the folders a file is in, opened so its row shows.
  void reveal(const QString& projectId, const QString& path);
  // Sorted, sections not shown included: a project out of reach keeps its choice.
  QStringList expandedProjects() const;
  // Project id to its expanded folders' paths, sorted; a collapsed section keeps its own.
  QVariantMap expandedFolders() const;
  // What was remembered; says it back only when it forgot folders the listing lacks.
  void restoreExpanded(const QStringList& projectIds, const QVariantMap& folders);

signals:
  // What to remember changed: the user expanded or collapsed a section or folder, or a
  // listing or restore forgot folders gone from it.
  void expandedChanged();

private:
  void build();
  // Drops the project's expanded folders its listed files are no longer in, once it
  // lists any; true when it dropped some.
  bool forgetGoneFolders(const QString& projectId);

  QList<Project> m_projects;
  QHash<QString, QHash<QString, QString>> m_files;
  QSet<QString> m_expanded;
  QHash<QString, QSet<QString>> m_folders;
};

// What the Space view shows of the MC's Space streams: the Spaces, the
// selected Space's page tree, decks and trash, the selected page's blocks and
// comments, and the selected deck's slides. A selected deck is shown instead of
// the selected page, and it alone can be presented. A project file's page is shown
// from its project's Space (`fileSpaceId`, whose stream is a second one), while the
// sidebar goes on showing the selected Space; picking a page or deck of that Space
// goes back to it. Everything comes from the streams; the one thing it adds is an
// edit the user made (a block's text, a tick) shown until the MC has answered
// it and the stream has moved past what it was, after which the stream's
// value is what shows. Who else is on the open page comes from the
// `spacePresence` shape, not a stream, and is gone with the page.
//
// Rows:
//   spaces   {id, name}, in the order they were made
//   pages    {id, title, depth, parentPageId, hasChildren, fromThread}: the
//            page tree, depth first, untrashed and under no trashed page
//   trash    {id, title, trashedAt}: trashed pages, the latest first
//   blocks   {id, kind, text, level, checked, linkedPageId, linkedTitle,
//            byAgent, openComments, imageId, imageState, imageUrl, imageWidth,
//            imageHeight, revision, editSummary, conflictText,
//            conflictSummary}: the page's blocks by their `order`; level is a
//            heading's, 1 to 6 (2 when the MC sends none); imageState is
//            shown, trashed or deleted on an image block, else ""
//   comments {id, blockId, blockText, blockGone, body, resolved, byAgent,
//            createdAt}: the page's comments, open ones first; blockGone when
//            the block it is on has left the page, as a restore can do
//   decks     {id, title}: decks out of the trash, in the order they were made
//   deckTrash {id, title, trashedAt}: trashed decks, the latest first
//   slides    {id, title, body}: the selected deck's slides by their `order`
//   images, imageTrash {id, name, prompt, mimeType, width, height, generatedBy,
//            url}: the Space's images and those in its trash, the latest first
//
// An image's bytes are never in the stream: `url` is a signed address, "" until
// it is signed, kept while a newer one is on its way. Only an image on the open
// page, or any image while the browser is open (setImagesShown), is asked for
// (imagesNeeded); a deleted one never is.
class SpacePages : public QObject {
  Q_OBJECT
  Q_PROPERTY(SpaceRows* spaces READ spaces CONSTANT)
  Q_PROPERTY(SpaceRows* pages READ pages CONSTANT)
  Q_PROPERTY(SpaceRows* trash READ trash CONSTANT)
  Q_PROPERTY(SpaceRows* blocks READ blocks CONSTANT)
  Q_PROPERTY(SpaceRows* comments READ comments CONSTANT)
  Q_PROPERTY(SpaceHistory* history READ history CONSTANT)
  Q_PROPERTY(SpaceSearch* search READ search CONSTANT)
  Q_PROPERTY(SpaceLinks* links READ links CONSTANT)
  Q_PROPERTY(SpaceRows* decks READ decks CONSTANT)
  Q_PROPERTY(SpaceRows* deckTrash READ deckTrash CONSTANT)
  Q_PROPERTY(SpaceRows* slides READ slides CONSTANT)
  Q_PROPERTY(SpaceRows* images READ images CONSTANT)
  Q_PROPERTY(SpaceRows* imageTrash READ imageTrash CONSTANT)
  Q_PROPERTY(QString spaceId READ spaceId NOTIFY changed)
  Q_PROPERTY(QString spaceName READ spaceName NOTIFY changed)
  Q_PROPERTY(QString pageId READ pageId NOTIFY changed)
  // The project Space whose file page is on show, else "".
  Q_PROPERTY(QString fileSpaceId READ fileSpaceId NOTIFY changed)
  // {id, title, parentPageId, trashed, sourceThreadId, sourceThreadTitle, site, file},
  // or empty. `site` is what the page has published, {url, localOnly, behind,
  // publishedAt}, or empty. `file` is the project file the page is, {projectId,
  // projectTitle, path, missing, unwritten, conflictAt}, or empty; unwritten when the
  // page was edited while the file was gone.
  Q_PROPERTY(QVariantMap page READ page NOTIFY changed)
  // What the open page says about the agent asked to work on it: {status (running, stopping,
  // completed, failed, stopped), request, threadId, threadTitle, edited, error}, or empty.
  Q_PROPERTY(QVariantMap agent READ agent NOTIFY changed)
  Q_PROPERTY(QString deckId READ deckId NOTIFY changed)
  // {id, title, trashed}, or empty.
  Q_PROPERTY(QVariantMap deck READ deck NOTIFY changed)
  // The presenter over the selected deck: the slide it shows ({id, title, body},
  // or empty), which that is counting from 1, and how many there are.
  Q_PROPERTY(bool presenting READ presenting NOTIFY changed)
  Q_PROPERTY(QVariantMap slide READ slide NOTIFY changed)
  Q_PROPERTY(int slideNumber READ slideNumber NOTIFY changed)
  Q_PROPERTY(int slideCount READ slideCount NOTIFY changed)
  // loading, live or unreachable: the selected Space's stream (the index's
  // before a Space is selected).
  Q_PROPERTY(QString status READ status NOTIFY changed)
  // Who else is on the open page: {devices: [label], agents: [thread title]}.
  Q_PROPERTY(QVariantMap viewers READ viewers NOTIFY viewersChanged)

public:
  explicit SpacePages(QObject* parent = nullptr);

  SpaceRows* spaces() const { return m_spaces; }
  SpaceRows* pages() const { return m_pages; }
  SpaceRows* trash() const { return m_trash; }
  SpaceRows* blocks() const { return m_blocks; }
  SpaceRows* comments() const { return m_comments; }
  SpaceHistory* history() const { return m_history; }
  SpaceSearch* search() const { return m_search; }
  SpaceLinks* links() const { return m_links; }
  SpaceRows* decks() const { return m_decks; }
  SpaceRows* deckTrash() const { return m_deckTrash; }
  SpaceRows* slides() const { return m_slides; }
  SpaceRows* images() const { return m_images; }
  SpaceRows* imageTrash() const { return m_imageTrash; }
  QString spaceId() const { return m_spaceId; }
  QString spaceName() const;
  QString pageId() const { return m_pageId; }
  QString fileSpaceId() const { return m_fileShown ? m_fileSpaceId : QString(); }
  // The project Space followed for a file's page, on show or awaited.
  QString fileSpaceFollowed() const { return m_fileSpaceId; }
  // The Space the open page is of: the file's project Space, else the selected one.
  QString shownSpaceId() const { return m_fileShown ? m_fileSpaceId : m_spaceId; }
  // The open page: {id, title, parentPageId, trashed, sourceThreadId,
  // sourceThreadTitle, schedule, writtenAt, site, file}. `schedule` is what the MC
  // shows of the page's update plus its `cadenceLabel`, empty when it has none.
  QVariantMap page() const;
  QVariantMap agent() const;
  QString deckId() const { return m_deckId; }
  bool imagesShown() const { return m_imagesShown; }
  QVariantMap deck() const;
  bool presenting() const { return m_presenting; }
  QVariantMap slide() const { return m_presenting ? m_slides->get(m_slideIndex) : QVariantMap(); }
  int slideNumber() const { return m_presenting ? m_slideIndex + 1 : 0; }
  int slideCount() const { return m_presenting ? m_slides->rowCount() : 0; }
  QVariantMap siteOf(const QString& pageId) const;
  QVariantMap fileOf(const QString& pageId) const;
  QString status() const;
  QVariantMap viewers() const { return m_viewers; }
  // "Every 2 hours", "Every day at 07:30", "Mon, Wed at 09:00".
  static QString cadenceLabel(const QJsonObject& cadence);

  SpaceStream& index() { return m_index; }
  SpaceStream& space() { return m_space; }
  SpaceStream& fileSpace() { return m_file; }
  // The stream the open page is on: the file's project Space's, else the selected Space's.
  const SpaceStream& shown() const { return m_fileShown ? m_file : m_space; }
  // A frame of the `spaces` index, of the selected Space's stream, or of the
  // project Space's whose file page is on show.
  void receiveIndex(const QJsonObject& frame);
  void receiveSpace(const QJsonObject& frame);
  void receiveFileSpace(const QJsonObject& frame);
  void setUnreachable(bool unreachable);
  // The file's project Space's stream failed; the next frame on it, or leaving the file, clears it.
  void setFileUnreachable();
  // A `spacePresence` frame of the page `pageId`; only the open page's shows,
  // and whoever was on a page stops showing when another opens.
  void receiveViewers(const QString& pageId, const QJsonObject& frame);
  void clearViewers();

  // Shows the Space `id` (a new copy of its stream follows) or page `id`
  // of it; one the streams do not hold is not selected. Either leaves a file's page.
  void selectSpace(const QString& id);
  void selectPage(const QString& id);
  // Shows the page `pageId` of the project Space `spaceId`, once its stream holds it (a
  // new copy follows for another Space). Whatever the user picks meanwhile stands.
  void openFilePage(const QString& spaceId, const QString& pageId);
  // Shows the deck `id` in place of the page; one the stream does not hold is
  // not selected.
  void selectDeck(const QString& id);
  // As select, for one the MC just made: selected once its stream holds it.
  void awaitSpace(const QString& id);
  void awaitPage(const QString& id);
  void awaitDeck(const QString& id);

  // Opens the presenter on the first slide of the deck `id`, selecting it; false
  // when that deck is not there to present or has no slides. It goes on showing the
  // same slide wherever that moves to, and closes with the deck or its last slide.
  bool present(const QString& id);
  // Moves `by` slides, stopping at either end.
  void step(int by);
  void leave();

  // The user's edit of a block's `field` (text or checked) to `value`, shown
  // until the MC answers it and the stream holds what it wrote, or anything later.
  int pend(const QString& blockId, const QString& field, const QVariant& value);
  // The MC answered the edit `token` with the block it wrote; nullopt when it
  // refused it, whose stream value shows at once.
  void settle(int token, const std::optional<QJsonObject>& block);
  bool pending(const QString& blockId, const QString& field) const { return m_pending.contains(blockId + QLatin1Char('\n') + field); }

  // Whether the Space's images are being browsed, so all of them need an address.
  void setImagesShown(bool shown);
  // The address asked for by imagesNeeded, good until `expiresAt` (ms since the
  // epoch). One asked for before the Space changed is dropped.
  void setImageAddress(const QString& imageId, const QString& url, qint64 expiresAt);
  // It could not be signed: asked for again the next time the rows change.
  void imageAddressFailed(const QString& imageId);
  // What "now" is for an address's end, for a test to move.
  void setClock(std::function<qint64()> now) { m_now = std::move(now); }

  // Titles for what a page names: a page's own, or "Untitled".
  static QVariantMap updateOf(const QJsonObject& page);
  QString titleOf(const QString& pageId) const;
  QString threadTitle(const QString& threadId) const;
  void setThreadTitles(std::function<QString(const QString&)> title) { m_threadTitle = std::move(title); }
  void setProjectTitles(std::function<QString(const QString&)> title) { m_projectTitle = std::move(title); }

signals:
  void changed();
  // The command to ask an agent was run: the page takes the words.
  void agentAskRequested();
  // The MC answered an ask: whoever holds its words lets them go only if it took it.
  void agentAskAnswered(const QString& pageId, const QString& request, bool taken);
  // The page the prompt writes on may have changed (promptPage).
  void promptPageChanged();
  // The image providers on offer, or whether an image is being made, changed
  // (SpaceController::imageProviders, generatingImage).
  void imageOfferChanged();
  // The selected Space changed: its stream is followed anew.
  void spaceSelected(const QString& id);
  // The project Space a file's page is shown from changed ("" for none).
  void fileSpaceSelected(const QString& id);
  void viewersChanged();
  // These images should be shown and have no good address, nor one on its way.
  void imagesNeeded(const QStringList& imageIds);

private:
  struct Pending {
    QString blockId;
    QString field;
    QVariant value;
    int token = 0;
    // The block's `updatedAt` in the MC's answer, once it answered.
    QString answeredAt;
  };

  void rebuild();
  // Drops the edits the stream has caught up with.
  void reconcile();
  // Keeps the selection on what the streams hold; true when it selected
  // another Space, which rebuilt the rows.
  bool reselect();
  // Moves the selected Space to `id` (the index holds it, or "" for none), keeping a
  // file's page on show.
  void switchSpace(const QString& id);
  // Back to the selected Space's pages; true when a file's page was on show.
  bool leaveFile();
  // The block `id` of either stream.
  QJsonObject blockOf(const QString& id) const;
  bool live(const QJsonObject& page) const;
  // Keeps the presenter on a slide of the deck as it stands.
  void followPresenter();
  // The images whose address should now be asked for, marked as asked.
  // {imageId, imageState, imageUrl, imageWidth, imageHeight} of a block showing an
  // image; imageState is shown, trashed or deleted, and all are empty for no image.
  QVariantMap imageFields(const QString& imageId) const;
  QStringList imagesToSign(const QSet<QString>& wanted);
  void armAddressRefresh(const QSet<QString>& wanted);

  SpaceStream m_index;
  SpaceStream m_space;
  SpaceStream m_file;
  // The index's or the selected Space's stream failed, or the file's project Space's.
  bool m_unreachable = false;
  bool m_fileUnreachable = false;
  QString m_spaceId;
  QString m_pageId;
  QString m_awaitedSpace;
  QString m_awaitedPage;
  QString m_fileSpaceId;
  bool m_fileShown = false;
  // The file's page awaited in m_file. While it is, a page of the selected Space stays
  // on show; a file's page of another project Space shows nothing.
  QString m_awaitedFilePage;
  QVariantMap m_viewers;
  QString m_viewersPage;
  QString m_deckId;
  QString m_awaitedDeck;
  bool m_presenting = false;
  QString m_slideId;
  int m_slideIndex = 0;
  QHash<QString, Pending> m_pending;
  int m_tokens = 0;
  std::function<QString(const QString&)> m_threadTitle;
  std::function<QString(const QString&)> m_projectTitle;
  struct Address {
    QString url;
    qint64 expiresAt = 0;
  };
  bool m_imagesShown = false;
  QHash<QString, Address> m_addresses;
  QSet<QString> m_signing;
  std::function<qint64()> m_now = &QDateTime::currentMSecsSinceEpoch;
  // Fires when the first address on screen is due to be signed anew, as nothing
  // else may change in the Space while it lasts.
  QTimer* m_addressRefresh;
  // One rebuild for all the addresses answered in one turn of the event loop.
  QTimer* m_rebuildSoon;
  SpaceRows* m_spaces;
  SpaceRows* m_pages;
  SpaceRows* m_trash;
  SpaceRows* m_blocks;
  SpaceRows* m_comments;
  SpaceRows* m_decks;
  SpaceRows* m_deckTrash;
  SpaceRows* m_slides;
  SpaceRows* m_images;
  SpaceRows* m_imageTrash;
  SpaceHistory* m_history;
  SpaceSearch* m_search;
  SpaceLinks* m_links;
};

// The Space view (route kind `space`): follows the `spaces` index and the
// selected Space's stream while it is open, and makes every change with the
// MC's `space.*` calls, which the streams then show. A refusal is said in a
// toast and kept in `error`.
//
// Publishes `space`: {error (the last refusal, until the next request), busy
// (a page from a thread is being written), drawing (a chart is being asked for),
// written (the page last written from a thread or opened from a file, the phone's Space
// screen opening it when it arrives; "" while another file opens), addingImage,
// generatingImage, imageProviders ({providers, selection},
// `space.image.providers`' answer), files, picking, projects}.
//
// Project files open as pages through the MC (features/space/project-files.feature),
// only for a project of this client's MC, whose Spaces this view shows:
//   files    {projectId: {config, paths: {relativePath: {kind, spaceId, pageId, title}}, error?}},
//            the project's Space files as `space.files.list` last said; pageId is
//            "" for a file with no page yet. A refused list has no paths and the MC's
//            error. A project not answered for yet is not there.
//   picking  the project whose files the command palette offers to edit as pages, "" for none
//   projects [{id, title}]: this MC's projects, for the picker to choose from
// A file's page is its project's Space's, which the MC names in its answer; it is shown
// beside the selected Space's pages, in its project's section (`projects`, the files of
// every project of this MC, listed each time the view opens). A file-backed page is
// read again from its file each time it comes on show.
//
// Actions (each payload's `spaceId` defaults to the Space of what it names: a file's
// page's project Space, else the selected Space):
// `space.open`, `space.select {spaceId}`, `space.selectPage {pageId}`,
// `space.create {name}`, `space.rename {spaceId, name}`, `space.delete {spaceId}`,
// `space.page.create {title, parentPageId, link}`, `space.page.rename {pageId, title}`,
// `space.page.move {pageId, parentPageId}`, `space.page.trash {pageId}`,
// `space.page.restore {pageId}`, `space.page.delete {pageId}`,
// `space.page.schedule.set {pageId, instruction, cadence}`,
// `space.page.schedule.setEnabled {pageId, enabled}`,
// `space.page.schedule.runNow {pageId}`, `space.page.schedule.remove {pageId}`,
// `space.page.copyMarkdown {pageId}`, `space.page.saveMarkdown {pageId, url}`,
// `space.page.publish {pageId, tailscale}`, `space.page.unpublish {pageId}`,
// `space.page.copySiteLink {pageId}`,
// `space.page.importMarkdown {markdown}`, `space.page.importFile {url}`,
// `space.pageFromThread {threadKey}`,
// `space.openFile {environmentId, projectId, relativePath}` (environmentId: this MC's
// when absent), `space.files.list {projectId}`, `space.files.pick {projectId}` (the
// project of the thread on show, else the last picked, else the first, when absent),
// `space.files.pickClose`, `space.files.scan {projectId, replace}` (projectId as
// for pick), `space.project.setExpanded {projectId, expanded}`, `space.page.showFile
// {pageId}` (the file in the Files tab of the project's latest thread),
// `space.block.insert {pageId, kind, text, checked, linkedPageId, imageId, afterBlockId}`
// (afterBlockId: "" first, absent last), `space.block.visualize {pageId, request,
// blockId (the chart it replaces), afterBlockId}`, `space.block.update {blockId, text,
// baseRevision, baseText}`, `space.block.resolveConflict {blockId, text (the other
// edit's words, absent to keep the block's)}`,
// `space.block.setChecked {blockId, checked}`, `space.block.move {blockId,
// afterBlockId}`, `space.block.delete {blockId}`, `space.comment.add {pageId,
// blockId, body}`, `space.comment.resolve {commentId}`, `space.comment.reopen
// {commentId}`, `space.history.open {pageId}`, `space.history.close`,
// `space.history.more`, `space.history.read {version}`, `space.history.back`,
// `space.history.restore {version}`, `space.agent.ask {pageId, request}`, `space.agent.stop
// {pageId}`, `space.agent.dismiss {pageId}`, `space.agent.openThread` (the open page's agent),
// `space.selectDeck {deckId}`,
// `space.deck.create {title}`, `space.deck.createFromPage {pageId}`,
// `space.deck.rename {deckId, title}`, `space.deck.trash {deckId}`,
// `space.deck.restore {deckId}`, `space.deck.delete {deckId}`,
// `space.slide.insert {deckId, title, body, afterSlideId}` (afterSlideId: "" first,
// absent last), `space.slide.update {slideId, title, body}`,
// `space.slide.move {slideId, afterSlideId}`, `space.slide.delete {slideId}`,
// `space.deck.present {deckId}`, `space.deck.step {by}`, `space.deck.leave`,
// `space.images.show {shown}`, `space.image.providers`,
// `space.image.addFile {url}`, `space.image.generate {prompt, modelSelection}`,
// `space.image.trash {imageId}`, `space.image.restore {imageId}`,
// `space.image.delete {imageId}`.
class SpaceController : public SpacePages, public NativeController {
  Q_OBJECT
  Q_PROPERTY(SpaceProjects* projects READ projects CONSTANT)

public:
  static inline const QString kOpen = QStringLiteral("space.open");
  static inline const QString kPageFromThread = QStringLiteral("space.pageFromThread");
  static inline const QString kHistory = QStringLiteral("space.history.open");
  static inline const QString kAskAgent = QStringLiteral("space.agent.focus");
  static inline const QString kDeckFromPage = QStringLiteral("space.deck.fromOpenPage");
  static inline const QString kPresentDeck = QStringLiteral("space.deck.presentOpen");
  static inline const QString kPickFile = QStringLiteral("space.files.pick");
  static inline const QString kScanFiles = QStringLiteral("space.files.scanProject");
  // The device setting keeping the expanded sections, as "environment:project".
  static inline const QString kExpandedKey = QStringLiteral("spaceExpandedProjects");
  // {environment: {project: [folder paths]}}: a project id may hold ':' itself.
  static inline const QString kExpandedFoldersKey = QStringLiteral("spaceExpandedFolders");
  // Set while this writes both: the first write must not restore the other's old value.
  bool m_rememberingExpanded = false;

  SpaceController(ShellBridge* bridge, McClient* client, ShellStore* store, QObject* parent = nullptr);

  void activate() override;
  bool handle(const QString& action, const QVariant& payload) override;

  QString error() const { return m_error; }
  SpaceProjects* projects() const { return m_projects; }
  // The phone layout's Space screen selects a page before showing it: the user
  // is on it only while the screen says so (`space.pageShown`). On the desktop
  // and in the phone's wide layout the selected page is the one on show.
  void setPageShownBySteps(bool bySteps);
  // How long a page the MC could not say who is on waits to ask it again.
  void setViewersRetryMs(int ms);

  // The project files a client offers to open as pages: asks the MC which files of
  // the project `projectId` are Space content, published in `files`. A project of
  // another environment is never asked about, as its files open in no Space here.
  void listFiles(const QString& environmentId, const QString& projectId);
  // Whether `relativePath` was among the Space files the MC last said the project has.
  bool isSpaceFile(const QString& environmentId, const QString& projectId, const QString& relativePath) const;
  // Opens the file as a page (`space.page.openFile`) and shows it from its project's
  // Space, unless another file was opened or the user picked something since.
  void openFile(const QString& environmentId, const QString& projectId, const QString& relativePath);

  // The page the timeline's prompt writes on (ComposerController): the selected
  // page while it is on show and out of the trash, else empty.
  QString promptPage() const;
  // The Space whose images the prompt makes an image for: the open Space while
  // its images are on show, else empty.
  QString promptImages() const { return m_open && imagesShown() ? spaceId() : QString(); }
  // Asks an agent to work on the page (`space.page.askAgent`) with the
  // prompt's choices, {request, projectId?, modelSelection?, runtimeMode?,
  // interactionMode?, attachments?, context?}. `answered` says whether the MC
  // took it; a refusal is said in a toast.
  void askAgent(const QString& pageId, const QJsonObject& ask, std::function<void(bool taken)> answered);
  // Has the open Space's image drawn (`space.image.generate`) from `prompt`, by
  // `selection` ({instanceId, model}) or the MC's pick. `answered` says whether
  // an image was made; a refusal or failure is said in a toast.
  void generateImage(const QString& prompt, const QJsonObject& selection, std::function<void(bool made)> answered = {});
  // `space.image.providers`' last answer, {providers, selection}; empty until asked.
  QVariantMap imageProviders() const { return m_imageProviders; }
  bool generatingImage() const { return m_generatingImages > 0; }
  // The project an ask goes to unless the prompt names one
  // (`space.page.agentTarget`); empty for none, or when the MC cannot say.
  void agentTarget(std::function<void(const QString& projectId)> done);

private:
  void setOpen(bool open);
  void follow();
  void unfollow();
  void followSpace();
  void followFileSpace();
  // The sections follow this MC's projects, and which are expanded the device's settings.
  void refreshProjects();
  void restoreExpanded();
  void rememberExpanded();
  // Follows who else is on the open page, only while it is on show and the
  // client connected: a new connection follows it anew.
  void followViewers();
  void subscribeViewers();
  // `space.<method>` with the selected Space's id unless the payload names
  // one. A refusal is said (refuse) in the MC's words, or in what `refused`
  // returns for its detail.
  void call(const QString& method, QJsonObject payload, std::function<void(const QJsonObject& result)> done = {},
            std::function<QString(const QJsonObject& detail)> refused = {});
  // call, where `refused` returns nullopt when the refusal is nobody's news (an answer
  // to a question since asked again), and nothing is said.
  void callWith(const QString& method, QJsonObject payload, std::function<void(const QJsonObject& result)> done,
                std::function<std::optional<QString>(const QJsonObject& detail)> refused);
  void refuse(const QString& message);
  void exportPage(const QString& pageId, std::function<void(const QString& markdown)> done);
  void importMarkdown(const QString& markdown);
  void pageFromThread(const QString& threadKey);
  // The project the user means without naming one: that of the thread on show,
  // else the one last picked, else this MC's first.
  QString projectHere() const;
  void receiveFiles(const QString& projectId, const QJsonObject& result);
  void scanFiles(const QString& projectId, bool replace);
  void showFile(const QString& pageId);
  // Reads the open page's file again when it comes on show (`space.page.syncFile`).
  void syncShownFile();
  // Whether the selected page is the one on show.
  bool pageOnShow() const;
  void openHistory(const QString& pageId);
  // The history follows the open page, and asks again a moment after the page is
  // written (at most once in `kHistoryRefreshMs`, however fast it is written). A
  // deck opening closes it, since the page and what is beside it give way.
  void followHistory();
  void askHistory(const SpaceHistory::Next& request);
  void runSearch(const QString& query);
  void askSearch(const SpaceSearch::Next& request);
  void openLinks(const QString& pageId);
  void followLinks();
  void refreshLinks();
  void askPageLinks(const SpaceLinks::Next& request);
  void askDeadLinks(const SpaceLinks::Next& request);
  void openLink(const QString& targetPageId, const QString& targetTitle);
  void presentDeck(const QString& id);
  void signImages(const QStringList& imageIds);
  void addImageFile(const QString& url);
  void toast(const QString& type, const QString& title, const QString& description = {});
  void publish();

  ShellBridge* m_bridge;
  McClient* m_client;
  ShellStore* m_store;
  bool m_active = false;
  bool m_open = false;
  bool m_listed = false;
  int m_indexSubscription = 0;
  int m_spaceSubscription = 0;
  int m_fileSubscription = 0;
  QString m_followedFileSpace;
  SpaceProjects* m_projects = new SpaceProjects(this);
  // The `space.page.openFile` whose answer is shown, 0 for none.
  int m_opening = 0;
  int m_viewersSubscription = 0;
  QTimer* m_viewersRetry = nullptr;
  QString m_followedSpace;
  QString m_followedViewers;
  bool m_pageShownBySteps = false;
  bool m_pageShown = false;
  QString m_error;
  int m_writing = 0;
  int m_drawing = 0;
  int m_addingImages = 0;
  int m_generatingImages = 0;
  QVariantMap m_imageProviders;
  // The page last written from a thread or opened from a file.
  QString m_written;
  // `files`, by project id, and the project picked from.
  QVariantMap m_files;
  QString m_picking;
  QString m_lastPicked;
  // The `space.files.list` on its way for each project, by its token.
  QHash<QString, int> m_listing;
  QSet<QString> m_filesWanted;
  int m_fileTokens = 0;
  // The file-backed page read again since it came on show.
  QString m_synced;
  QTimer* m_historyRefresh;
  qint64 m_historyOffset = -1;
  QTimer* m_linksRefresh;
  QString m_linksSpaceId;
  qint64 m_linksOffset = -1;
};

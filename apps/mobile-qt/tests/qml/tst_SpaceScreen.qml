import QtQuick
import QtQuick.Controls
import QtTest
import "../../qml/HalC2/Mobile"
import HalC2.Shell

// What SpaceScreen decides by itself, which step shows and what its menus ask
// of the controller, over the fake `Spaces`. The whole way through the real
// controller is the feature steps' (features/SpaceSteps.cpp).
Item {
    id: root

    width: 390
    height: 800

    Component {
        id: screenComponent

        SpaceScreen {
            anchors.fill: parent
        }
    }

    function pageRow(id, title, depth, parentPageId) {
        return { id: id, title: title, depth: depth ?? 0, parentPageId: parentPageId ?? "", hasChildren: false, fromThread: false };
    }

    function block(id, text, more) {
        return Object.assign({ id: id, kind: "paragraph", text: text, language: "", checked: false, linkedPageId: "", linkedTitle: "", byAgent: false, openComments: 0, imageId: "", imageState: "", imageUrl: "", imageWidth: 0, imageHeight: 0 }, more ?? {});
    }

    function pageOf(id, more) {
        return Object.assign({ id: id, title: id, parentPageId: "", trashed: false, sourceThreadId: "", sourceThreadTitle: "" }, more ?? {});
    }

    // Whether `name` is in `item` and shown.
    function showing(item, name) {
        const found = test.findChild(item, name);
        return found !== null && found.visible;
    }

    // The source editor of the block with `text`, shown as a tap on its drawn
    // text shows it.
    function editorOf(item, text) {
        const shown = test.findChild(item, "spaceBlock:" + text);
        if (shown.editor === null)
            shown.edit();
        return shown.editor;
    }

    TestCase {
        id: test

        name: "SpaceScreen"
        when: windowShown

        function init() {
            Shell.reset();
            Spaces.reset();
        }

        function makeScreen(state, properties) {
            Spaces.load(Object.assign({
                spaceId: "s1",
                spaceName: "Research",
                spaces: [{ id: "s1", name: "Research" }, { id: "s2", name: "Lab" }],
                pages: [root.pageRow("p1", "Roadmap"), root.pageRow("p2", "Q3", 1, "p1"), root.pageRow("p3", "Q4", 2, "p2"), root.pageRow("p4", "Ideas")],
                page: root.pageOf("p1")
            }, state ?? {}));
            return test.createTemporaryObject(screenComponent, root, properties ?? {});
        }

        function dispatched(action) {
            return Shell.dispatchedActions.filter(entry => entry.action === action).map(entry => entry.payload);
        }

        function sheetOf(screen) {
            return findChild(screen, "spaceSheet");
        }

        function dialogOf(screen) {
            return findChild(screen, "spaceTextDialog");
        }

        function publishSpace(space) {
            Shell.state = Object.assign({}, Shell.state, { space: space });
        }

        function test_theSelectedPageStaysClosedUntilTheUserOpensIt() {
            const screen = makeScreen();
            compare(screen.view, "spaces");
            screen.openSpace("s1");
            compare(dispatched("space.select")[0].spaceId, "s1");
            compare(screen.view, "pages");
            screen.openPage("p1");
            compare(screen.view, "page");
        }

        function test_theUserIsOnAPageOnlyWhileItShows() {
            const screen = makeScreen();
            const shown = () => dispatched("space.pageShown").map(payload => payload.shown);
            compare(shown(), [false]);
            screen.openSpace("s1");
            compare(shown(), [false]);
            screen.openPage("p1");
            compare(shown(), [false, true]);
            screen.showComments("");
            compare(shown(), [false, true]);
            verify(screen.stepBack());
            compare(shown(), [false, true]);
            verify(screen.stepBack());
            compare(shown(), [false, true, false]);
        }

        function test_whoElseIsOnThePageIsNamed() {
            const screen = makeScreen({ viewers: { devices: ["HAL-C2 desktop on ai-beast"], agents: ["Work"] } });
            screen.openSpace("s1");
            screen.openPage("p1");
            const viewers = findChild(screen, "spaceViewers");
            verify(viewers.visible);
            compare(viewers.text, "Also here: HAL-C2 desktop on ai-beast, the agent of “Work”");
        }

        function sheetIds(screen) {
            return sheetOf(screen).rows.map(row => row.id);
        }

        function test_theOpenPageOffersPublishingAndAListedOneDoesNot() {
            const screen = makeScreen();
            screen.pageMenu("p1", "Roadmap", "");
            verify(!sheetIds(screen).includes("publish"));
            sheetOf(screen).close();
            screen.pageMenu("p1", "Roadmap", "", {});
            verify(sheetIds(screen).includes("publish"));
            verify(sheetIds(screen).includes("publishTailscale"));
            verify(!sheetIds(screen).includes("unpublish"));
            verify(!sheetIds(screen).includes("copySite"));
        }

        function test_aPublishedPageShowsItsLinkAndTheWaysOnAndBack() {
            const site = { url: "http://192.168.1.20:3773/sites/s1/token", localOnly: false, behind: false, publishedAt: "" };
            const screen = makeScreen({ page: root.pageOf("p1", { site: site }) });
            screen.openSpace("s1");
            screen.openPage("p1");
            const notice = findChild(screen, "spaceSiteNotice");
            verify(notice !== null);
            verify(notice.visible);
            compare(findChild(screen, "spaceSiteLink").text, site.url);
            verify(!findChild(screen, "spaceSiteLocalOnly").visible);
            verify(!findChild(screen, "spaceSiteTailscale").visible);
            mouseClick(findChild(screen, "spaceSiteCopy"));
            mouseClick(findChild(screen, "spaceSiteRepublish"));
            mouseClick(findChild(screen, "spaceSiteUnpublish"));
            compare(Shell.dispatchedActions.filter(entry => entry.action.startsWith("space.page.")).map(entry => entry.action),
                    ["space.page.copySiteLink", "space.page.publish", "space.page.unpublish"]);
            screen.pageMenu("p1", "Roadmap", "", site);
            verify(sheetIds(screen).includes("copySite"));
            verify(sheetIds(screen).includes("unpublish"));
        }

        function test_theSiteNoticeSaysWhenItIsBehindOrOnlyForThisMachine() {
            const site = { url: "http://127.0.0.1:3773/sites/s1/token", localOnly: true, behind: false, publishedAt: "" };
            const screen = makeScreen({ page: root.pageOf("p1", { site: site }) });
            screen.openSpace("s1");
            screen.openPage("p1");
            const upToDate = findChild(screen, "spaceSiteStatus").text;
            verify(findChild(screen, "spaceSiteLocalOnly").visible);
            const tailscale = findChild(screen, "spaceSiteTailscale");
            // The row it wraps into is laid out on the next polish.
            waitForItemPolished(tailscale.parent);
            mouseClick(tailscale);
            compare(dispatched("space.page.publish"), [{ pageId: "p1", tailscale: true }]);
            Spaces.page = root.pageOf("p1", { site: Object.assign({}, site, { behind: true }) });
            verify(findChild(screen, "spaceSiteStatus").text !== upToDate);
        }

        function test_anUnpublishedPageShowsNoSite() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.openPage("p1");
            const notice = findChild(screen, "spaceSiteNotice");
            verify(notice === null || !notice.visible);
        }

        function test_backTakesOneStepAtATimeThenLeaves() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.openPage("p1");
            screen.showComments("");
            compare(screen.view, "comments");
            verify(screen.stepBack());
            compare(screen.view, "page");
            verify(screen.stepBack());
            compare(screen.view, "pages");
            verify(screen.stepBack());
            compare(screen.view, "spaces");
            verify(!screen.stepBack());
        }

        function sectionRow(kind, path, expanded) {
            const name = kind === "project" ? "shop" : path.split("/").pop();
            return { id: kind + ":shop:" + path, kind: kind, projectId: "shop", path: path, name: name, depth: path === "" ? 0 : path.split("/").length, expanded: expanded ?? false, pageId: "" };
        }

        // The project sections follow the Space's pages; the import from the pages' bar is gone.
        function test_aTapOnAProjectsSectionExpandsOrCollapsesIt() {
            const screen = makeScreen({ projects: [sectionRow("project", "")] });
            screen.openSpace("s1");
            // The sections' list builds its rows when it is drawn.
            waitForRendering(screen);
            verify(findChild(screen, "spaceFromProjectFiles") === null);
            const section = findChild(screen, "spaceProject:shop");
            verify(section !== null && section.visible);
            compare(section.Accessible.name, "Expand shop");
            mouseClick(section);
            compare(dispatched("space.project.setExpanded"), [{ projectId: "shop", expanded: true }]);

            Spaces.fill(Spaces.projects, [sectionRow("project", "", true), sectionRow("folder", "docs"), sectionRow("file", "docs/guide.md")]);
            waitForRendering(screen);
            const expanded = findChild(screen, "spaceProject:shop");
            compare(expanded.Accessible.name, "Collapse shop");
            mouseClick(expanded);
            compare(dispatched("space.project.setExpanded")[1], { projectId: "shop", expanded: false });
        }

        function test_aFileInASectionIsEditedAsAPage() {
            const screen = makeScreen({ projects: [sectionRow("project", "", true), sectionRow("folder", "docs", true), sectionRow("file", "docs/guide.md")] });
            screen.openSpace("s1");
            waitForRendering(screen);
            const folder = findChild(screen, "spaceProjectFolder:shop:docs");
            const file = findChild(screen, "spaceProjectFile:shop:docs/guide.md");
            verify(folder.visible && file.visible);
            compare(file.depth, folder.depth + 1);
            mouseClick(file);
            compare(dispatched("space.openFile"), [{ projectId: "shop", relativePath: "docs/guide.md" }]);
        }

        function test_aTapOnAFolderExpandsOrCollapsesIt() {
            const screen = makeScreen({ projects: [sectionRow("project", "", true), sectionRow("folder", "docs")] });
            screen.openSpace("s1");
            waitForRendering(screen);
            const folder = findChild(screen, "spaceProjectFolder:shop:docs");
            compare(folder.Accessible.name, "Expand docs");
            mouseClick(folder);
            compare(dispatched("space.project.setExpanded"), [{ projectId: "shop", path: "docs", expanded: true }]);

            Spaces.fill(Spaces.projects, [sectionRow("project", "", true), sectionRow("folder", "docs", true), sectionRow("file", "docs/guide.md")]);
            waitForRendering(screen);
            const open = findChild(screen, "spaceProjectFolder:shop:docs");
            compare(open.Accessible.name, "Collapse docs");
            mouseClick(open);
            compare(dispatched("space.project.setExpanded")[1], { projectId: "shop", path: "docs", expanded: false });
            compare(dispatched("space.openFile"), []);
        }

        function test_theImagesAreOneStepFromThePagesAndSignedOnlyWhileOpen() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.showImages();
            compare(screen.view, "images");
            compare(dispatched("space.images.show")[0].shown, true);
            verify(screen.stepBack());
            compare(screen.view, "pages");
            compare(dispatched("space.images.show")[1].shown, false);
        }

        function test_aPageOffersTheSpacesImagesAndTheWayToGetMore() {
            const screen = makeScreen({ images: [{ id: "i1", name: "cat.png", prompt: "", url: "" }] });
            screen.openSpace("s1");
            screen.openPage("p1");
            screen.pickImage(undefined);
            const rows = sheetOf(screen).rows;
            compare(rows.map(row => row.id), ["i1", "browse"]);
            sheetOf(screen).choose("i1");
            const inserted = dispatched("space.block.insert")[0];
            compare(inserted.kind, "image");
            compare(inserted.imageId, "i1");
            compare(inserted.text, "cat.png");
            screen.pickImage(undefined);
            sheetOf(screen).choose("browse");
            compare(screen.view, "images");
        }

        function test_thePlaceholderShowsOnlyWhenThereIsNoPicture() {
            const pixel = ";base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==";
            const screen = makeScreen({ images: [{ id: "i1", name: "cat.png", prompt: "", url: "" }] });
            screen.openSpace("s1");
            screen.showImages();
            waitForRendering(screen);
            const row = findChild(screen, "spaceImage:cat.png");
            const thumbnail = findChild(row, "spaceImageThumbnail");
            const placeholder = findChild(row, "spaceImagePlaceholder");
            compare(placeholder.visible, true);

            // Each address is a new one to the image cache, so each one is fetched.
            const address = name => "data:image/png;name=" + name + pixel;
            Spaces.images.setProperty(0, "url", address("first"));
            compare(thumbnail.status, Image.Loading);
            compare(placeholder.visible, true);
            tryCompare(thumbnail, "status", Image.Ready);
            compare(placeholder.visible, false);

            Spaces.images.setProperty(0, "url", address("renewed"));
            compare(thumbnail.status, Image.Loading);
            compare(placeholder.visible, false);
            tryCompare(thumbnail, "status", Image.Ready);
            compare(placeholder.visible, false);

            ignoreWarning(new RegExp("Error decoding: data:image/png;name=refused"));
            Spaces.images.setProperty(0, "url", "data:image/png;name=refused;base64,AAAA");
            tryCompare(thumbnail, "status", Image.Error);
            compare(placeholder.visible, true);

            // A failed load leaves nothing on screen, so the next address has no picture to keep.
            Spaces.images.setProperty(0, "url", address("after-refusal"));
            compare(thumbnail.status, Image.Loading);
            compare(placeholder.visible, true);
            tryCompare(thumbnail, "status", Image.Ready);
            compare(placeholder.visible, false);

            // Nor does an address taken away.
            Spaces.images.setProperty(0, "url", "");
            compare(thumbnail.status, Image.Null);
            compare(placeholder.visible, true);
            Spaces.images.setProperty(0, "url", address("after-none"));
            compare(thumbnail.status, Image.Loading);
            compare(placeholder.visible, true);
            tryCompare(thumbnail, "status", Image.Ready);
            compare(placeholder.visible, false);

            // A new tile can find its address already in the image cache.
            Spaces.images.append({ id: "i2", name: "dog.png", prompt: "", url: address("after-none") });
            waitForRendering(screen);
            const cached = findChild(screen, "spaceImage:dog.png");
            tryCompare(findChild(cached, "spaceImageThumbnail"), "status", Image.Ready);
            compare(findChild(cached, "spaceImagePlaceholder").visible, false);
        }

        function test_anImageInTheTrashComesBackOrGoesForGood() {
            const screen = makeScreen();
            screen.imageMenu("i1");
            sheetOf(screen).choose("trash");
            compare(dispatched("space.image.trash")[0].imageId, "i1");
            screen.imageTrashMenu("i1");
            sheetOf(screen).choose("restore");
            compare(dispatched("space.image.restore")[0].imageId, "i1");
            screen.imageTrashMenu("i1");
            sheetOf(screen).choose("delete");
            compare(dispatched("space.image.delete")[0].imageId, "i1");
        }

        function test_aNewPageOpensWhenItArrives() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.askNewPage("p1");
            dialogOf(screen).then("Q5");
            compare(dispatched("space.page.create")[0].parentPageId, "p1");
            compare(screen.view, "pages");
            Spaces.pageId = "p9";
            compare(screen.view, "page");
            compare(screen.openedPageId, "p9");
        }

        function test_aRefusalLeavesTheUserWhereTheyWere() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.askNewPage("");
            dialogOf(screen).then("Q5");
            publishSpace({ error: "No." });
            Spaces.pageId = "p4";
            compare(screen.view, "pages");
        }

        function test_aPageWrittenFromAThreadOpensWhenItArrives() {
            const screen = makeScreen({}, { awaitedPageId: "p9" });
            const arrived = createTemporaryQmlObject("import QtTest; SignalSpy { signalName: \"pageArrived\" }", screen);
            arrived.target = screen;
            // Its Space comes first, and is no reason to fall back to the list.
            Spaces.spaceId = "s2";
            compare(screen.view, "spaces");
            Spaces.pageId = "p9";
            compare(screen.view, "page");
            compare(arrived.count, 1);
        }

        function test_onlyThePageWrittenFromAThreadOpensByItself() {
            const screen = makeScreen({}, { awaitedPageId: "p9" });
            const arrived = createTemporaryQmlObject("import QtTest; SignalSpy { signalName: \"pageArrived\" }", screen);
            arrived.target = screen;
            // The user looks at another Space meanwhile, and its first page is selected.
            screen.openSpace("s1");
            Spaces.pageId = "p4";
            compare(screen.view, "pages");
            compare(arrived.count, 0);
            Spaces.spaceId = "s2";
            Spaces.pageId = "p9";
            compare(screen.view, "page");
            compare(screen.openedPageId, "p9");
            compare(arrived.count, 1);
        }

        function test_pickingAnotherSpaceStopsWaitingForTheWrittenPage() {
            const screen = makeScreen({ spaceId: "s2" }, { awaitedPageId: "p9" });
            const dropped = createTemporaryQmlObject("import QtTest; SignalSpy { signalName: \"awaitDropped\" }", screen);
            dropped.target = screen;
            // Its own Space keeps the wait: the controller still selects the page.
            screen.openSpace("s2");
            compare(dropped.count, 0);
            screen.openSpace("s1");
            compare(dropped.count, 1);
        }

        function test_pickingAnotherSpaceStopsWaitingForTheNewPage() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.pageExpected = true;
            screen.openSpace("s2");
            Spaces.spaceId = "s2";
            Spaces.pageId = "p9";
            compare(screen.view, "pages");
        }

        function test_aScreenMadeAgainIsBackOnItsStep() {
            const first = makeScreen();
            const moved = createTemporaryQmlObject("import QtTest; SignalSpy { signalName: \"stepMoved\" }", first);
            moved.target = first;
            first.openSpace("s1");
            first.openPage("p1");
            first.showComments("");
            compare(moved.signalArguments[moved.count - 1][0].view, "comments");
            const screen = makeScreen({}, { resumeStep: first.step });
            compare(screen.view, "comments");
            compare(screen.openedPageId, "p1");
            verify(screen.stepBack());
            compare(screen.view, "page");
        }

        function test_aStepWhoseSelectionWentResumesAsNearAsItCan() {
            const step = { view: "page", spaceId: "s1", pageId: "p1" };
            compare(makeScreen({ page: root.pageOf("p4") }, { resumeStep: step }).view, "pages");
            compare(makeScreen({ spaceId: "s2" }, { resumeStep: step }).view, "spaces");
        }

        function test_aWrittenPageSelectedBeforeTheScreenOpens() {
            const screen = makeScreen({ spaceId: "s2", page: root.pageOf("p9") }, { awaitedPageId: "p9" });
            compare(screen.view, "page");
            compare(screen.openedPageId, "p9");
        }

        function test_aPageThatGoesAwayIsNotReplacedByAnother() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.openPage("p1");
            Spaces.pageId = "p4";
            compare(screen.view, "pages");
        }

        function test_aSpaceThatGoesAwayLeadsBackToTheList() {
            const screen = makeScreen();
            screen.openSpace("s1");
            Spaces.spaceId = "s2";
            compare(screen.view, "spaces");
        }

        function openLinks() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.openPage("p1");
            Spaces.links.shown = true;
            screen.view = "links";
            return screen;
        }

        function test_leavingTheLinksClosesThem() {
            const screen = openLinks();
            compare(dispatched("space.links.close").length, 0);
            verify(screen.stepBack());
            compare(screen.view, "page");
            compare(dispatched("space.links.close").length, 1);
        }

        function test_aPageWhoseLinksShowGoesAwayToTheList() {
            const screen = openLinks();
            Spaces.pageId = "p4";
            compare(screen.view, "pages");
        }

        function test_aStepOnLinksTheControllerClosedResumesOnThePage() {
            const step = { view: "links", spaceId: "s1", pageId: "p1", deckId: "" };
            compare(makeScreen({}, { resumeStep: step }).view, "page");
            compare(makeScreen({ links: { shown: true, pageId: "p1" } }, { resumeStep: step }).view, "links");
        }

        function test_theSearchFieldEmptiesWhenTheControllerClearsTheSearch() {
            const screen = makeScreen();
            screen.openSpace("s1");
            const field = findChild(screen, "spaceSearchField");
            field.text = "alpha";
            Spaces.search.active = true;
            Spaces.search.changed();
            compare(field.text, "alpha");
            Spaces.search.active = false;
            Spaces.search.changed();
            compare(field.text, "");
        }

        function test_anotherSpaceEmptiesTheSearchField() {
            const screen = makeScreen();
            screen.openSpace("s1");
            const field = findChild(screen, "spaceSearchField");
            field.text = "alpha";
            Spaces.search.active = true;
            Spaces.spaceId = "s2";
            compare(field.text, "");
        }

        function test_aBlockMovesToTheSlotOneRowAway_data() {
            return [
                { tag: "up to the top", row: 1, choice: "up", after: "" },
                { tag: "up", row: 2, choice: "up", after: "b1" },
                { tag: "down", row: 0, choice: "down", after: "b2" }
            ];
        }

        function test_aBlockMovesToTheSlotOneRowAway(data) {
            const screen = makeScreen({ blocks: [root.block("b1", "One"), root.block("b2", "Two"), root.block("b3", "Three")] });
            const ids = ["b1", "b2", "b3"];
            screen.blockMenu(data.row, ids[data.row], "");
            sheetOf(screen).choose(data.choice);
            const move = dispatched("space.block.move")[0];
            compare(move.blockId, ids[data.row]);
            compare(move.afterBlockId, data.after);
        }

        function test_aBlockCannotMovePastTheEnds() {
            const screen = makeScreen({ blocks: [root.block("b1", "One"), root.block("b2", "Two")] });
            const enabled = id => sheetOf(screen).rows.find(row => row.id === id).enabled;
            screen.blockMenu(0, "b1", "One");
            compare(enabled("up"), false);
            compare(enabled("down"), true);
            screen.blockMenu(1, "b2", "Two");
            compare(enabled("up"), true);
            compare(enabled("down"), false);
        }

        function test_aPageIsNotOfferedAPlaceInsideItself() {
            const screen = makeScreen();
            screen.pickParent("p1");
            compare(sheetOf(screen).rows.map(row => row.id), ["p4"]);
            screen.pickParent("p2");
            compare(sheetOf(screen).rows.map(row => row.id), ["p1", "p4"]);
        }

        function test_aLinkIsOfferedTheOpenPagesOwnSubpages() {
            const screen = makeScreen();
            screen.pickLink(undefined);
            compare(sheetOf(screen).rows.map(row => row.id), ["p2"]);
            sheetOf(screen).choose("p2");
            const insert = dispatched("space.block.insert")[0];
            compare(insert.kind, "subpage_link");
            compare(insert.linkedPageId, "p2");
            compare(insert.text, "Q3");
            verify(!("afterBlockId" in insert));
        }

        function test_noSubpagesOffersNothingToLink() {
            const screen = makeScreen({ page: root.pageOf("p4") });
            screen.pickLink(undefined);
            compare(sheetOf(screen).rows.length, 1);
            compare(sheetOf(screen).rows[0].enabled, false);
        }

        function test_aPageInTheTrashIsOnlyRead() {
            const screen = makeScreen({ blocks: [root.block("b1", "One")], page: root.pageOf("p1", { trashed: true }) });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            verify(findChild(screen, "spaceTrashedNotice").visible);
            verify(!findChild(screen, "spaceAddBlock").visible);
            verify(root.editorOf(screen, "One").readOnly);
            verify(!findChild(screen, "spaceBlockMenu:One").visible);
        }

        function test_aCommentOnAPageInTheTrashCannotBeResolved() {
            const comment = { id: "c1", blockId: "", blockText: "", blockGone: false, body: "Note", resolved: false, byAgent: false };
            const screen = makeScreen({ comments: [comment], page: root.pageOf("p1", { trashed: true }) });
            screen.openSpace("s1");
            screen.openPage("p1");
            screen.showComments("");
            waitForRendering(screen);
            verify(!findChild(screen, "spaceCommentResolve:Note").visible);
        }

        function version(id, more) {
            return Object.assign({ version: id, at: "2026-10-31T10:00:00Z", byAgent: false, byUpdate: false, byFile: false, threadTitle: "", restoredFromAt: "" }, more ?? {});
        }

        function openHistory(history, state) {
            const screen = makeScreen(Object.assign({ history: Object.assign({ pageId: "p1", versions: [version(3), version(1)] }, history ?? {}) }, state ?? {}));
            screen.openSpace("s1");
            screen.openPage("p1");
            Spaces.history.shown = true;
            screen.view = "history";
            waitForRendering(screen);
            return screen;
        }

        function fileOf(more) {
            return Object.assign({ projectId: "shop", projectTitle: "shop", path: "docs/guide.md", missing: false, unwritten: false, conflictAt: "" }, more ?? {});
        }

        function openFilePage(file) {
            const screen = makeScreen({ page: root.pageOf("p1", { file: file }) });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            return screen;
        }

        function texts(item) {
            let found = item.visible && typeof item.text === "string" ? [item.text] : [];
            for (const child of item.children ?? [])
                found = found.concat(texts(child));
            return found;
        }

        function test_aFilePageSaysWhichFileItIs() {
            const screen = openFilePage(fileOf());
            verify(findChild(screen, "spacePageFile").visible);
            compare(findChild(screen, "spacePageFilePath").text, "The file docs/guide.md of shop");
            verify(findChild(screen, "spacePageFileShow").visible);
            verify(!findChild(screen, "spacePageFileGone").visible);
            verify(!findChild(screen, "spacePageFileConflict").visible);
        }

        function test_anOrdinaryPageSaysNothingOfAFile() {
            const screen = openFilePage(undefined);
            verify(!findChild(screen, "spacePageFile").visible);
            verify(!sheetIdsOf(screen, "p1").includes("showFile"));
        }

        function test_aGoneFileIsNotOfferedToShow() {
            const screen = openFilePage(fileOf({ missing: true }));
            verify(findChild(screen, "spacePageFileGone").visible);
            verify(!findChild(screen, "spacePageFileShow").visible);
            const ids = sheetIdsOf(screen, "p1");
            verify(!ids.includes("showFile"));
        }

        function test_aFileThatWonLeadsToTheHistory() {
            const screen = openFilePage(fileOf({ conflictAt: "2026-10-31T10:00:00Z" }));
            verify(findChild(screen, "spacePageFileConflict").visible);
            findChild(screen, "spacePageFileHistory").clicked();
            compare(screen.view, "history");
        }

        function sheetIdsOf(screen, id) {
            screen.pageMenu(id, id, "", {});
            const ids = sheetIds(screen);
            sheetOf(screen).close();
            return ids;
        }

        // A page of a project's Space is always its file: nothing stops it following it.
        function test_theOpenFilePagesMenuShowsItsFile() {
            const screen = openFilePage(fileOf());
            const ids = sheetIdsOf(screen, "p1");
            verify(ids.includes("showFile"));
            verify(!ids.includes("unlinkFile"));
            // Of a page only listed, its file is not known.
            verify(!sheetIdsOf(screen, "p2").includes("showFile"));
            screen.pageMenu("p1", "p1", "", {});
            sheetOf(screen).choose("showFile");
            compare(dispatched("space.page.showFile")[0].pageId, "p1");
        }

        function test_aVersionTheFileWroteSaysSo() {
            const screen = openHistory({ versions: [version(3, { byFile: true }), version(1)] });
            verify(texts(findChild(screen, "spaceHistoryRow:0")).includes("The project file · current"));
            verify(texts(findChild(screen, "spaceHistoryRow:1")).includes("You"));
        }

        function test_aPageMenuOpensTheHistoryOnThatPage() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.pageMenu("p2", "Q3", "p1");
            sheetOf(screen).choose("history");
            compare(screen.view, "history");
            compare(dispatched("space.selectPage")[0].pageId, "p2");
            compare(dispatched("space.history.open")[0].pageId, "p2");
        }

        function test_theTrashMenuOpensTheHistoryToo() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.trashMenu("p9");
            sheetOf(screen).choose("history");
            compare(screen.view, "history");
            compare(dispatched("space.history.open")[0].pageId, "p9");
        }

        function test_theNewestVersionCannotBeRestored() {
            const screen = openHistory();
            verify(!findChild(screen, "spaceHistoryRestore:0").visible);
            verify(findChild(screen, "spaceHistoryRestore:1").visible);
            findChild(screen, "spaceHistoryRestore:1").clicked();
            compare(dispatched("space.history.restore")[0].version, 1);
        }

        function test_aVersionSaysWhoWroteIt() {
            const screen = openHistory({ versions: [version(3, { byAgent: true, threadTitle: "Work" }), version(1)] });
            compare(findChild(screen, "spaceHistoryRow:0").threadTitle, "Work");
            verify(findChild(screen, "spaceHistoryRow:0").byAgent);
            verify(!findChild(screen, "spaceHistoryRow:1").byAgent);
        }

        function test_aTrashedPageOffersNoRestoreAndSaysWhy() {
            const screen = openHistory({}, { page: root.pageOf("p1", { trashed: true }) });
            verify(!findChild(screen, "spaceHistoryRestore:1").visible);
            verify(findChild(screen, "spaceHistoryNote").text.indexOf("trash") >= 0);
        }

        function test_aHistoryThatFailedCanBeAskedForAgain() {
            const screen = openHistory({ versions: [], failed: true });
            verify(findChild(screen, "spaceHistoryRetry").visible);
            findChild(screen, "spaceHistoryRetry").clicked();
            compare(dispatched("space.history.open")[0].pageId, "p1");
        }

        function test_moreVersionsComeOnlyWhenAskedFor() {
            const screen = openHistory({ hasMore: true });
            compare(dispatched("space.history.more").length, 0);
            findChild(screen, "spaceHistoryMore").clicked();
            compare(dispatched("space.history.more").length, 1);
        }

        function test_aVersionIsOnlyRead() {
            const screen = openHistory({ reading: true, version: { version: 1, at: "2026-10-31T10:00:00Z", title: "Roadmap" }, blocks: [root.block("b1", "Draft")] });
            screen.readVersion(1);
            compare(dispatched("space.history.read")[0].version, 1);
            waitForRendering(screen);
            verify(findChild(screen, "spaceVersionRestore").visible);
            const list = findChild(screen, "spaceVersionBlocks");
            verify(list.visible);
            compare(list.count, 1);
            verify(list.itemAtIndex(0).readOnly);
        }

        function test_aVersionDrawsItsChart() {
            const screen = openHistory({ reading: true, version: { version: 1, at: "2026-10-31T10:00:00Z", title: "Roadmap" }, blocks: [chartBlock()] });
            screen.readVersion(1);
            waitForRendering(screen);
            const chart = findChild(findChild(screen, "spaceVersionBlocks"), "spaceChart");
            tryVerify(() => chart !== null && chart.width > 0);
            compare(findChild(chart, "spaceChartTitle").text, "Signups");
        }

        function test_theNewestVersionOffersNoRestoreWhileRead() {
            const screen = openHistory({ reading: true, version: { version: 3, at: "2026-10-31T10:00:00Z", title: "Roadmap" } });
            screen.readVersion(3);
            verify(!findChild(screen, "spaceVersionRestore").visible);
        }

        function test_backStepsThroughTheVersionsToThePage() {
            const screen = openHistory({ reading: true, version: { version: 1, title: "Roadmap" } });
            screen.readVersion(1);
            verify(screen.stepBack());
            compare(screen.view, "history");
            compare(dispatched("space.history.back").length, 1);
            verify(screen.stepBack());
            compare(screen.view, "page");
            compare(dispatched("space.history.close").length, 1);
        }

        function test_aRestoreReturnsToTheVersions() {
            const screen = openHistory({ reading: true, version: { version: 1, title: "Roadmap" } });
            screen.readVersion(1);
            Spaces.history.reading = false;
            compare(screen.view, "history");
        }

        function test_theHistoryOfAPageThatWentClosesWithIt() {
            const screen = openHistory();
            Spaces.pageId = "p4";
            compare(screen.view, "pages");
            compare(dispatched("space.history.close").length, 1);
        }

        function test_aRebuiltScreenReturnsToTheHistoryIfStillOpen() {
            const shown = makeScreen({ history: { shown: true, pageId: "p1" } }, { resumeStep: { view: "history", spaceId: "s1", pageId: "p1" } });
            compare(shown.view, "history");
            const closed = makeScreen({}, { resumeStep: { view: "version", spaceId: "s1", pageId: "p1" } });
            compare(closed.view, "page");
        }

        function test_aCommentSaysItsBlockIsGone() {
            const screen = makeScreen({ blocks: [root.block("b1", "Draft")], comments: [
                { id: "c1", blockId: "b9", blockText: "", blockGone: true, body: "Why?", resolved: false, byAgent: false, createdAt: "" },
                { id: "c2", blockId: "", blockText: "", blockGone: false, body: "Page", resolved: false, byAgent: false, createdAt: "" },
                { id: "c3", blockId: "b1", blockText: "Draft", blockGone: false, body: "Here", resolved: false, byAgent: false, createdAt: "" }
            ] });
            screen.openSpace("s1");
            screen.openPage("p1");
            screen.showComments("");
            waitForRendering(screen);
            compare(findChild(screen, "spaceCommentBlock:Why?").text, "On a block no longer on this page");
            compare(findChild(screen, "spaceCommentBlock:Page").text, "");
            compare(findChild(screen, "spaceCommentBlock:Here").text, "Draft");
        }

        function updateOf(more) {
            return Object.assign({ instruction: "Summarise", cadence: { type: "interval", everyMs: 7200000 }, cadenceLabel: "Every 2 hours", enabled: true, nextRunAt: "2026-09-23T12:00:00Z", lastRunStatus: "never" }, more ?? {});
        }

        function openPageWith(schedule, more, blocks) {
            const screen = makeScreen({ page: root.pageOf("p1", Object.assign({ schedule: schedule }, more ?? {})), blocks: blocks ?? [] });
            screen.openSpace("s1");
            screen.openPage("p1");
            return screen;
        }

        function test_aPageWithNoUpdateOffersOnlyTheWayToGiveItOne() {
            const screen = openPageWith(null);
            screen.pageMenu("p1", "Roadmap", "");
            const ids = sheetOf(screen).rows.map(row => row.id);
            verify(ids.includes("update"));
            verify(!ids.includes("updateRun"));
            verify(!ids.includes("updatePause"));
            verify(!ids.includes("updateRemove"));
        }

        function test_theTreeDoesNotOfferAnUpdateItCannotSee() {
            const screen = makeScreen({ page: root.pageOf("p1", { schedule: updateOf() }) });
            screen.openSpace("s1");
            screen.pageMenu("p1", "Roadmap", "");
            verify(!sheetOf(screen).rows.map(row => row.id).includes("update"));
        }

        function test_aPausedUpdateResumesAndARunningOneCannotBeRunAgain() {
            const screen = openPageWith(updateOf({ enabled: false, lastRunStatus: "running" }));
            screen.pageMenu("p1", "Roadmap", "");
            compare(sheetOf(screen).rows.find(row => row.id === "updateRun").enabled, false);
            sheetOf(screen).choose("updatePause");
            compare(dispatched("space.page.schedule.setEnabled")[0].enabled, true);
        }

        function test_theCadenceCanBeKeptAsItIs() {
            const held = { type: "fixed_time", timeOfDay: "07:30", weekdays: [1, 3] };
            const screen = openPageWith(updateOf({ cadence: held, cadenceLabel: "Mon, Wed at 07:30" }));
            screen.askUpdate();
            dialogOf(screen).save();
            sheetOf(screen).choose("keep");
            const set = dispatched("space.page.schedule.set")[0];
            compare(set.instruction, "Summarise");
            compare(set.cadence.timeOfDay, "07:30");
            compare(set.cadence.weekdays, [1, 3]);
        }

        function test_aNewTimeKeepsTheDaysItRunsOn() {
            const held = { type: "fixed_time", timeOfDay: "07:30", weekdays: [1, 3] };
            const screen = openPageWith(updateOf({ cadence: held, cadenceLabel: "Mon, Wed at 07:30" }));
            screen.askUpdate();
            dialogOf(screen).save();
            sheetOf(screen).choose("time");
            findChild(screen, "spaceTextField").text = "09:15";
            dialogOf(screen).save();
            const set = dispatched("space.page.schedule.set")[0];
            compare(set.cadence.timeOfDay, "09:15");
            compare(set.cadence.weekdays, [1, 3]);
        }

        function test_anIntervalGoesToTheMcInMilliseconds() {
            const screen = openPageWith(null);
            screen.askUpdate();
            findChild(screen, "spaceTextField").text = " List open questions ";
            dialogOf(screen).save();
            verify(!sheetOf(screen).rows.map(row => row.id).includes("keep"));
            sheetOf(screen).choose("every:6");
            const set = dispatched("space.page.schedule.set")[0];
            compare(set.instruction, "List open questions");
            compare(set.cadence.type, "interval");
            compare(set.cadence.everyMs, 21600000);
        }

        function test_thePageShowsItsUpdateAndWhatItWrote() {
            const screen = openPageWith(updateOf({ lastRunStatus: "failed", lastRunError: "the model is overloaded" }), { writtenAt: "2026-09-23T08:00:00Z" }, [root.block("b1", "Three threads", { kind: "generated" })]);
            waitForRendering(screen);
            const card = findChild(screen, "spacePageUpdate");
            verify(card.visible);
            compare(findChild(card, "spaceUpdateSays").text, "Summarise");
            verify(findChild(card, "spaceUpdateFailure").text.includes("the model is overloaded"));
            verify(!findChild(card, "spaceUpdateRun").visible);
            verify(!root.showing(screen, "spaceBlockEditor:Three threads"));
            tryVerify(() => findChild(screen, "spaceGenerated") !== null);
        }

        function test_whatWasWrittenGoesToTheMcWhenTheEditorLosesFocus() {
            const screen = makeScreen({ blocks: [root.block("b1", "Draft")] });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            const editor = root.editorOf(screen, "Draft");
            verify(findChild(screen, "spaceEditDone").visible);
            editor.text = "Final";
            screen.stepBack();
            const update = dispatched("space.block.update")[0];
            compare(update.blockId, "b1");
            compare(update.text, "Final");
        }

        function openWith(blocks) {
            const screen = makeScreen({ blocks: blocks });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            return screen;
        }

        // features/space/markdown.feature, Inline formatting: a block is drawn
        // through the chat's Markdown brick, untrusted, until it is edited.
        function test_aBlockIsDrawnWithItsInlineFormatting() {
            const source = "Ship **soon**, ~~later~~ with `mix test` and [the docs](https://example.com)";
            const screen = openWith([root.block("b1", source)]);
            tryVerify(() => findChild(screen, "spaceBlockText:" + source) !== null);
            compare(findChild(screen, "spaceBlock:" + source).editor, null, "an idle block holds no editor");
            const drawn = findChild(screen, "spaceBlockText:" + source);
            verify(drawn.visible);
            verify(!drawn.trusted);
            const html = findChild(drawn, "markdownProse").text;
            verify(/<(b|strong)>soon<\/(b|strong)>/.test(html), html);
            verify(/<s>later<\/s>/.test(html), html);
            verify(/class="c"/.test(html), html);
            verify(html.includes("href=\"https://example.com\""), html);
            verify(!html.includes("**") && !html.includes("~~"), html);
        }

        // features/space/markdown.feature, Tables and Code (#854): drawn as the
        // chat draws them until tapped, then edited as their source.
        function test_aTableIsDrawnAsAGridAndEditedAsItsSource() {
            const table = "| Step | Owner | Done |\n| :--- | :---: | ---: |\n| **MC** | a \\| b | 3 |";
            const screen = openWith([root.block("b1", table, { kind: "table" })]);
            tryVerify(() => findChild(screen, "spaceBlockText:" + table) !== null);
            const shown = findChild(screen, "spaceBlock:" + table);
            compare(shown.editor, null, "a drawn table holds no editor");
            const grid = findChild(findChild(shown, "spaceBlockText:" + table), "markdownTable");
            verify(grid !== null);
            compare(grid.spec.align, ["left", "center", "right"]);
            compare(grid.spec.rows[0][1], "a | b");
            mouseClick(grid, 20, 10);
            verify(shown.editor !== null && shown.editor.activeFocus);
            compare(shown.editor.text, table);
            compare(shown.editor.wrapMode, TextEdit.NoWrap);
            shown.editor.focus = false;
            compare(shown.editor, null);
        }

        function test_aCodeBlockIsDrawnAsCodeAndItsCopyEditsNothing() {
            const code = "echo hi\n  done";
            const screen = openWith([root.block("b1", code, { kind: "code", language: "sh" })]);
            tryVerify(() => findChild(screen, "spaceBlockText:" + code) !== null);
            const shown = findChild(screen, "spaceBlock:" + code);
            const drawn = findChild(shown, "spaceBlockText:" + code);
            const box = findChild(drawn, "markdownCode");
            verify(box !== null);
            compare(box.code, code);
            compare(findChild(box, "codeLabel").text, "sh");
            tryVerify(() => box.height > 30 && drawn.height >= box.height, 1000, "the code is laid out");
            mouseClick(findChild(box, "copyCode"));
            compare(shown.editor, null, "copying does not edit");
            mouseClick(findChild(box, "codeText"), 4, 4);
            verify(shown.editor !== null && shown.editor.activeFocus);
            compare(shown.editor.text, code);
            compare(shown.editor.font.family, Theme.fontMono.length > 0 ? Theme.fontMono : "monospace");
        }

        // A tap on a link opens it; a tap anywhere else edits the source.
        function test_aTapOpensALinkAndElsewhereEditsTheSource() {
            const source = "[docs](https://example.com) and more words after it";
            const screen = openWith([root.block("b1", source)]);
            tryVerify(() => findChild(screen, "spaceBlockText:" + source) !== null);
            const shown = findChild(screen, "spaceBlock:" + source);
            const drawn = findChild(shown, "spaceBlockText:" + source);
            const prose = findChild(drawn, "markdownProse");
            const link = drawn.mapFromItem(prose, 4, prose.height / 2);
            mouseClick(drawn, link.x, link.y);
            compare(Shell.openedExternally, ["https://example.com"]);
            compare(shown.editor, null, "a link is followed, not edited");

            mouseClick(drawn, prose.implicitWidth - 2, prose.height / 2);
            verify(shown.editor !== null && shown.editor.activeFocus);
            compare(shown.editor.text, source);
            compare(Shell.openedExternally, ["https://example.com"]);
            shown.editor.focus = false;
            compare(shown.editor, null);
            verify(root.showing(shown, "spaceBlockText:" + source));
        }

        // A link to a path or an anchor, which nothing opens, edits like any text.
        function test_aTapOnALinkNothingOpensEditsTheSource() {
            const source = "[spec](./spec.md) and more words after it";
            const screen = openWith([root.block("b1", source)]);
            tryVerify(() => findChild(screen, "spaceBlockText:" + source) !== null);
            const shown = findChild(screen, "spaceBlock:" + source);
            const drawn = findChild(shown, "spaceBlockText:" + source);
            const prose = findChild(drawn, "markdownProse");
            const link = drawn.mapFromItem(prose, 4, prose.height / 2);
            compare(drawn.linkAt(link.x, link.y), "./spec.md");
            mouseClick(drawn, link.x, link.y);
            compare(Shell.openedExternally, []);
            verify(shown.editor !== null && shown.editor.activeFocus);
            compare(shown.editor.text, source);
        }

        // An item's further lines stay in it, and a text the brick would read
        // as no item (a rule of the bullet's dashes, a quote, a table) keeps its
        // marker in the lead.
        function test_anItemKeepsTextThatReadsAsNoItem() {
            const item = { kind: "bullet", markdownLead: "- " };
            const screen = openWith([root.block("b1", "--", item), root.block("b2", "> quoted", item), root.block("b4", "\t> tabbed", item), root.block("b5", "Name | Age\n---|---", item), root.block("b6", "| just text", item), root.block("b3", "First\n\nSecond", item)]);
            tryVerify(() => findChild(screen, "spaceBlock:First\n\nSecond") !== null);
            for (const text of ["--", "> quoted", "\t> tabbed", "Name | Age\n---|---"]) {
                const shown = findChild(screen, "spaceBlock:" + text);
                compare(shown.marker, "", text);
                compare(findChild(shown, "spaceBlockText:" + text).text, text);
                compare(findChild(screen, "spaceMarkdownLead:" + text).text, "- ", text);
            }
            // A pipe over no delimiter row is no table: the item is drawn.
            compare(findChild(screen, "spaceBlock:| just text").marker, "- ");
            const both = findChild(screen, "spaceBlock:First\n\nSecond");
            compare(both.marker, "- ");
            compare(findChild(both, "spaceBlockText:First\n\nSecond").text, "- First\n  \n  Second");
        }

        // A ticked item is drawn struck out, a heading at its weight.
        function test_aTickedItemIsDrawnStruckOut() {
            const screen = openWith([root.block("b1", "Ship *it*", { kind: "checklist", checked: true }), root.block("b2", "Plan", { kind: "heading", level: 1 })]);
            tryVerify(() => findChild(screen, "spaceBlockText:Plan") !== null);
            verify(findChild(screen, "spaceBlockText:Ship *it*").struck);
            verify(!findChild(screen, "spaceBlockText:Plan").struck);
            compare(findChild(screen, "spaceBlockText:Plan").fontWeight, Font.DemiBold);
        }

        // The prompt aimed at the open page, as ComposerController publishes it.
        function aimPrompt(pageId) {
            Shell.state = Object.assign({}, Shell.state, {
                composer: Object.assign({}, Shell.state.composer, {
                    target: "page#" + pageId,
                    routeKind: "page",
                    pageId: pageId,
                    project: { id: "shop", title: "shop" },
                    projects: [{ id: "shop", title: "shop" }, { id: "docs", title: "docs" }],
                    followUpBehavior: ""
                })
            });
        }

        // The page's menu opens the page and starts an ask in its prompt from what is
        // typed there; the controller puts `@agent` ahead of it.
        function test_aPageMenuStartsAnAskInThePagesPrompt() {
            const screen = makeScreen();
            aimPrompt("p2");
            screen.openSpace("s1");
            screen.pageMenu("p2", "Q3", "p1");
            sheetOf(screen).choose("agent");
            compare(screen.view, "page");
            compare(screen.openedPageId, "p2");
            compare(dispatched("composer.ask").length, 1);
            verify(!dialogOf(screen).opened);
            const composer = findChild(screen, "spaceComposer");
            verify(composer.visible);
            composer.editor.text = "the plan";
            screen.pageMenu("p2", "Q3", "p1");
            sheetOf(screen).choose("agent");
            compare(dispatched("composer.ask").length, 2);
            const actions = Shell.dispatchedActions.map(entry => entry.action);
            verify(actions.lastIndexOf("composer.text.set") < actions.lastIndexOf("composer.ask"));
        }

        // Words the controller does not send to an agent are written as a block of
        // the kind chosen, at the end of the page; only the open page's.
        function test_thePromptsWordsAreWrittenAsABlock() {
            const screen = makeScreen({ blocks: [root.block("b1", "Draft")] });
            aimPrompt("p1");
            screen.openSpace("s1");
            screen.openPage("p1");
            Shell.actionRequested("space.prompt.write", { pageId: "p1", text: "First idea" });
            compare(dispatched("space.block.insert"), [{ pageId: "p1", checked: false, kind: "paragraph", text: "First idea" }]);
            Shell.actionRequested("space.prompt.write", { pageId: "p9", text: "Elsewhere" });
            compare(dispatched("space.block.insert").length, 1);
            Shell.actionRequested("space.prompt.write", { pageId: "p1", text: "/visualize weekly turns" });
            compare(dispatched("space.block.visualize"), [{ pageId: "p1", request: "/visualize weekly turns" }]);
        }

        // A `/` offers the kinds of block; the one picked writes the next block,
        // and a heading goes back to text after one.
        function test_aSlashPicksTheKindOfBlock() {
            const screen = makeScreen();
            aimPrompt("p1");
            screen.openSpace("s1");
            screen.openPage("p1");
            const composer = findChild(screen, "spaceComposer");
            const slash = findChild(screen, "spaceSlashMenu");
            composer.editor.text = "/hea";
            tryVerify(() => slash.visible);
            compare(slash.shown.map(entry => entry.kind), ["heading"]);
            verify(slash.choose());
            compare(composer.editor.text, "");
            compare(findChild(screen, "spaceNewKind").text, "Heading");
            Shell.actionRequested("space.prompt.write", { pageId: "p1", text: "Goals" });
            compare(dispatched("space.block.insert")[0].kind, "heading");
            compare(findChild(screen, "spaceNewKind").text, "Text");
            composer.editor.text = "/vis";
            tryVerify(() => slash.visible);
            verify(slash.choose());
            compare(composer.editor.text, "/visualize ");
        }

        // While the prompt asks an agent it says where, and the project can be changed.
        function test_anAskSaysWhereItRuns() {
            const screen = makeScreen();
            aimPrompt("p1");
            screen.openSpace("s1");
            screen.openPage("p1");
            const composer = findChild(screen, "spaceComposer");
            const project = findChild(screen, "spaceAskProject");
            verify(!project.visible);
            composer.editor.text = "@agent tidy this";
            tryVerify(() => project.visible);
            verify(!findChild(screen, "spaceNewKind").visible);
            compare(project.text, "shop");
            project.clicked();
            compare(sheetIds(screen), ["shop", "docs"]);
            sheetOf(screen).choose("docs");
            compare(dispatched("composer.project.set"), [{ projectId: "docs" }]);
        }

        // A page in the trash has no prompt.
        function test_aTrashedPageHasNoPrompt() {
            const screen = makeScreen({ page: root.pageOf("p1", { trashed: true }) });
            aimPrompt("p1");
            screen.openSpace("s1");
            screen.openPage("p1");
            verify(!findChild(screen, "spaceComposer").visible);
        }

        function test_aStoppingAgentCanBeStoppedAgain() {
            const screen = makeScreen({ agent: { status: "stopping", request: "tidy this", threadId: "t9" } });
            screen.openSpace("s1");
            screen.openPage("p1");
            mouseClick(findChild(screen, "spaceAgentStop"));
            compare(dispatched("space.agent.stop"), [{ pageId: "p1" }]);
        }

        function test_aWorkingAgentCanBeFollowedAndStopped() {
            const screen = makeScreen({ agent: { status: "running", request: "tidy this", threadId: "t9" } });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            compare(findChild(screen, "spaceAgentText").text, "An agent is working on “tidy this”.");
            verify(!findChild(screen, "spaceAgentDismiss").visible);
            mouseClick(findChild(screen, "spaceAgentStop"));
            compare(dispatched("space.agent.stop"), [{ pageId: "p1" }]);
            mouseClick(findChild(screen, "spaceAgentOpenThread"));
            compare(dispatched("space.agent.openThread").length, 1);
        }

        function test_aFailedAgentLeadsToTheHistoryAndCanBeDismissed() {
            const screen = makeScreen({ agent: { status: "failed", error: "out of credits", request: "tidy", threadId: "t9" } });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            compare(findChild(screen, "spaceAgentText").text, "The agent failed: out of credits. The page stays as it last wrote it.");
            verify(!findChild(screen, "spaceAgentStop").visible);
            mouseClick(findChild(screen, "spaceAgentDismiss"));
            compare(dispatched("space.agent.dismiss"), [{ pageId: "p1" }]);
            mouseClick(findChild(screen, "spaceAgentHistory"));
            compare(screen.view, "history");
        }

        function test_whatWasWrittenIsNotLostWithTheScreen() {
            const screen = makeScreen({ blocks: [root.block("b1", "Draft")] });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            const editor = root.editorOf(screen, "Draft");
            editor.text = "Final";
            screen.destroy();
            tryCompare(Shell, "dispatchCount", 5);
            compare(dispatched("space.block.update")[0].text, "Final");
        }

        function chartBlock() {
            return root.block("c1", "Signups (a chart; Numbers from this page)", {
                kind: "chart",
                chart: { type: "bar", title: "Signups", labels: ["May", "June"], series: [{ name: "Signups", values: [3, 5] }], request: "signups", source: "Numbers from this page" }
            });
        }

        function openChart(row = chartBlock()) {
            const screen = makeScreen({ blocks: [row] });
            screen.openSpace("s1");
            screen.openPage("p1");
            waitForRendering(screen);
            return screen;
        }

        function test_aChartIsDrawnAndNotWrittenIn() {
            const screen = openChart();
            tryVerify(() => findChild(screen, "spaceChart") !== null);
            compare(findChild(screen, "spaceChartTitle").text, "Signups");
            compare(findChild(screen, "spaceChartSource").text, "Numbers from this page");
            verify(!root.showing(screen, "spaceBlockEditor:Signups (a chart; Numbers from this page)"));
        }

        function test_aChartShowsItsNumbers() {
            const screen = openChart();
            tryVerify(() => findChild(screen, "spaceChartNumbers") !== null);
            mouseClick(findChild(screen, "spaceChartNumbers"));
            tryVerify(() => findChild(screen, "spaceChartCell:May") !== null);
        }

        function test_aChartWhoseNumbersDoNotMatchItsLabelsIsNotDrawn() {
            const row = chartBlock();
            row.chart.series[0].values = [3];
            const screen = openChart(row);
            tryVerify(() => findChild(screen, "spaceChartUnmatched") !== null);
            tryVerify(() => findChild(screen, "spaceChartUnmatched").visible);
            verify(findChild(screen, "spaceChartBar") === null);
        }

        function test_theAddMenuAsksForAChartWhereItWasOpened() {
            const screen = openChart();
            screen.addBlockMenu("c1");
            sheetOf(screen).choose("chart");
            dialogOf(screen).then("weekly turns");
            compare(dispatched("space.block.visualize")[0].request, "weekly turns");
            compare(dispatched("space.block.visualize")[0].afterBlockId, "c1");
        }

        function test_askingAgainOffersTheWordsAndReplacesTheChart() {
            const screen = openChart();
            screen.blockMenu(0, "c1", "", "signups");
            sheetOf(screen).choose("again");
            compare(dialogOf(screen).written, "signups");
            dialogOf(screen).then(dialogOf(screen).written);
            compare(dispatched("space.block.visualize")[0].request, "signups");
            compare(dispatched("space.block.visualize")[0].blockId, "c1");
        }

        function test_onlyAChartIsAskedForAgain() {
            const screen = makeScreen({ blocks: [root.block("b1", "One")] });
            screen.blockMenu(0, "b1", "One");
            verify(!sheetOf(screen).rows.some(row => row.id === "again"));
        }

        function test_aChartBeingDrawnIsShown() {
            const screen = openChart();
            verify(!findChild(screen, "spaceDrawing").visible);
            publishSpace({ drawing: true });
            tryVerify(() => findChild(screen, "spaceDrawing").visible);
        }

        function deckState(more) {
            return Object.assign({
                decks: [{ id: "d1", title: "Pitch" }],
                slides: [{ id: "s1", title: "One", body: "" }, { id: "s2", title: "Two", body: "" }, { id: "s3", title: "Three", body: "" }],
                deck: { id: "d1", title: "Pitch", trashed: false }
            }, more ?? {});
        }

        function test_aNewDeckOpensWhenItArrives() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.askNewDeck();
            dialogOf(screen).then("Pitch");
            compare(dispatched("space.deck.create")[0].title, "Pitch");
            compare(screen.view, "pages");
            Spaces.deckId = "d9";
            compare(screen.view, "deck");
            compare(screen.openedDeckId, "d9");
        }

        function test_aDeckMadeFromAPageOpensWhenItArrives() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.pageMenu("p1", "Roadmap", "");
            sheetOf(screen).choose("deck");
            compare(dispatched("space.deck.createFromPage")[0].pageId, "p1");
            Spaces.deckId = "d9";
            compare(screen.view, "deck");
        }

        function test_aRefusedDeckLeavesTheUserWhereTheyWere() {
            const screen = makeScreen();
            screen.openSpace("s1");
            screen.askNewDeck();
            dialogOf(screen).then("Pitch");
            publishSpace({ error: "No." });
            Spaces.deckId = "d9";
            compare(screen.view, "pages");
        }

        function test_backLeavesTheDeckForTheListOfPagesAndDecks() {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            compare(dispatched("space.selectDeck")[0].deckId, "d1");
            compare(screen.view, "deck");
            verify(screen.stepBack());
            compare(screen.view, "pages");
        }

        function test_aDeckThatGoesAwayLeadsBackToTheList() {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            Spaces.deckId = "";
            compare(screen.view, "pages");
        }

        function test_backLeavesThePresenterBeforeTheDeck() {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            Spaces.presenting = true;
            verify(screen.stepBack());
            compare(dispatched("space.deck.leave").length, 1);
            compare(screen.view, "deck");
            Spaces.presenting = false;
            verify(screen.stepBack());
            compare(screen.view, "pages");
        }

        function test_aTapOnTheLeftThirdOfThePresenterGoesBack() {
            const screen = makeScreen(deckState({ presenting: true, slide: { id: "s2", title: "Two", body: "" }, slideNumber: 2, slideCount: 3 }));
            const tap = findChild(Overlay.overlay ?? screen, "spacePresenterTap") ?? findChild(screen, "spacePresenterTap");
            tryVerify(() => tap.visible && tap.width > 0);
            mouseClick(tap, tap.width / 6, tap.height / 2);
            compare(dispatched("space.deck.step")[0].by, -1);
            mouseClick(tap, tap.width * 5 / 6, tap.height / 2);
            compare(dispatched("space.deck.step")[1].by, 1);
        }

        function test_aDeckScreenMadeAgainIsBackOnItsStep() {
            const first = makeScreen(deckState());
            first.openSpace("s1");
            first.openDeck("d1");
            const step = first.step;
            compare(makeScreen(deckState(), { resumeStep: step }).view, "deck");
            compare(makeScreen(deckState({ deck: { id: "d2", title: "Other", trashed: false } }), { resumeStep: step }).view, "pages");
        }

        function test_aSlideMovesToTheSlotOneRowAway_data() {
            return [
                { tag: "up to the top", row: 1, choice: "up", after: "" },
                { tag: "up", row: 2, choice: "up", after: "s1" },
                { tag: "down", row: 0, choice: "down", after: "s2" }
            ];
        }

        function test_aSlideMovesToTheSlotOneRowAway(data) {
            const screen = makeScreen(deckState());
            const ids = ["s1", "s2", "s3"];
            screen.slideMenu(data.row, ids[data.row]);
            sheetOf(screen).choose(data.choice);
            const move = dispatched("space.slide.move")[0];
            compare(move.slideId, ids[data.row]);
            compare(move.afterSlideId, data.after);
        }

        function test_aSlideCannotMovePastTheEnds() {
            const screen = makeScreen(deckState());
            const enabled = id => sheetOf(screen).rows.find(row => row.id === id).enabled;
            screen.slideMenu(0, "s1");
            compare(enabled("up"), false);
            screen.slideMenu(2, "s3");
            compare(enabled("down"), false);
        }

        function test_aDeckInTheTrashIsOnlyRead() {
            const screen = makeScreen(deckState({ decks: [], deckTrash: [{ id: "d1", title: "Pitch", trashedAt: "2026-10-01T10:00:00Z" }], deck: { id: "d1", title: "Pitch", trashed: true } }));
            screen.openSpace("s1");
            screen.openDeck("d1");
            tryVerify(() => findChild(screen, "spaceSlideTitle:0") !== null);
            verify(findChild(screen, "spaceDeckTrashedNotice").visible);
            verify(!findChild(screen, "spaceAddSlide").visible);
            verify(!findChild(screen, "spaceDeckPresent").visible);
            verify(findChild(screen, "spaceSlideTitle:0").readOnly);
            verify(!findChild(screen, "spaceSlideMenu:0").visible);
            screen.deckTrashMenu("d1");
            sheetOf(screen).choose("restore");
            compare(dispatched("space.deck.restore")[0].deckId, "d1");
        }

        function test_aSlideBeingWrittenSurvivesPickingADeckInTheTrash_data() {
            return [
                { tag: "title", field: "spaceSlideTitle:0", write: { title: "First" } },
                { tag: "body", field: "spaceSlideBody:0", write: { body: "First" } }
            ];
        }

        function test_aSlideBeingWrittenSurvivesPickingADeckInTheTrash(data) {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            tryVerify(() => findChild(screen, data.field) !== null);
            const editor = findChild(screen, data.field);
            editor.forceActiveFocus();
            editor.text = "First";
            Spaces.load(deckState({
                spaceId: "s1",
                spaceName: "Research",
                decks: [],
                deckTrash: [{ id: "d9", title: "Old", trashedAt: "2026-10-01T10:00:00Z" }],
                deck: { id: "d9", title: "Old", trashed: true },
                slides: [{ id: "s9", title: "Gone", body: "" }]
            }));
            tryVerify(() => dispatched("space.slide.update").length === 1);
            compare(dispatched("space.slide.update")[0], Object.assign({ spaceId: "s1", slideId: "s1" }, data.write));
        }

        function test_aSlideBeingWrittenIsNotLostWithTheScreen() {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            tryVerify(() => findChild(screen, "spaceSlideBody:0") !== null);
            const editor = findChild(screen, "spaceSlideBody:0");
            editor.forceActiveFocus();
            editor.text = "First";
            screen.destroy();
            tryVerify(() => dispatched("space.slide.update").length > 0);
            waitForRendering(root);
            compare(dispatched("space.slide.update"), [{ spaceId: "s1", slideId: "s1", body: "First" }]);
        }

        function test_leavingASlideKeepsAnEditFromAnotherClient_data() {
            return [
                { tag: "title", field: "spaceSlideTitle:0", role: "title" },
                { tag: "body", field: "spaceSlideBody:0", role: "body" }
            ];
        }

        function test_leavingASlideKeepsAnEditFromAnotherClient(data) {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            tryVerify(() => findChild(screen, data.field) !== null);
            const editor = findChild(screen, data.field);
            editor.forceActiveFocus();
            Spaces.slides.setProperty(0, data.role, "Theirs");
            editor.focus = false;
            compare(dispatched("space.slide.update"), []);
            compare(editor.text, "Theirs");
        }

        function test_writingOverAnEditFromAnotherClientIsTheUsersToMake() {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            tryVerify(() => findChild(screen, "spaceSlideTitle:0") !== null);
            const editor = findChild(screen, "spaceSlideTitle:0");
            editor.forceActiveFocus();
            editor.text = "Mine";
            Spaces.slides.setProperty(0, "title", "Theirs");
            editor.focus = false;
            compare(dispatched("space.slide.update"), [{ spaceId: "s1", slideId: "s1", title: "Mine" }]);
        }

        function test_leavingADeckInTheTrashWritesNothing() {
            const screen = makeScreen(deckState({ decks: [], deckTrash: [{ id: "d1", title: "Pitch", trashedAt: "2026-10-01T10:00:00Z" }], deck: { id: "d1", title: "Pitch", trashed: true } }));
            screen.openSpace("s1");
            screen.openDeck("d1");
            tryVerify(() => findChild(screen, "spaceSlideTitle:0") !== null);
            const title = findChild(screen, "spaceSlideTitle:0");
            title.forceActiveFocus();
            title.focus = false;
            screen.destroy();
            waitForRendering(root);
            compare(dispatched("space.slide.update"), []);
        }

        function test_aDeckInTheListOffersPresentingAndTheTrash() {
            const screen = makeScreen(deckState());
            screen.deckMenu("d1", "Pitch");
            sheetOf(screen).choose("present");
            compare(dispatched("space.deck.present")[0].deckId, "d1");
            screen.deckMenu("d1", "Pitch");
            sheetOf(screen).choose("trash");
            compare(dispatched("space.deck.trash")[0].deckId, "d1");
        }

        function test_aRenameAnsweredAfterTheSpaceChangedGoesToItsOwnSpace() {
            const screen = makeScreen(deckState());
            screen.deckMenu("d1", "Pitch");
            sheetOf(screen).choose("rename");
            Spaces.spaceId = "s2";
            dialogOf(screen).then("Renamed");
            const rename = dispatched("space.deck.rename")[0];
            compare(rename.spaceId, "s1");
            compare(rename.deckId, "d1");
            compare(rename.title, "Renamed");
        }

        // A page open on a diagram as the MC imports a "mermaid" fence: a code
        // block in "mermaid" holding the bare source (HalC2.Space.Markdown).
        function openDiagram(source) {
            Diagrams.reset();
            const text = source;
            const screen = makeScreen({ blocks: [root.block("b1", text, { kind: "code", language: "mermaid" })] });
            screen.openSpace("s1");
            screen.openPage("p1");
            tryVerify(() => findChild(screen, "spaceDiagram:" + text) !== null);
            return { screen: screen, text: text };
        }

        function test_aMermaidBlockIsDrawnInPlaceOfItsSource() {
            const source = "flowchart LR\n  Cart --> Pay";
            const page = openDiagram(source);
            const editor = findChild(page.screen, "spaceBlockEditor:" + page.text);
            verify(editor.visible, "the source shows until it is drawn");
            compare(findChild(page.screen, "mermaidStatus").text, "Drawing the diagram…");
            verify(("dark\n" + source) in Diagrams.asked, "asked for in the phone's theme");

            const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="40"><rect width="120" height="40" fill="#336699"/></svg>';
            Diagrams.answer(source, "dark", { status: "drawn", kind: "flowchart", url: "data:image/svg+xml;base64," + Qt.btoa(Array.from(svg, c => c.charCodeAt(0))), width: 120, height: 40 });
            const image = findChild(page.screen, "mermaidImage");
            tryCompare(image, "status", Image.Ready);
            verify(image.visible);
            verify(!editor.visible, "the picture takes the source's place");

            // The source is a tap away, to read or edit, and back.
            const toggle = findChild(page.screen, "spaceDiagramSource:" + page.text);
            verify(toggle.visible);
            toggle.clicked();
            verify(editor.visible);
            verify(!image.visible);
            toggle.clicked();
            verify(image.visible);
            verify(!editor.visible);
        }

        // What the user writes in the source is saved when they leave it, and
        // drawn once the MC has it.
        function test_aSavedEditToTheDiagramSourceIsDrawnAgain() {
            const source = "flowchart LR\n  Cart --> Pay";
            const page = openDiagram(source);
            Diagrams.answer(source, "dark", { status: "drawn", kind: "flowchart", url: "", width: 120, height: 40 });
            findChild(page.screen, "spaceDiagramSource:" + page.text).clicked();
            const editor = findChild(page.screen, "spaceBlockEditor:" + page.text);
            editor.forceActiveFocus();
            const ours = source + "\n  Pay --> Ship";
            editor.text = ours;
            editor.focus = false;
            compare(dispatched("space.block.update")[0].text, ours);

            Spaces.blocks.setProperty(0, "text", ours);
            verify(("dark\n" + source + "\n  Pay --> Ship") in Diagrams.asked, "the new source is asked for");
            Diagrams.answer(source + "\n  Pay --> Ship", "dark", { status: "drawn", kind: "flowchart", url: "", width: 120, height: 60 });
            verify(findChild(page.screen, "spaceDiagram:" + ours).visible, "drawn again with the new node");
            verify(!editor.visible, "in place of the source");
        }

        // Another client's or an agent's edit arriving mid-sentence neither
        // hides the source nor takes the keyboard away.
        function test_anEditFromElsewhereLeavesTheDiagramSourceBeingWritten() {
            const source = "flowchart LR\n  Cart --> Pay";
            const page = openDiagram(source);
            Diagrams.answer(source, "dark", { status: "drawn", kind: "flowchart", url: "", width: 120, height: 40 });
            findChild(page.screen, "spaceDiagramSource:" + page.text).clicked();
            const editor = findChild(page.screen, "spaceBlockEditor:" + page.text);
            editor.forceActiveFocus();
            verify(editor.activeFocus);

            const theirs = source + "\n  Pay --> Ship";
            Spaces.blocks.setProperty(0, "text", theirs);
            Diagrams.answer(theirs, "dark", { status: "drawn", kind: "flowchart", url: "", width: 120, height: 60 });
            verify(editor.visible, "the source stays");
            verify(editor.activeFocus, "the user is still writing");
            compare(dispatched("space.block.update").length, 0);
        }

        function test_aMermaidBlockWithAMistakeShowsItsSourceAndWhere() {
            const source = "flowchart LR\n  Cart[Cart --> Pay";
            const page = openDiagram(source);
            Diagrams.answer(source, "dark", { status: "invalid", kind: "flowchart", reason: "A bracket is opened and not closed.", line: 2 });
            verify(findChild(page.screen, "spaceBlockEditor:" + page.text).visible);
            const status = findChild(page.screen, "mermaidStatus");
            verify(status.visible);
            compare(status.text, "Line 2: A bracket is opened and not closed.");
            verify(!findChild(page.screen, "spaceDiagramSource:" + page.text).visible, "nothing to switch to");
        }

        // A fence the MC keeps as written (indented, or with a space before its
        // language) is a raw block, and still drawn.
        function test_aMermaidFenceKeptAsWrittenIsDrawnToo() {
            Diagrams.reset();
            const spaced = "``` mermaid\nflowchart LR\n  Cart --> Pay\n```";
            const indented = "  ~~~Mermaid\nsequenceDiagram\n  A->>B: hi\n  ~~~";
            const screen = makeScreen({ blocks: [root.block("b1", spaced, { kind: "raw" }), root.block("b2", indented, { kind: "raw" })] });
            screen.openSpace("s1");
            screen.openPage("p1");
            tryVerify(() => findChild(screen, "spaceDiagram:" + indented) !== null);
            verify(findChild(screen, "spaceDiagram:" + spaced) !== null);
            compare(Object.keys(Diagrams.asked).sort(), ["dark\nflowchart LR\n  Cart --> Pay", "dark\nsequenceDiagram\n  A->>B: hi"]);
        }

        // Code in another language, a fence among other text, and a table are
        // no diagram.
        function test_onlyAMermaidCodeBlockOrFenceIsADiagram() {
            Diagrams.reset();
            const blocks = [root.block("b1", "flowchart LR\n  A --> B", { kind: "code", language: "js" }),
                            root.block("b2", "flowchart LR\n  A --> B", { kind: "code" }),
                            root.block("b3", "```js\nflowchart LR\n```", { kind: "raw" }),
                            root.block("b4", "Before\n```mermaid\nflowchart LR\n```", { kind: "raw" }),
                            root.block("b5", "| a |\n| - |\n| 1 |", { kind: "table" })];
            const screen = makeScreen({ blocks: blocks });
            screen.openSpace("s1");
            screen.openPage("p1");
            tryVerify(() => findChild(screen, "spaceBlockText:" + blocks[4].text) !== null);
            compare(Object.keys(Diagrams.asked).length, 0);
        }

        function test_whatWasWrittenOnASlideGoesToTheMcWhenTheEditorLosesFocus() {
            const screen = makeScreen(deckState());
            screen.openSpace("s1");
            screen.openDeck("d1");
            tryVerify(() => findChild(screen, "spaceSlideBody:1") !== null);
            const editor = findChild(screen, "spaceSlideBody:1");
            editor.forceActiveFocus();
            verify(findChild(screen, "spaceDeckDone").visible);
            editor.text = "More to say";
            screen.stepBack();
            const update = dispatched("space.slide.update")[0];
            compare(update.spaceId, "s1");
            compare(update.slideId, "s2");
            compare(update.body, "More to say");
            verify(!("title" in update));
        }
    }
}

import QtQuick
import "js/centreViews.js" as Views

// The view for the route (js/centreViews.js): its thread or draft, home,
// pull requests or usage. Empty for a route kind no view draws. Layouts show
// it through CentreHost or ThreadArea, which add a thread's stage.
Loader {
    id: host

    // The route kind to show; ShellWindow.route.kind by default layouts.
    property string kind: ""
    readonly property string brick: Views.brickFor(kind)
    // The loaded view's corner radius, for layouts that round the centre.
    property real radius: 0
    // Whether the view is under a finger (a tablet), for a view with a `touch`
    // property of its own (FlowsPage's node editor).
    property bool touch: false
    // How much of the view's top line, at its right end, the window's
    // buttons cover, for a view with a `trailingInset` of its own that draws
    // the window's title line (`titleBar`): a Space.
    property real trailingInset: 0
    // Whether the loaded view is a conversation scrolled away from its latest output.
    readonly property bool conversationScrolled: status === Loader.Ready && (item as ThreadView)?.scrolledAway === true
    // Whether the loaded view draws its own header line at its top (a view's
    // `titleBar`), which is then the window's title bar: a layout draws no
    // band of its own above it.
    readonly property bool titleBar: status === Loader.Ready && item?.titleBar === true

    // Keep this switch in sync with `views[].brick` in js/centreViews.js
    // (checked by shell_tree::route_view_matches_centre_views_js).
    active: brick.length > 0
    sourceComponent: {
        switch (brick) {
        case "ThreadView":
            return threadViewComponent;
        case "PullRequestsPage":
            return pullRequestsPageComponent;
        case "HomePage":
            return homePageComponent;
        case "UsagePage":
            return usagePageComponent;
        case "SpaceWorkspace":
            return spaceWorkspaceComponent;
        case "FlowsPage":
            return flowsPageComponent;
        default:
            return null;
        }
    }
    onLoaded: {
        item.radius = Qt.binding(() => host.radius);
        if ("touch" in item)
            item.touch = Qt.binding(() => host.touch);
        if ("trailingInset" in item)
            item.trailingInset = Qt.binding(() => host.trailingInset);
    }

    Component {
        id: threadViewComponent

        ThreadView {}
    }
    Component {
        id: pullRequestsPageComponent

        PullRequestsPage {}
    }
    Component {
        id: homePageComponent

        HomePage {}
    }
    Component {
        id: usagePageComponent

        UsagePage {}
    }
    Component {
        id: spaceWorkspaceComponent

        SpaceWorkspace {}
    }
    Component {
        id: flowsPageComponent

        FlowsPage {}
    }
}

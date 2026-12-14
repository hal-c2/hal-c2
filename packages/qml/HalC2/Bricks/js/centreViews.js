.pragma library

// The route kinds and the brick that draws each one's centre (<brick>.qml in
// this module; must also be listed in RouteView.qml, checked by
// shell_tree::route_view_matches_centre_views_js).
var views = [
    { kind: "thread", brick: "ThreadView" },
    { kind: "draft", brick: "ThreadView" },
    { kind: "pullRequests", brick: "PullRequestsPage" },
    { kind: "home", brick: "HomePage" },
    { kind: "usage", brick: "UsagePage" },
    { kind: "space", brick: "SpaceWorkspace" },
    { kind: "flows", brick: "FlowsPage" },
];

// The brick for a route kind, or "" for one no view draws.
function brickFor(kind) {
    for (var i = 0; i < views.length; ++i) {
        if (views[i].kind === kind)
            return views[i].brick;
    }
    return "";
}

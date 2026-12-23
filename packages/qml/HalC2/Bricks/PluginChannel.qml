pragma Singleton
import QtQuick
import HalC2.Shell

// The one listener to McPlugins for every PluginContext: a topic's value or a
// call's answer goes to the callback that asked for it and nowhere else. Each
// handler of a signal gets the value made anew for it, so a listener per plugin
// part (a row mark per sidebar row, headers, pages) made a large value (the
// code-review plugin's `reviews`) once per part on every publish.
//
// A context takes its callbacks away as it goes. One that Ljós destroys without
// telling it (hal-c2/ljos-ui#1719) cannot, so each callback is kept with the
// context that owns it, and is dropped instead of called once that is gone.
QtObject {
    id: channel

    // `{ owner, run }` by request and by watch; neither is bound to, so they change in place.
    property var answers: ({})
    property var watches: ({})

    function expect(request, owner, done) {
        channel.answers[request] = { owner: owner, run: done };
    }

    function follow(watch, owner, onValue) {
        channel.watches[watch] = { owner: owner, run: onValue };
    }

    function forget(watch) {
        delete channel.watches[watch];
    }

    function drop(request) {
        delete channel.answers[request];
    }

    // A destroyed object still held by script is null or has no properties left.
    function gone(owner) {
        return !owner || owner.pluginId === undefined;
    }

    readonly property Connections link: Connections {
        target: McPlugins

        function onAnswered(request, result, error) {
            const asked = channel.answers[request];
            if (asked === undefined)
                return;
            delete channel.answers[request];
            if (!channel.gone(asked.owner))
                asked.run(result, error.length > 0 ? error : null);
        }

        function onPublished(watch, value) {
            const followed = channel.watches[watch];
            if (followed === undefined)
                return;
            if (channel.gone(followed.owner)) {
                channel.forget(watch);
                McPlugins.unwatch(watch);
                return;
            }
            followed.run(value);
        }
    }
}

// A choice of the look's theme, as daisyUI's theme controller: a Select
// of the named themes (`Look.themes`, or the ones given), headed by one
// for the system's own look. Picking one sets `Look.theme`, so everything
// drawn by this kit restyles at once; a theme set elsewhere shows here.
// A screen reader reads a combo box named by its label.
//
// ThemeSwap is the other form: one button between a light and a dark
// theme.
//
//     ThemeController { label: t`Theme`; themes: ["light", "dark", "cupcake"] }
//     ThemeController { themes: ["light", "dark"]; names: [t`Day`, t`Night`]; size: "sm" }
//
// It is a Select: what a Select takes (`size`, `color`, `ghost`, `box`)
// a using file sets here too; `names` says what each theme is called.
import Ljos.Ui
import Ljos.Core
import Ljos.Design

Select {
    id: control

    // The themes to offer, by name; all of them unless given.
    property list<string> themes: Look.themes
    // The first entry: no named theme, the system's own look.
    property string systemText: t`System`
    // What each theme is called, in the order of `themes`; a theme with
    // no name here shows its own, with a capital.
    property list<string> names: []

    label: t`Theme`
    // Shown with a capital, as daisyUI's own list does; set stays the name.
    model: [systemText].concat(themes.map((n: string, i: int): string => names[i] ?? n.charAt(0).toUpperCase() + n.slice(1)))
    currentIndex: themes.indexOf(Look.theme) + 1

    function sync(): void {
        control.currentIndex = control.themes.indexOf(Look.theme) + 1
    }

    onActivated: (index: int) => {
        Look.theme = index > 0 ? (control.themes[index - 1] ?? "") : ""
    }

    Connections {
        target: Look
        function onThemeChanged(): void { control.sync() }
    }
}

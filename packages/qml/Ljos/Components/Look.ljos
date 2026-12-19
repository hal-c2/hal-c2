// The colours and measures every component draws with: daisyUI's semantic
// names (base, primary, secondary, accent, neutral, info, success,
// warning, error, each with the `…Content` colour read on it).
//
// With `theme` empty the look is Ljós's own: Ljos.Design's colours, light
// or dark as the system is, restyled by a theme.json. Naming one of the
// themes of themes.ts (daisyUI's 35) draws everything in it instead. The
// look also sets the seeds of Ljos.Controls' Theme, so a plain control of
// Ljos.Controls placed beside these components matches them.
pragma Singleton
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import "themes.ts" as Themes

Object {
    id: look

    // A name from `Themes.names`, or empty for Ljós's own look.
    property string theme: ""
    readonly property list<string> themes: Themes.names

    readonly property bool named: Themes.find(theme) !== undefined
    readonly property Themes.Theme picked: Themes.pick(theme)
    readonly property bool dark: named ? picked.dark : Colors.dark

    property color base100: named ? picked.base100 : Colors.canvas
    property color base200: named ? picked.base200 : Colors.surface
    property color base300: named ? picked.base300 : Colors.border
    property color baseContent: named ? picked.baseContent : Colors.text
    property color primary: named ? picked.primary : Colors.accent
    property color primaryContent: named ? picked.primaryContent : Colors.textOnAccent
    property color secondary: named ? picked.secondary : Colors.surfaceSelected
    property color secondaryContent: named ? picked.secondaryContent : Colors.text
    property color accent: named ? picked.accent : Colors.surfaceHover
    property color accentContent: named ? picked.accentContent : Colors.text
    property color neutral: named ? picked.neutral : Colors.text
    property color neutralContent: named ? picked.neutralContent : Colors.canvas
    property color info: named ? picked.info : Colors.info
    property color infoContent: named ? picked.infoContent : Colors.textOnInfo
    property color success: named ? picked.success : Colors.success
    property color successContent: named ? picked.successContent : Colors.textOnSuccess
    property color warning: named ? picked.warning : Colors.warning
    property color warningContent: named ? picked.warningContent : Colors.textOnWarning
    property color error: named ? picked.error : Colors.danger
    property color errorContent: named ? picked.errorContent : Colors.textOnDanger

    // Text that says less than the rest, still legible on every base.
    property color muted: reach(mix(base100, baseContent, 0.6), baseContent, [base100, base200], 4.5)
    property color focusRing: named ? reach(primary, baseContent, [base100, base200], 3) : Colors.focusRing
    property color scrim: rgba(0, 0, 0, dark ? 0.6 : 0.4)

    // Corners: of a check box or a badge, of a field or a button, of a
    // card or a dialog.
    property real radiusSelector: named ? picked.radiusSelector : 4
    property real radiusField: named ? picked.radiusField : 8
    property real radiusBox: named ? picked.radiusBox : 12
    property real border: named ? picked.border : 1
    // daisyUI's depth: 1 draws a little shadow under raised parts.
    property real depth: named ? picked.depth : 1

    // The colour of that name, and the colour read on it.
    function fill(name: string): color {
        return name === "neutral" ? neutral
            : name === "primary" ? primary
            : name === "secondary" ? secondary
            : name === "accent" ? accent
            : name === "info" ? info
            : name === "success" ? success
            : name === "warning" ? warning
            : name === "error" ? error
            : base200
    }
    function content(name: string): color {
        return name === "neutral" ? neutralContent
            : name === "primary" ? primaryContent
            : name === "secondary" ? secondaryContent
            : name === "accent" ? accentContent
            : name === "info" ? infoContent
            : name === "success" ? successContent
            : name === "warning" ? warningContent
            : name === "error" ? errorContent
            : baseContent
    }

    // The colour of that name as text or a line on the base: itself where
    // it is legible there (4.5:1 for text, 3:1 for a line), else moved
    // toward the base's text until it is.
    function ink(name: string, ratio: real): color {
        if (name === "base")
            return baseContent
        return reach(fill(name), baseContent, [base100, base200], ratio)
    }

    // A soft fill: the colour faintly over the base, as daisyUI's `soft`.
    function soft(name: string): color {
        return name === "base" ? base200 : mix(base100, fill(name), 0.12)
    }

    // `fill` moved `t` of the way away from `on`: toward black under a
    // light ink, toward white under a dark one, so a hovered or pressed
    // fill only gains contrast with what is read on it.
    function shade(fill: color, on: color, t: real): color {
        const away = luminance(on) > luminance(fill) ? rgba(0, 0, 0, 1) : rgba(1, 1, 1, 1)
        return mix(fill, away, t)
    }

    // `a` moved `t` of the way to `b`, rounded to 8 bits a channel.
    function mix(a: color, b: color, t: real): color {
        return rgba(channel(a.r, b.r, t), channel(a.g, b.g, t), channel(a.b, b.b, t), 1)
    }
    function channel(x: real, y: real, t: real): real {
        return Math.max(0, Math.min(255, Math.round((x + (y - x) * t) * 255))) / 255
    }

    // WCAG 2.2's relative luminance and contrast ratio.
    function luminance(c: color): real {
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }
    function linear(x: real): real {
        return x <= 0.04045 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4)
    }
    function contrast(a: color, b: color): real {
        const la = luminance(a)
        const lb = luminance(b)
        return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)
    }

    // The first colour from `from` toward `to`, in 40 steps, with `ratio`
    // against every colour of `against`; `to` when none has it.
    function reach(from: color, to: color, against: list<color>, ratio: real): color {
        for (let i = 0; i <= 40; i++) {
            const c = mix(from, to, i / 40)
            let least = Infinity
            for (const g of against)
                least = Math.min(least, contrast(c, g))
            if (least >= ratio)
                return c
        }
        return to
    }

    // The controls of Ljos.Controls take the look's ground, text and
    // accent, from which they derive the rest of their roles.
    property Binding canvasSeed: Binding { target: Theme; property: "canvas"; value: look.base100 }
    property Binding textSeed: Binding { target: Theme; property: "text"; value: look.baseContent }
    property Binding accentSeed: Binding { target: Theme; property: "accent"; value: look.primary }
    property Binding radiusSeed: Binding { target: Theme; property: "radius"; value: look.radiusField }
}

// One button between a light theme and a dark one, as daisyUI's theme
// controller in a swap: a sun while the light one shows, a moon while the
// dark one does. With no named theme it shows the system's own light or
// dark, and a press names the other. A screen reader reads a button that
// is checked while the dark theme shows.
//
// It turns as it swaps; with reduced motion the marks only cross-fade.
//
//     ThemeSwap { text: t`Dark theme` }
import Ljos.Ui
import Ljos.Core
import Ljos.Design

Swap {
    id: swap

    property string lightTheme: "light"
    property string darkTheme: "dark"

    text: t`Dark theme`
    iconOff: "sun"
    iconOn: "moon"
    checked: Look.dark

    onToggled: Look.theme = checked ? swap.darkTheme : swap.lightTheme

    Connections {
        target: Look
        function onDarkChanged(): void { swap.checked = Look.dark }
    }
}

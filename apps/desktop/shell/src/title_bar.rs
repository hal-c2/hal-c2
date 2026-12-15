//! What the shell's window shows of AppKit's title bar, by its flags:
//! decided here, on every platform, and applied by `macos_window`.

/// The title bar a window gets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fit {
    /// The window becomes titled with its content under the bar: a
    /// frameless window, borderless to winit (see `macos_window`).
    pub titled_under: bool,
    /// Whether the bar is clear; `None` leaves it as the host made it (Qt's
    /// `NoTitleBarBackgroundHint`).
    pub transparent: Option<bool>,
    pub title_hidden: bool,
    pub buttons_hidden: bool,
    pub movable: bool,
    /// The bar is a unified toolbar's height (an empty `NSToolbar`), so the
    /// system centres its buttons in the shell's toolbar band instead of
    /// leaving them on a bare title bar's line above it. Only for a root
    /// that asks (`ShellWindow.unifiedToolbar`) and has content under it.
    pub unified_toolbar: bool,
}

/// A frameless window's bar is clear, empty and under the content. A framed
/// window whose content reaches under its bar (Qt's
/// `ExpandedClientAreaHint`) keeps its buttons but not its title: the shell
/// draws its own chrome there, beside the buttons, and AppKit's title would
/// lie under it; it is a unified toolbar's height when the root asks
/// (`toolbar`). A framed window otherwise has the system's own bar.
pub fn fit(titled: bool, content_under_bar: bool, toolbar: bool) -> Fit {
    if !titled {
        return Fit {
            titled_under: true,
            transparent: Some(true),
            title_hidden: true,
            buttons_hidden: true,
            movable: false,
            unified_toolbar: false,
        };
    }
    Fit {
        titled_under: false,
        transparent: (!content_under_bar).then_some(false),
        title_hidden: content_under_bar,
        buttons_hidden: false,
        movable: true,
        unified_toolbar: content_under_bar && toolbar,
    }
}

/// How much of the window's leading edge its buttons take, for the shell's
/// own chrome to start after (`ShellWindow.windowControlsWidth`): the zoom
/// button's trailing edge in window points, or nothing when the buttons are
/// hidden, not there, or on the system's own bar above the content (a
/// framed window, whose title then shows).
pub fn controls_width(fit: Fit, zoom_trailing_edge: Option<f64>) -> f64 {
    if fit.buttons_hidden || !fit.title_hidden {
        return 0.0;
    }
    zoom_trailing_edge
        .filter(|edge| edge.is_finite() && *edge > 0.0)
        .map_or(0.0, f64::ceil)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn content_under_the_bar_never_has_the_system_title_over_it() {
        for titled in [false, true] {
            for under in [false, true] {
                let fit = fit(titled, under, true);
                let under_bar = fit.titled_under || under;
                assert_eq!(
                    fit.title_hidden, under_bar,
                    "titled {titled}, under {under}"
                );
            }
        }
    }

    #[test]
    fn an_expanded_framed_window_keeps_its_buttons_and_its_bar() {
        assert_eq!(
            fit(true, true, true),
            Fit {
                titled_under: false,
                transparent: None,
                title_hidden: true,
                buttons_hidden: false,
                movable: true,
                unified_toolbar: true,
            }
        );
    }

    #[test]
    fn a_framed_window_has_the_system_bar_back() {
        assert_eq!(
            fit(true, false, true),
            Fit {
                titled_under: false,
                transparent: Some(false),
                title_hidden: false,
                buttons_hidden: false,
                movable: true,
                unified_toolbar: false,
            }
        );
    }

    #[test]
    fn a_frameless_window_has_a_clear_empty_bar_under_its_content() {
        assert_eq!(
            fit(false, false, true),
            Fit {
                titled_under: true,
                transparent: Some(true),
                title_hidden: true,
                buttons_hidden: true,
                movable: false,
                unified_toolbar: false,
            }
        );
    }

    #[test]
    fn only_a_root_that_asks_gets_the_toolbar() {
        assert!(fit(true, true, true).unified_toolbar);
        assert!(!fit(true, true, false).unified_toolbar);
        assert!(!fit(true, false, true).unified_toolbar);
        assert!(!fit(false, false, true).unified_toolbar);
    }

    #[test]
    fn only_shown_buttons_take_the_leading_edge() {
        let expanded = fit(true, true, true);
        assert_eq!(controls_width(expanded, Some(77.4)), 78.0);
        assert_eq!(controls_width(expanded, None), 0.0);
        assert_eq!(controls_width(expanded, Some(f64::NAN)), 0.0);
        assert_eq!(controls_width(fit(false, false, true), Some(78.0)), 0.0);
        // On the system's own bar, above the content: nothing to clear.
        assert_eq!(controls_width(fit(true, false, true), Some(78.0)), 0.0);
    }
}

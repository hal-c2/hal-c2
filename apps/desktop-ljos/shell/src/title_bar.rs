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
}

/// A frameless window's bar is clear, empty and under the content. A framed
/// window whose content reaches under its bar (Qt's
/// `ExpandedClientAreaHint`) keeps its buttons but not its title: the shell
/// draws its own chrome there, beside the buttons, and AppKit's title would
/// lie under it. A framed window otherwise has the system's own bar.
pub fn fit(titled: bool, content_under_bar: bool) -> Fit {
    if !titled {
        return Fit {
            titled_under: true,
            transparent: Some(true),
            title_hidden: true,
            buttons_hidden: true,
            movable: false,
        };
    }
    Fit {
        titled_under: false,
        transparent: (!content_under_bar).then_some(false),
        title_hidden: content_under_bar,
        buttons_hidden: false,
        movable: true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn content_under_the_bar_never_has_the_system_title_over_it() {
        for titled in [false, true] {
            for under in [false, true] {
                let fit = fit(titled, under);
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
            fit(true, true),
            Fit {
                titled_under: false,
                transparent: None,
                title_hidden: true,
                buttons_hidden: false,
                movable: true,
            }
        );
    }

    #[test]
    fn a_framed_window_has_the_system_bar_back() {
        assert_eq!(
            fit(true, false),
            Fit {
                titled_under: false,
                transparent: Some(false),
                title_hidden: false,
                buttons_hidden: false,
                movable: true,
            }
        );
    }

    #[test]
    fn a_frameless_window_has_a_clear_empty_bar_under_its_content() {
        assert_eq!(
            fit(false, false),
            Fit {
                titled_under: true,
                transparent: Some(true),
                title_hidden: true,
                buttons_hidden: true,
                movable: false,
            }
        );
    }
}

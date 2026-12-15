//! What the shell's window needs from AppKit that Ljós does not give it yet:
//! a frameless window its user can resize from its edge.
//!
//! A frameless window is borderless to winit, and AppKit takes a borderless
//! window's resize drag only from just inside its edge, where a titled
//! window's starts on the edge or just past it (TODO(ljos#140)). So the
//! shell's frameless window is a titled one here, as Electron's and Tauri's
//! are: its title bar clear, without its title or buttons, under the
//! content, and not a handle of its own, so that a drag over the shell's
//! header is the header's. The shell moves the window from its own handles
//! (`startSystemMove`), which AppKit allows an unmovable window.
//!
//! A framed window whose content reaches under its bar keeps its buttons
//! but not its title, which would lie under the shell's own chrome. A root
//! that asks (`unifiedToolbar`) gets an empty unified toolbar, so AppKit
//! centres the buttons in its toolbar band, and the root is told how wide
//! they are (`windowControlsWidth`), which Ljós does not report
//! (TODO(ljos-ui#1287)).

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use ljos::prelude::{Engine, ObjectId, Platform, Value};
use ljos::window::NativeWindow;
use ljos::window::raw_window_handle::RawWindowHandle;
use objc2::MainThreadMarker;
use objc2::rc::{Retained, Weak};
use objc2_app_kit::{
    NSToolbar, NSView, NSWindow, NSWindowButton, NSWindowStyleMask, NSWindowTitleVisibility,
    NSWindowToolbarStyle,
};

/// The shell's window as AppKit has it, and the window whose flags are
/// followed.
#[derive(Default)]
struct Shown {
    window: RefCell<Weak<NSWindow>>,
    followed: Cell<Option<ObjectId>>,
    /// The width the window's buttons take, as last fitted.
    controls_width: Cell<f64>,
    /// The refit waiting for the pass that applies new flags.
    refit: crate::schedule::Held,
}

/// Hears of each window the host opens: the shell's own, which belongs to
/// no other window, takes a title bar that fits it. Once, before the root
/// is made.
pub fn install(engine: &Engine) {
    Platform::of(engine).on_native_window(|engine, window, native| {
        let Some(window) = window else {
            return;
        };
        let owned = engine
            .read_by_name(window, "transientParent")
            .as_object()
            .is_some();
        if owned {
            return;
        }
        let shown = engine.extension::<Shown>();
        let Some(ns_window) = ns_window(native) else {
            return;
        };
        shown
            .controls_width
            .set(fit_title_bar(&ns_window, wants_toolbar(engine, window)));
        *shown.window.borrow_mut() = Weak::from_retained(&ns_window);
        tell_controls_width(engine, window);
        follow_flags(engine, window, refit);
    });
}

/// The next generation of the shell (`crate::runtime`) takes the platform
/// window `old` had, which the host does not open again: its flags are the
/// ones followed from now on.
pub fn root_replaced(engine: &Engine, old: ObjectId, new: ObjectId) {
    if engine.extension::<Shown>().followed.get() == Some(old) {
        follow_flags(engine, new, refit);
        tell_controls_width(engine, new);
    }
}

fn refit(engine: &Engine) {
    let shown = engine.extension::<Shown>();
    let Some(window) = shown.window.borrow().load() else {
        return;
    };
    let followed = shown.followed.get();
    let toolbar = followed.is_some_and(|root| wants_toolbar(engine, root));
    shown.controls_width.set(fit_title_bar(&window, toolbar));
    if let Some(followed) = followed {
        tell_controls_width(engine, followed);
    }
}

/// Whether the root asks for a toolbar-height bar
/// (`ShellWindow.unifiedToolbar`).
fn wants_toolbar(engine: &Engine, window: ObjectId) -> bool {
    engine.read_by_name(window, "unifiedToolbar").to_boolean()
}

/// Tells the shell's window (`ShellWindow.windowControlsWidth`) how wide
/// the system's buttons are; a root without the property ignores it.
fn tell_controls_width(engine: &Engine, window: ObjectId) {
    let width = engine.extension::<Shown>().controls_width.get();
    let _ = engine.write_by_name(window, "windowControlsWidth", Value::Real(width));
}

/// Calls `refit` once the host has told the platform of the window's new
/// flags (the theme's `frameless` changed), or the root asks for a toolbar
/// or no longer does (`unifiedToolbar`): a call due now comes after the
/// pass that applies new flags. Once per window; changes that come again
/// before it refit once.
fn follow_flags(engine: &Engine, window: ObjectId, refit: impl Fn(&Engine) + 'static) {
    let shown = engine.extension::<Shown>();
    if shown.followed.replace(Some(window)) == Some(window) {
        return;
    }
    let refit: Rc<dyn Fn(&Engine)> = Rc::new(refit);
    // A root without `unifiedToolbar` has no signal for it: only its flags
    // are followed.
    for signal in ["flagsChanged", "unifiedToolbarChanged"] {
        let refit = refit.clone();
        let _ = engine.connect_by_name(window, signal, move |engine, _| {
            let refit = refit.clone();
            let call = crate::schedule::after(
                engine,
                "title bar refit",
                None,
                Duration::ZERO,
                move |engine| refit(engine),
            );
            engine.extension::<Shown>().refit.hold(engine, call);
        });
    }
}

fn ns_window(native: &dyn NativeWindow) -> Option<Retained<NSWindow>> {
    let RawWindowHandle::AppKit(handle) = native.window_handle().ok()?.as_raw() else {
        return None;
    };
    // SAFETY: an AppKit handle's view is an NSView, alive while the host
    // hands the window over, on the main thread.
    let view: &NSView = unsafe { handle.ns_view.cast().as_ref() };
    view.window()
}

/// Fits the window's title bar to its flags (`crate::title_bar::fit`). A
/// window whose content reaches under its bar keeps its buttons but loses
/// its title, which Ljós leaves showing and the shell's own chrome would
/// cover (TODO(ljos#1285)). Returns the width the window's buttons take.
fn fit_title_bar(window: &NSWindow, toolbar: bool) -> f64 {
    let mask = window.styleMask();
    let fit = crate::title_bar::fit(
        mask.contains(NSWindowStyleMask::Titled),
        mask.contains(NSWindowStyleMask::FullSizeContentView),
        toolbar,
    );
    if fit.titled_under {
        window.setStyleMask(
            mask | NSWindowStyleMask::Titled | NSWindowStyleMask::FullSizeContentView,
        );
    }
    if let Some(transparent) = fit.transparent {
        window.setTitlebarAppearsTransparent(transparent);
    }
    window.setTitleVisibility(if fit.title_hidden {
        NSWindowTitleVisibility::Hidden
    } else {
        NSWindowTitleVisibility::Visible
    });
    for button in [
        NSWindowButton::CloseButton,
        NSWindowButton::MiniaturizeButton,
        NSWindowButton::ZoomButton,
    ] {
        if let Some(button) = window.standardWindowButton(button) {
            button.setHidden(fit.buttons_hidden);
        }
    }
    fit_toolbar(window, fit.unified_toolbar);
    window.setMovable(fit.movable);
    // A new style mask takes the keyboard from the content (as winit's own
    // style changes say).
    if let Some(content) = window.contentView() {
        window.makeFirstResponder(Some(&content));
    }
    crate::title_bar::controls_width(fit, zoom_trailing_edge(window))
}

/// Gives the window an empty unified toolbar, or takes it away: the
/// toolbar holds no items, it only makes the bar a toolbar's height with
/// the buttons centred in it.
fn fit_toolbar(window: &NSWindow, unified: bool) {
    if !unified {
        if window.toolbar().is_some() {
            window.setToolbar(None);
        }
        return;
    }
    if window.toolbar().is_none() {
        let Some(mtm) = MainThreadMarker::new() else {
            return;
        };
        window.setToolbar(Some(&NSToolbar::new(mtm)));
    }
    window.setToolbarStyle(NSWindowToolbarStyle::Unified);
}

/// The zoom button's trailing edge in window points, after the bar has
/// laid its buttons out for the current toolbar.
fn zoom_trailing_edge(window: &NSWindow) -> Option<f64> {
    let zoom = window.standardWindowButton(NSWindowButton::ZoomButton)?;
    // SAFETY: the button's superview is AppKit's title bar view, alive
    // with the window, on the main thread.
    if let Some(bar) = unsafe { zoom.superview() } {
        bar.layoutSubtreeIfNeeded();
    }
    let frame = zoom.convertRect_toView(zoom.bounds(), None);
    Some(frame.origin.x + frame.size.width)
}

#[cfg(test)]
mod tests {
    use std::rc::Rc;

    use ljos::testing::TestWindow;

    use super::*;

    #[test]
    fn the_title_bar_is_fitted_again_after_the_window_takes_new_flags() {
        let engine = ljos::engine();
        let mut clock = TestWindow::new(&engine, 100.0, 100.0);
        let window = engine
            .create_by_name("QtQuick", "Window", None)
            .expect("a window");
        let fits = Rc::new(Cell::new(0));
        let counted = Rc::clone(&fits);
        follow_flags(&engine, window, move |_| counted.set(counted.get() + 1));
        // Opened again in its own place: still once.
        let again = Rc::clone(&fits);
        follow_flags(&engine, window, move |_| again.set(again.get() + 10));
        clock.advance(1).unwrap();
        assert_eq!(fits.get(), 0, "nothing changed");
        // Frameless (Qt.Window | Qt.FramelessWindowHint), then framed.
        let _ = engine.write_by_name(window, "flags", Value::Int(0x0801));
        assert_eq!(fits.get(), 0, "not before the host has applied them");
        clock.advance(1).unwrap();
        assert_eq!(fits.get(), 1);
        let _ = engine.write_by_name(window, "flags", Value::Int(0x0001));
        clock.advance(1).unwrap();
        assert_eq!(fits.get(), 2);
        // A reload's next generation takes the platform window: its flags
        // are the ones followed.
        let next = engine
            .create_by_name("QtQuick", "Window", None)
            .expect("a window");
        root_replaced(&engine, window, next);
        engine.destroy(window);
        let _ = engine.write_by_name(next, "flags", Value::Int(0x0801));
        clock.advance(1).unwrap();
        assert_eq!(fits.get(), 3);
    }
}

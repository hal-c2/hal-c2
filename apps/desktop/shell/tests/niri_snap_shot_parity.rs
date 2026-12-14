//! Niri's capture on a socket that is not there, the port of mobile-qt's
//! tst_NiriSnapShotRegression.cpp: a stale $NIRI_SOCKET fails the capture
//! once, and the capture is over, so another may start. (The Qt bug was a
//! failure ended inside the socket's own signal; the Rust capture runs on a
//! thread of its own and hands its answer to `arrive`, so what stays worth
//! checking is that each capture ends with exactly one failure.)

#![cfg(all(unix, not(target_os = "macos")))]

use std::sync::mpsc::{Receiver, channel};
use std::time::Duration;

use hal_c2_shell::snap_shot::niri::Niri;
use hal_c2_shell::snap_shot::{self, Backend, Event, Platform};

/// The capture's one answer: it comes from a thread of its own, which wakes
/// the backend's owner when it has posted (the wait only bounds a hang).
fn failures(backend: &mut Niri, woken: &Receiver<()>) -> Vec<String> {
    woken
        .recv_timeout(Duration::from_secs(60))
        .expect("the capture never ended");
    backend
        .arrive()
        .into_iter()
        .map(|event| match event {
            Event::Failed(message) => message,
            other => panic!("only a failure ends this capture, got {other:?}"),
        })
        .collect()
}

#[test]
fn a_missing_socket_fails_the_capture_and_another_may_start() {
    let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    // The capture prepares its folder under XDG_RUNTIME_DIR, read on the
    // capture's own thread from the process environment: a folder of this
    // test's own, so each attempt gets as far as the socket.
    // SAFETY: this binary's one test sets it before any thread starts.
    unsafe { std::env::set_var("XDG_RUNTIME_DIR", home.path()) };
    // The one way to set the backends' wake is `system`; on a stand-in
    // environment with no desktop it makes nothing else.
    let (wake, woken) = channel();
    snap_shot::set_environment(Some(Default::default()));
    drop(snap_shot::system(None, move || {
        let _ = wake.send(());
    }));
    snap_shot::set_environment(None);
    let platform = Platform {
        portal: false,
        desktop: "niri".into(),
        message: String::new(),
        sandboxed: false,
    };
    let mut backend = Niri::new(&platform, home.path().join("missing-niri.sock"));
    assert!(backend.capture().is_empty());
    assert_eq!(failures(&mut backend, &woken), ["Could not reach Niri."]);
    // The capture is over: another may start.
    assert!(backend.capture().is_empty());
    assert_eq!(failures(&mut backend, &woken), ["Could not reach Niri."]);
}

//! Niri's capture on a socket that is not there, the port of mobile-qt's
//! tst_NiriSnapShotRegression.cpp: a stale $NIRI_SOCKET fails the capture
//! once, and the capture is over, so another may start. (The Qt bug was a
//! failure ended inside the socket's own signal; the Rust capture runs on a
//! thread of its own and hands its answer to `arrive`, so what stays worth
//! checking is that each capture ends with exactly one failure.)

#![cfg(all(unix, not(target_os = "macos")))]

use std::path::PathBuf;

use hal_c2_shell::snap_shot::niri::Niri;
use hal_c2_shell::snap_shot::{Backend, Event, Platform};

fn failures(backend: &mut Niri) -> Vec<String> {
    // The capture answers from its own thread: look until it has.
    for _ in 0..2_000_000 {
        let events = backend.arrive();
        if !events.is_empty() {
            return events
                .into_iter()
                .map(|event| match event {
                    Event::Failed(message) => message,
                    other => panic!("only a failure ends this capture, got {other:?}"),
                })
                .collect();
        }
        std::thread::yield_now();
    }
    panic!("the capture never ended");
}

#[test]
fn a_missing_socket_fails_the_capture_and_another_may_start() {
    let platform = Platform {
        portal: false,
        desktop: "niri".into(),
        message: String::new(),
        sandboxed: false,
    };
    let mut backend = Niri::new(&platform, PathBuf::from("/nonexistent/hal-c2-niri.sock"));
    assert!(backend.capture().is_empty());
    assert_eq!(failures(&mut backend).len(), 1);
    // The capture is over: another may start.
    assert!(backend.capture().is_empty());
    assert_eq!(failures(&mut backend).len(), 1);
}

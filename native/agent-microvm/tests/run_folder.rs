//! What a launch leaves of its folder and of the request in it, whose environment is
//! the agent's. The launcher is the real one; no guest boots.

use std::fs::{self, File};
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};

const SECRET: &str = "hunter2-token";
const HELPER: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/support/helper.sh");

struct Launch {
    root: PathBuf,
    folder: PathBuf,
}

impl Launch {
    fn new(test: &str) -> Self {
        let root = std::env::temp_dir().join(format!("microvm-{}-{test}", std::process::id()));
        let folder = root.join("0123456789abcdef");
        fs::create_dir_all(&folder).unwrap();
        Self { root, folder }
    }

    fn request(&self) -> PathBuf {
        self.folder.join("request.json")
    }

    fn write(&self, virtiofsd: &str, change: impl FnOnce(&mut serde_json::Value)) {
        let mut request = serde_json::json!({
            "version": 1, "run_dir": self.folder, "vmm": "/nowhere", "virtiofsd": virtiofsd,
            "kernel": "/nowhere", "rootfs": "/nowhere", "argv": ["agent"],
            "env": {"TOKEN": SECRET}, "cwd": "/", "uid": 1000, "gid": 1000,
            "mounts": [{"host": "/", "guest": "/", "mode": "ro", "kind": "directory"}],
            "proxy_socket": "/nowhere", "proxy_port": 1, "mc_port": 2
        });
        change(&mut request);
        fs::write(self.request(), request.to_string()).unwrap();
    }

    fn start(&self, request: &Path) -> Child {
        Command::new(env!("CARGO_BIN_EXE_hal-c2-agent-microvm"))
            .arg(request)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap()
    }

    fn refused(&self, request: &Path) -> String {
        let Output { status, stderr, .. } = self.start(request).wait_with_output().unwrap();
        let stderr = String::from_utf8(stderr).unwrap();
        assert_eq!(status.code(), Some(125), "{stderr}");
        assert!(!stderr.contains(SECRET));
        stderr
    }

    fn lock(&self) -> bool {
        let folder = File::open(&self.folder).unwrap();
        unsafe { libc::flock(folder.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) == 0 }
    }
}

impl Drop for Launch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[test]
fn a_running_launch_holds_its_folder_and_has_removed_the_request() {
    let launch = Launch::new("running");
    let started = launch.root.join("started");
    assert!(
        Command::new("mkfifo")
            .arg(&started)
            .status()
            .unwrap()
            .success()
    );
    launch.write(HELPER, |_| {});
    assert!(launch.lock());

    let mut launcher = launch.start(&launch.request());
    // Opens once the helper does.
    assert_eq!(fs::read_to_string(&started).unwrap(), "started\n");
    assert!(!launch.request().exists());
    assert!(launch.folder.join("fs0.log").exists());
    assert!(!launch.lock());

    // A second launcher neither shares the folder nor takes it away.
    launch.refused(&launch.request());
    assert!(launch.folder.join("fs0.log").exists());

    // SIGKILL. The folder stays, for the MC to remove by its free lock.
    launcher.kill().unwrap();
    launcher.wait().unwrap();
    assert!(launch.folder.exists());
    assert!(launch.lock());
}

#[test]
fn a_launch_that_fails_leaves_nothing() {
    let launch = Launch::new("fails");
    launch.write("/nowhere", |_| {});
    launch.refused(&launch.request());
    assert!(!launch.folder.exists());
}

#[test]
fn a_refused_request_leaves_nothing() {
    type Change = fn(&mut serde_json::Value);
    let changes: [(&str, Change, &str); 4] = [
        ("version", |r| r["version"] = 2.into(), "version"),
        // What serde says of it quotes the value.
        ("type", |r| r["mc_port"] = SECRET.into(), "cannot be read"),
        ("env", |r| r["env"] = SECRET.into(), "cannot be read"),
        ("folder", |r| r["run_dir"] = "/nowhere".into(), "another"),
    ];
    for (name, change, why) in changes {
        let launch = Launch::new(name);
        launch.write("/nowhere", change);
        let stderr = launch.refused(&launch.request());
        assert!(stderr.contains(why), "{stderr}");
        assert!(!launch.folder.exists());
    }
}

#[test]
fn a_request_outside_a_run_folder_is_refused_and_left() {
    let launch = Launch::new("outside");
    launch.write("/nowhere", |_| {});
    let linked = launch.root.join("fedcba9876543210");
    std::os::unix::fs::symlink(&launch.folder, &linked).unwrap();
    let other = launch.root.join("request.json");
    fs::copy(launch.request(), &other).unwrap();

    launch.refused(&linked.join("request.json"));
    launch.refused(&other);
    assert!(launch.request().exists());
    assert!(other.exists());
}

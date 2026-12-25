//! Runs one provider process in a sealed Cloud Hypervisor guest.
//!
//! The MC writes a mode-0600 JSON request and makes this program the provider's
//! argv, so ordinary and durable `HalC2.Subprocess` launches need no adapter
//! changes. This process owns every VMM and virtiofsd child it spawns. The
//! control connection and both directions of the provider's stdio are framed
//! over virtio-vsock; egress and the MC's MCP endpoint use guest-initiated
//! vsock connections. The VM has no network device.
//!
//! The request holds the agent's whole environment and lies in a private folder
//! made for this launch. It is removed as soon as it is read, and the folder when
//! the launch ends. A launcher that is killed leaves the folder to the MC
//! (`HalC2.AgentSandbox.MicroVM.RunDirs`), which tells by the lock held here
//! whether it still runs.

use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Error, ErrorKind, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use serde::Deserialize;

const CONTROL_PORT: u32 = 1024;
const EGRESS_PORT: u32 = 1025;
const MC_PORT: u32 = 1026;
const BOOT_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_FRAME: usize = 8 * 1024 * 1024;
const STDIN: u8 = 1;
const STDIN_EOF: u8 = 2;
const STDOUT: u8 = 1;
const STDERR: u8 = 2;
const EXIT: u8 = 3;

#[derive(Deserialize)]
struct Request {
    version: u32,
    run_dir: PathBuf,
    vmm: PathBuf,
    virtiofsd: PathBuf,
    kernel: PathBuf,
    rootfs: PathBuf,
    argv: Vec<String>,
    env: HashMap<String, String>,
    cwd: String,
    uid: u32,
    gid: u32,
    mounts: Vec<Mount>,
    proxy_socket: PathBuf,
    proxy_port: u16,
    mc_port: u16,
}

#[derive(Deserialize)]
struct Mount {
    host: PathBuf,
    guest: String,
    mode: String,
    kind: String,
    share: Option<PathBuf>,
    source: Option<String>,
}

impl Mount {
    fn shared_dir(&self) -> &Path {
        if let Some(share) = &self.share {
            share
        } else if self.kind == "file" {
            self.host.parent().unwrap_or(Path::new("/"))
        } else {
            &self.host
        }
    }
}

struct Filesystems {
    arguments: Vec<String>,
    tags: Vec<String>,
}

impl Request {
    fn validate(&self) -> io::Result<()> {
        if self.version != 1 {
            return invalid("unsupported launch request version");
        }
        if self.argv.is_empty() || self.argv.iter().any(|arg| arg.contains('\0')) {
            return invalid("the provider argv is empty or contains NUL");
        }
        if self.mounts.is_empty() || self.mounts.len() > 128 {
            return invalid("a microVM needs between 1 and 128 mounts");
        }
        for mount in &self.mounts {
            if !mount.host.is_absolute()
                || !mount.guest.starts_with('/')
                || mount.guest.contains('\0')
                || !matches!(mount.mode.as_str(), "ro" | "rw" | "rw-no-delete")
                || !matches!(mount.kind.as_str(), "directory" | "file")
                || mount
                    .share
                    .as_ref()
                    .is_some_and(|share| !share.is_absolute())
                || mount.source.as_ref().is_some_and(|source| {
                    source.is_empty()
                        || source.starts_with('/')
                        || source.split('/').any(|part| part == "..")
                })
            {
                return invalid("an invalid mount is in the launch request");
            }
        }
        if self.proxy_port == 0 || self.mc_port == 0 {
            return invalid("the proxy and MC ports must be nonzero");
        }
        Ok(())
    }
}

struct Children {
    children: Vec<Child>,
}

impl Children {
    fn new() -> Self {
        Self { children: vec![] }
    }

    fn spawn(&mut self, command: &mut Command) -> io::Result<()> {
        // A launcher killed by its subprocess owner must not leave a VMM or a
        // filesystem daemon behind. Durable launchers stay alive with their shim.
        unsafe {
            command.pre_exec(|| {
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL) == 0 {
                    Ok(())
                } else {
                    Err(Error::last_os_error())
                }
            });
        }
        self.children.push(command.spawn()?);
        Ok(())
    }

    fn any_ended(&mut self) -> io::Result<bool> {
        for child in &mut self.children {
            if child.try_wait()?.is_some() {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

impl Drop for Children {
    fn drop(&mut self) {
        for child in &mut self.children {
            let _ = child.kill();
        }
        for child in &mut self.children {
            let _ = child.wait();
        }
    }
}

/// The folder of this launch, locked while this process lives and removed with it.
struct RuntimeDir {
    path: PathBuf,
    // Closed on exec, so no helper keeps it. The system drops it with the launcher.
    _lock: File,
}

impl RuntimeDir {
    /// Takes the folder `request` lies in. One that is not shaped as the MC makes them,
    /// or that another launcher holds, is refused and left as it is.
    fn claim(request: &Path) -> io::Result<Self> {
        let path = request.parent().unwrap_or(Path::new(""));
        let named = path
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| {
                name.len() == 16 && name.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            });
        if !named || request.file_name() != Some("request.json".as_ref()) {
            return invalid("the launch request is not in a run folder");
        }
        let lock = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(path)?;
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Err(Error::last_os_error());
        }
        Ok(Self {
            path: path.to_path_buf(),
            _lock: lock,
        })
    }

    /// Reads the request and removes it, whatever it holds.
    fn take_request(&self) -> io::Result<Request> {
        let path = self.path.join("request.json");
        let bytes = fs::read(&path)?;
        fs::remove_file(&path)?;
        let request = parse(&bytes)?;
        request.validate()?;
        if request.run_dir != self.path {
            return invalid("the launch request names another run folder");
        }
        Ok(request)
    }
}

impl Drop for RuntimeDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// The error says where the request is wrong and never quotes it.
fn parse(bytes: &[u8]) -> io::Result<Request> {
    serde_json::from_slice(bytes).or_else(|error| {
        invalid(&format!(
            "the launch request cannot be read (line {}, column {})",
            error.line(),
            error.column()
        ))
    })
}

fn invalid<T>(message: &str) -> io::Result<T> {
    Err(Error::new(ErrorKind::InvalidData, message))
}

fn log_file(dir: &Path, name: &str) -> io::Result<File> {
    OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(dir.join(name))
}

fn helper_logs(dir: &Path) -> String {
    let mut logs = vec![];
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|ext| ext.to_str()) != Some("log") {
                continue;
            }
            let Ok(bytes) = fs::read(&path) else { continue };
            if bytes.is_empty() {
                continue;
            }
            let start = bytes.len().saturating_sub(3000);
            logs.push(format!(
                "{}: {}",
                path.file_name().unwrap_or_default().to_string_lossy(),
                String::from_utf8_lossy(&bytes[start..]).trim()
            ));
        }
    }
    logs.sort();
    logs.join("\n")
}

fn wait_for_socket(path: &Path, children: &mut Children) -> io::Result<()> {
    let deadline = Instant::now() + BOOT_TIMEOUT;
    loop {
        if path.exists() {
            return Ok(());
        }
        if children.any_ended()? {
            let logs = path.parent().map(helper_logs).unwrap_or_default();
            return Err(Error::other(format!(
                "a microVM helper exited during startup{}",
                if logs.is_empty() {
                    String::new()
                } else {
                    format!(":\n{logs}")
                }
            )));
        }
        if Instant::now() >= deadline {
            return Err(Error::new(ErrorKind::TimedOut, "microVM startup timed out"));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

fn start_filesystems(request: &Request, children: &mut Children) -> io::Result<Filesystems> {
    let mut arguments = vec![];
    let mut tags = vec![];
    let mut known: HashMap<(PathBuf, String), String> = HashMap::new();
    for mount in &request.mounts {
        let key = (mount.shared_dir().to_path_buf(), mount.mode.clone());
        if let Some(tag) = known.get(&key) {
            tags.push(tag.clone());
            continue;
        }
        let tag = format!("fs{}", known.len());
        let socket = request.run_dir.join(format!("{tag}.sock"));
        let log = log_file(&request.run_dir, &format!("{tag}.log"))?;
        let mut command = Command::new(&request.virtiofsd);
        command
            .arg(format!("--socket-path={}", socket.display()))
            .arg(format!("--shared-dir={}", mount.shared_dir().display()))
            .arg("--sandbox=none")
            .arg("--cache=never")
            .arg("--thread-pool-size=2")
            .arg("--inode-file-handles=never")
            .stdout(Stdio::null())
            .stderr(Stdio::from(log));
        match mount.mode.as_str() {
            "ro" => {
                command.arg("--readonly");
            }
            "rw-no-delete" => {
                command.arg("--no-delete");
            }
            _ => {}
        }
        children.spawn(&mut command)?;
        wait_for_socket(&socket, children)?;
        arguments.push(format!(
            "tag={tag},socket={},num_queues=1,queue_size=512",
            socket.display()
        ));
        known.insert(key, tag.clone());
        tags.push(tag);
    }
    Ok(Filesystems { arguments, tags })
}

fn start_vmm(
    request: &Request,
    filesystems: &Filesystems,
    children: &mut Children,
) -> io::Result<PathBuf> {
    let socket = request.run_dir.join("vsock.sock");
    let _serial = log_file(&request.run_dir, "serial.log")?;
    let errors = log_file(&request.run_dir, "vmm.log")?;
    let api = request.run_dir.join("api.sock");
    let mut command = Command::new(&request.vmm);
    command
        .arg("--api-socket")
        .arg(&api)
        .arg("--kernel")
        .arg(&request.kernel)
        .arg("--initramfs")
        .arg(&request.rootfs)
        .arg("--cpus")
        .arg("boot=2,max=2")
        .arg("--memory")
        .arg("size=1024M,shared=on")
        .arg("--cmdline")
        .arg("console=ttyS0 rdinit=/init panic=-1")
        .arg("--serial")
        .arg(format!(
            "file={}",
            request.run_dir.join("serial.log").display()
        ))
        .arg("--console")
        .arg("off")
        .arg("--vsock")
        .arg(format!("cid=3,socket={}", socket.display()))
        .stdout(Stdio::null())
        .stderr(Stdio::from(errors));
    for filesystem in &filesystems.arguments {
        command.arg("--fs").arg(filesystem);
    }
    children.spawn(&mut command)?;
    wait_for_socket(&socket, children)?;
    Ok(socket)
}

fn control(socket: &Path, children: &mut Children) -> io::Result<UnixStream> {
    let deadline = Instant::now() + BOOT_TIMEOUT;
    loop {
        match UnixStream::connect(socket) {
            Ok(mut stream) => {
                stream.write_all(format!("CONNECT {CONTROL_PORT}\n").as_bytes())?;
                let mut reader = BufReader::new(stream.try_clone()?);
                let mut response = String::new();
                reader.read_line(&mut response)?;
                if response.starts_with("OK ") {
                    return Ok(stream);
                }
                if !response.is_empty() && !response.starts_with("NOCONNECT") {
                    return Err(Error::other(format!(
                        "vsock refused the control connection: {response:?}"
                    )));
                }
            }
            Err(error) if error.kind() == ErrorKind::ConnectionRefused => {}
            Err(error) => return Err(error),
        }
        if children.any_ended()? {
            return Err(Error::other(
                "the VMM exited before the guest accepted vsock",
            ));
        }
        if Instant::now() >= deadline {
            return Err(Error::new(
                ErrorKind::TimedOut,
                "the guest did not accept vsock",
            ));
        }
        thread::sleep(Duration::from_millis(20));
    }
}

fn write_frame(stream: &mut UnixStream, channel: u8, bytes: &[u8]) -> io::Result<()> {
    if bytes.len() > MAX_FRAME {
        return invalid("a microVM frame is too large");
    }
    stream.write_all(&[channel])?;
    stream.write_all(&(bytes.len() as u32).to_be_bytes())?;
    stream.write_all(bytes)
}

fn read_exact_or_eof(reader: &mut impl Read, bytes: &mut [u8]) -> io::Result<bool> {
    let mut at = 0;
    while at < bytes.len() {
        match reader.read(&mut bytes[at..])? {
            0 if at == 0 => return Ok(false),
            0 => {
                return Err(Error::new(
                    ErrorKind::UnexpectedEof,
                    "a short microVM frame",
                ));
            }
            read => at += read,
        }
    }
    Ok(true)
}

fn read_frame(reader: &mut impl Read) -> io::Result<Option<(u8, Vec<u8>)>> {
    let mut channel = [0];
    if !read_exact_or_eof(reader, &mut channel)? {
        return Ok(None);
    }
    let mut size = [0; 4];
    if !read_exact_or_eof(reader, &mut size)? {
        return Err(Error::new(
            ErrorKind::UnexpectedEof,
            "a short microVM frame header",
        ));
    }
    let size = u32::from_be_bytes(size) as usize;
    if size > MAX_FRAME {
        return invalid("the guest sent an oversized frame");
    }
    let mut bytes = vec![0; size];
    if !read_exact_or_eof(reader, &mut bytes)? {
        return Err(Error::new(
            ErrorKind::UnexpectedEof,
            "a short microVM frame body",
        ));
    }
    Ok(Some((channel[0], bytes)))
}

fn send_launch(
    stream: &mut UnixStream,
    request: &Request,
    filesystems: &Filesystems,
) -> io::Result<()> {
    let mounts: Vec<serde_json::Value> = request
        .mounts
        .iter()
        .enumerate()
        .map(|(index, mount)| {
            let source = mount.source.clone().or_else(|| {
                (mount.kind == "file")
                    .then(|| mount.host.file_name().and_then(|name| name.to_str()))
                    .flatten()
                    .map(str::to_owned)
            });
            serde_json::json!({
                "tag": filesystems.tags[index], "path": mount.guest, "mode": mount.mode,
                "kind": mount.kind, "staged": mount.kind == "file" || mount.share.is_some(),
                "source": source
            })
        })
        .collect();
    let launch = serde_json::json!({
        "argv": request.argv,
        "env": request.env,
        "cwd": request.cwd,
        "uid": request.uid,
        "gid": request.gid,
        "mounts": mounts,
        "proxy_port": request.proxy_port,
        "mc_port": request.mc_port,
    });
    let bytes = serde_json::to_vec(&launch)?;
    if bytes.len() > MAX_FRAME {
        return invalid("the provider launch request is too large");
    }
    stream.write_all(&(bytes.len() as u32).to_be_bytes())?;
    stream.write_all(&bytes)?;
    Ok(())
}

trait CloseWrite: Write + Send + 'static {
    fn close_write(&self);
}

impl CloseWrite for UnixStream {
    fn close_write(&self) {
        let _ = self.shutdown(std::net::Shutdown::Write);
    }
}

impl CloseWrite for std::net::TcpStream {
    fn close_write(&self) {
        let _ = self.shutdown(std::net::Shutdown::Write);
    }
}

fn relay(mut from: impl Read + Send + 'static, mut to: impl CloseWrite) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let mut buffer = [0; 64 * 1024];
        loop {
            match from.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(read) => {
                    if to
                        .write_all(&buffer[..read])
                        .and_then(|_| to.flush())
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
        to.close_write();
    })
}

fn serve_guest_connection(listener: UnixListener, target: GuestTarget) {
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { break };
            let target = target.clone();
            thread::spawn(move || {
                let result = match target {
                    GuestTarget::Proxy(path) => UnixStream::connect(path).map(|target| {
                        let left = stream.try_clone()?;
                        let right = target.try_clone()?;
                        let first = relay(stream, target);
                        let second = relay(right, left);
                        let _ = first.join();
                        let _ = second.join();
                        Ok::<_, io::Error>(())
                    }),
                    GuestTarget::Mc(port) => {
                        std::net::TcpStream::connect(("127.0.0.1", port)).map(|target| {
                            let left = stream.try_clone()?;
                            let right = target.try_clone()?;
                            let first = relay(stream, target);
                            let second = relay(right, left);
                            let _ = first.join();
                            let _ = second.join();
                            Ok::<_, io::Error>(())
                        })
                    }
                };
                if let Err(error) = result.and_then(|result| result) {
                    let _ = writeln!(io::stderr(), "hal-c2 microVM guest bridge: {error}");
                }
            });
        }
    });
}

#[derive(Clone)]
enum GuestTarget {
    Proxy(PathBuf),
    Mc(u16),
}

fn guest_bridges(request: &Request, vsock: &Path) -> io::Result<()> {
    for (port, target) in [
        (
            EGRESS_PORT,
            GuestTarget::Proxy(request.proxy_socket.clone()),
        ),
        (MC_PORT, GuestTarget::Mc(request.mc_port)),
    ] {
        let path = PathBuf::from(format!("{}_{port}", vsock.display()));
        let _ = fs::remove_file(&path);
        let listener = UnixListener::bind(path)?;
        serve_guest_connection(listener, target);
    }
    Ok(())
}

fn run(runtime: RuntimeDir) -> io::Result<i32> {
    let request = runtime.take_request()?;
    run_active(&request).map_err(|error| {
        let logs = helper_logs(&runtime.path);
        Error::new(
            error.kind(),
            if logs.is_empty() {
                error.to_string()
            } else {
                format!("{error}:\n{logs}")
            },
        )
    })
}

fn run_active(request: &Request) -> io::Result<i32> {
    let mut children = Children::new();
    let filesystems = start_filesystems(request, &mut children)?;
    let vsock = request.run_dir.join("vsock.sock");
    guest_bridges(request, &vsock)?;
    let vsock = start_vmm(request, &filesystems, &mut children)?;
    let stream = control(&vsock, &mut children)?;
    let mut writer = stream.try_clone()?;
    send_launch(&mut writer, request, &filesystems)?;

    let (stopped_tx, stopped_rx) = mpsc::channel();
    let input = stream.try_clone()?;
    thread::spawn(move || {
        let mut input = input;
        let mut stdin = io::stdin().lock();
        let mut buffer = [0; 64 * 1024];
        loop {
            match stdin.read(&mut buffer) {
                Ok(0) | Err(_) => {
                    let _ = write_frame(&mut input, STDIN_EOF, &[]);
                    break;
                }
                Ok(read) => {
                    if write_frame(&mut input, STDIN, &buffer[..read]).is_err() {
                        break;
                    }
                }
            }
        }
        let _ = stopped_tx.send(());
    });

    let mut reader = BufReader::new(stream);
    let status = loop {
        match read_frame(&mut reader)? {
            Some((STDOUT, bytes)) => {
                io::stdout().lock().write_all(&bytes)?;
                io::stdout().lock().flush()?;
            }
            Some((STDERR, bytes)) => {
                io::stderr().lock().write_all(&bytes)?;
                io::stderr().lock().flush()?;
            }
            Some((EXIT, bytes)) if bytes.len() == 4 => {
                break i32::from_be_bytes(bytes.try_into().unwrap());
            }
            Some((_channel, _bytes)) => return invalid("the guest sent an invalid frame"),
            None => {
                return Err(Error::new(
                    ErrorKind::UnexpectedEof,
                    "the guest closed the control connection",
                ));
            }
        }
        if stopped_rx.try_recv().is_ok() {
            // Keep draining output until the guest reports the provider's exit.
        }
    };
    Ok(status)
}

fn main() -> ExitCode {
    let path = PathBuf::from(std::env::args_os().nth(1).unwrap_or_default());
    match RuntimeDir::claim(&path).and_then(run) {
        Ok(status) => ExitCode::from((status.clamp(0, 255)) as u8),
        Err(error) => {
            let _ = writeln!(io::stderr(), "hal-c2 microVM: {error}");
            ExitCode::from(125)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_round_trip_binary_stdio() {
        let mut bytes = vec![];
        bytes.extend_from_slice(&[STDOUT]);
        bytes.extend_from_slice(&3u32.to_be_bytes());
        bytes.extend_from_slice(&[0, 10, 255]);
        let mut cursor = io::Cursor::new(bytes);
        assert_eq!(
            read_frame(&mut cursor).unwrap(),
            Some((STDOUT, vec![0, 10, 255]))
        );
        assert_eq!(read_frame(&mut cursor).unwrap(), None);
    }

    #[test]
    fn ignores_unknown_json_fields_for_forward_compatible_requests() {
        let value = serde_json::json!({
            "version": 1, "run_dir": "/run", "vmm": "/vmm", "virtiofsd": "/fs",
            "kernel": "/kernel", "rootfs": "/root", "argv": ["true"], "env": {},
            "cwd": "/", "uid": 1000, "gid": 1000, "mounts": [],
            "proxy_socket": "/proxy", "proxy_port": 1, "mc_port": 2, "future": true
        });
        let parsed: Result<Request, _> = serde_json::from_value(value);
        assert!(parsed.is_ok());
    }
}

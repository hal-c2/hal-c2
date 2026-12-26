//! A machine on one address that answers a TLS greeting as set, and plain
//! HTTP as an MC that sells a session for any token. A pairing link without a
//! scheme tries both on it, so what it heard says whether a client that was
//! turned away over HTTPS went on without encryption.
//!
//! Included by path from this crate's tests and from the shells' features.

use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};

/// How the machine answers a TLS greeting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Greeted {
    /// It serves HTTPS, with a certificate only it vouches for.
    SelfSigned,
    /// It drops the connection without a byte, as a plain-HTTP MC does
    /// (Bandit takes a TLS greeting for a client on the wrong port).
    Reset,
    /// The same, said politely.
    Closed,
    /// It answers in plain HTTP, as other web servers do.
    PlainHttp,
    /// It starts to answer in TLS, and hangs up.
    ClosedMidway,
    /// It takes the greeting and says nothing.
    Silent,
}

/// What reached the machine, in order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Heard {
    pub greetings: usize,
    /// Requests that came inside TLS, whole.
    pub encrypted: Vec<String>,
    /// Requests anyone on the network could read, whole.
    pub plain: Vec<String>,
}

pub struct Machine {
    address: SocketAddr,
    heard: Arc<Mutex<Heard>>,
    stop: Arc<AtomicBool>,
    accepting: Option<JoinHandle<()>>,
}

impl Machine {
    pub fn start(greeted: Greeted) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("a free port");
        let address = listener.local_addr().expect("its address");
        let heard = Arc::new(Mutex::new(Heard::default()));
        let stop = Arc::new(AtomicBool::new(false));
        let accepting = std::thread::spawn({
            let (heard, stop) = (heard.clone(), stop.clone());
            move || {
                // Connections it says nothing on, open until it stops.
                let mut silent = Vec::new();
                for stream in listener.incoming() {
                    if stop.load(Ordering::SeqCst) {
                        break;
                    }
                    if let Ok(stream) = stream {
                        silent.extend(serve(stream, greeted, &heard));
                    }
                }
            }
        });
        Self {
            address,
            heard,
            stop,
            accepting: Some(accepting),
        }
    }

    /// `host:port`, as a user types it.
    pub fn address(&self) -> String {
        self.address.to_string()
    }

    /// What it heard so far. It writes a request down before it answers, so
    /// every one a finished exchange made is in.
    pub fn heard(&self) -> Heard {
        self.heard.lock().expect("what it heard").clone()
    }
}

impl Drop for Machine {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        // Wakes the accept thread to see it.
        let _ = TcpStream::connect(self.address);
        if let Some(accepting) = self.accepting.take() {
            let _ = accepting.join();
        }
    }
}

/// Serves one connection; gives it back when it is to stay open.
fn serve(mut stream: TcpStream, greeted: Greeted, heard: &Mutex<Heard>) -> Option<TcpStream> {
    /// The record type a TLS greeting starts with.
    const HANDSHAKE: u8 = 0x16;
    let mut first = [0u8; 1];
    if !matches!(stream.peek(&mut first), Ok(1)) {
        return None;
    }
    if first[0] != HANDSHAKE {
        if let Some(request) = read_request(&mut stream) {
            let answer = answer(&request);
            heard.lock().expect("what it heard").plain.push(request);
            let _ = stream.write_all(answer.as_bytes());
        }
        let _ = stream.shutdown(Shutdown::Both);
        return None;
    }
    heard.lock().expect("what it heard").greetings += 1;
    match greeted {
        Greeted::SelfSigned => {
            let connection = rustls::ServerConnection::new(server_config()).expect("a TLS server");
            let mut tls = rustls::StreamOwned::new(connection, stream);
            if let Some(request) = read_request(&mut tls) {
                let answer = answer(&request);
                heard.lock().expect("what it heard").encrypted.push(request);
                let _ = tls.write_all(answer.as_bytes());
                tls.conn.send_close_notify();
                let _ = tls.flush();
            }
            None
        }
        // Closing over bytes nobody read resets the connection.
        Greeted::Reset => None,
        Greeted::Closed => {
            read_record(&mut stream);
            None
        }
        Greeted::PlainHttp => {
            read_record(&mut stream);
            let _ = stream.write_all(
                b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            );
            None
        }
        Greeted::ClosedMidway => {
            read_record(&mut stream);
            // A server's hello of 122 bytes, of which the first four come.
            let _ = stream.write_all(&[HANDSHAKE, 3, 3, 0, 122, 2, 0, 0, 118]);
            None
        }
        Greeted::Silent => Some(stream),
    }
}

/// Takes the greeting's one record off the connection.
fn read_record(stream: &mut TcpStream) {
    let mut head = [0u8; 5];
    if stream.read_exact(&mut head).is_ok() {
        let mut body = vec![0u8; usize::from(u16::from_be_bytes([head[3], head[4]]))];
        let _ = stream.read_exact(&mut body);
    }
}

fn server_config() -> Arc<rustls::ServerConfig> {
    let certificate = CertificateDer::from(include_bytes!("certificate.der").as_slice());
    let key = PrivatePkcs8KeyDer::from(include_bytes!("key.der").as_slice());
    Arc::new(
        rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .expect("ring supports the default protocol versions")
        .with_no_client_auth()
        .with_single_cert(vec![certificate], PrivateKeyDer::Pkcs8(key))
        .expect("the machine's own certificate"),
    )
}

/// A request's head and body as text, once all of it is in.
fn read_request(stream: &mut impl Read) -> Option<String> {
    let mut received = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let n = stream.read(&mut chunk).ok().filter(|n| *n > 0)?;
        received.extend_from_slice(&chunk[..n]);
        let text = String::from_utf8_lossy(&received);
        let Some((head, body)) = text.split_once("\r\n\r\n") else {
            continue;
        };
        let length = head
            .lines()
            .filter_map(|line| line.split_once(':'))
            .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
            .and_then(|(_, value)| value.trim().parse::<usize>().ok())
            .unwrap_or(0);
        if body.len() >= length {
            return Some(text.into_owned());
        }
    }
}

/// An MC's answer: who it is, or a session for a token.
fn answer(request: &str) -> String {
    let (status, body) = match request.split(' ').nth(1) {
        Some("/.well-known/hal-c2/environment") => (
            "200 OK",
            r#"{"environmentId":"env-tls","label":"Studio","orchestrationProtocolVersion":3}"#,
        ),
        Some("/oauth/token") => (
            "200 OK",
            r#"{"access_token":"session-tls","token_type":"Bearer","expires_in":3600}"#,
        ),
        _ => ("404 Not Found", "{}"),
    };
    format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
}

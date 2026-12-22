//! The desktop window signing itself in (bd-ifd6fm): the shell mints the
//! one-time dashboard link over the operator socket and loads it in its own
//! webview. A fake operator socket and a fake release stand in for the server.

use arbiter_shell_core::sign_in::{self, Outcome, SignIn, Window};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

const PROOF: &str = "proof-token-do-not-show";
const LINK_TOKEN: &str = "Zm9v_bGluay10b2tlbi0x-AA";

#[derive(Default)]
struct FakeWindow {
    loads: Mutex<Vec<String>>,
    evals: Mutex<Vec<String>>,
}

impl FakeWindow {
    fn loads(&self) -> Vec<String> {
        self.loads.lock().unwrap().clone()
    }

    fn last_eval(&self) -> String {
        self.evals
            .lock()
            .unwrap()
            .last()
            .cloned()
            .unwrap_or_default()
    }
}

impl Window for FakeWindow {
    fn load(&self, url: &str) {
        self.loads.lock().unwrap().push(url.to_string());
    }

    fn eval(&self, script: &str) {
        self.evals.lock().unwrap().push(script.to_string());
    }
}

/// A socket path short enough for `sun_path`, unique in this test binary.
fn socket_path() -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::SeqCst);
    let path = std::env::temp_dir().join(format!("si{}-{n}.sock", std::process::id()));
    let _ = std::fs::remove_file(&path);
    path
}

/// An operator socket answering every connection with `reply`.
fn operator(path: &Path, reply: String) -> Arc<Mutex<Vec<String>>> {
    let listener = UnixListener::bind(path).unwrap();
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let log = Arc::clone(&seen);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut line = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut line)
                .unwrap();
            log.lock().unwrap().push(line);
            let _ = stream.write_all(format!("{reply}\n").as_bytes());
        }
    });
    seen
}

fn mints() -> String {
    format!(r#"{{"token":"{PROOF}","tier":"coordinator","expires_in":60}}"#)
}

/// A release answering every request with `status` and `body`.
fn release(status: u16, body: String) -> (u16, Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let log = Arc::clone(&seen);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut raw = Vec::new();
            let mut buf = [0u8; 1024];
            // Head, then the `{}` body.
            while !String::from_utf8_lossy(&raw).contains("\r\n\r\n{}") {
                match stream.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => raw.extend_from_slice(&buf[..n]),
                }
            }
            log.lock()
                .unwrap()
                .push(String::from_utf8_lossy(&raw).into_owned());
            let _ = stream.write_all(
                format!(
                    "HTTP/1.1 {status} X\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            );
        }
    });
    (port, seen)
}

fn issues_links() -> String {
    format!(r#"{{"token":"{LINK_TOKEN}","path":"/login?token={LINK_TOKEN}","expires_in":120}}"#)
}

struct Server {
    port: u16,
    socket: PathBuf,
    minted: Arc<Mutex<Vec<String>>>,
    requests: Arc<Mutex<Vec<String>>>,
}

impl Server {
    fn healthy() -> Server {
        Server::new(mints(), 200, issues_links())
    }

    fn new(mint_reply: String, status: u16, body: String) -> Server {
        let socket = socket_path();
        let minted = operator(&socket, mint_reply);
        let (port, requests) = release(status, body);
        Server {
            port,
            socket,
            minted,
            requests,
        }
    }

    fn sign_in(&self) -> SignIn {
        SignIn::with_socket(self.socket.clone())
    }

    fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{path}", self.port)
    }

    fn mint_count(&self) -> usize {
        self.minted.lock().unwrap().len()
    }
}

fn link_path() -> String {
    format!("/login?token={LINK_TOKEN}")
}

#[test]
fn landing_on_the_login_page_mints_over_the_socket_and_loads_the_link_in_the_window() {
    let server = Server::healthy();
    let window = FakeWindow::default();

    let outcome = server
        .sign_in()
        .page_loaded(&server.url("/login"), server.port, &window);

    assert_eq!(outcome, Outcome::LinkLoaded);
    assert_eq!(window.loads(), vec![server.url(&link_path())]);

    let minted = server.minted.lock().unwrap().clone();
    assert_eq!(minted.len(), 1);
    let request: serde_json::Value = serde_json::from_str(&minted[0]).unwrap();
    assert_eq!(request["op"], "mint");
    assert_eq!(request["tier"], "coordinator");
    assert_eq!(request["can_dispatch"], false);
    assert_eq!(request["ttl"], 60);

    let requests = server.requests.lock().unwrap().clone();
    assert!(
        requests[0].starts_with("POST /api/dashboard/login_tokens HTTP/1.1\r\n"),
        "{}",
        requests[0]
    );
    assert!(requests[0].contains(&format!("Authorization: Bearer {PROOF}\r\n")));

    // While it works, the page says so instead of the browser instructions.
    let script = window.last_eval();
    assert!(script.contains("Signing in this window"), "{script}");
    assert!(script.contains("login-browser-instructions"), "{script}");
}

#[test]
fn the_confirm_page_of_the_minted_link_is_submitted() {
    let server = Server::healthy();
    let window = FakeWindow::default();
    let sign_in = server.sign_in();
    sign_in.page_loaded(&server.url("/login"), server.port, &window);

    let outcome = sign_in.page_loaded(&server.url(&link_path()), server.port, &window);

    assert_eq!(outcome, Outcome::Submitted);
    let script = window.last_eval();
    assert!(script.contains("login-confirm-form"), "{script}");
    assert!(script.contains(".submit()"), "{script}");
}

#[test]
fn a_link_the_shell_did_not_mint_is_never_submitted() {
    let server = Server::healthy();
    let window = FakeWindow::default();
    let sign_in = server.sign_in();

    let outcome = sign_in.page_loaded(
        &server.url("/login?token=someone-elses"),
        server.port,
        &window,
    );

    assert_eq!(outcome, Outcome::Ignored);
    assert!(window.evals.lock().unwrap().is_empty());
    assert_eq!(server.mint_count(), 0);
}

#[test]
fn a_later_login_landing_signs_in_again_once_the_first_one_worked() {
    let server = Server::healthy();
    let window = FakeWindow::default();
    let sign_in = server.sign_in();
    sign_in.page_loaded(&server.url("/login"), server.port, &window);
    sign_in.page_loaded(&server.url(&link_path()), server.port, &window);
    assert_eq!(
        sign_in.page_loaded(&server.url("/"), server.port, &window),
        Outcome::SignedIn
    );

    // The session expired.
    let outcome = sign_in.page_loaded(&server.url("/login"), server.port, &window);

    assert_eq!(outcome, Outcome::LinkLoaded);
    assert_eq!(server.mint_count(), 2);
}

#[test]
fn a_sign_in_that_lands_back_on_the_login_page_offers_the_button_instead_of_looping() {
    let server = Server::healthy();
    let window = FakeWindow::default();
    let sign_in = server.sign_in();
    sign_in.page_loaded(&server.url("/login"), server.port, &window);
    sign_in.page_loaded(&server.url(&link_path()), server.port, &window);

    let outcome = sign_in.page_loaded(&server.url("/login"), server.port, &window);

    assert_eq!(outcome, Outcome::Offered);
    assert_eq!(server.mint_count(), 1);
    let script = window.last_eval();
    assert!(script.contains("desktop-sign-in"), "{script}");
    assert!(script.contains("sign in this window"), "{script}");
    assert!(!script.contains("dashboard login"), "{script}");
}

#[test]
fn a_refused_mint_offers_the_button_with_the_reason() {
    let server = Server::new(
        r#"{"error":{"message":"operator proof refused: <nope>","reason":"x"}}"#.to_string(),
        200,
        issues_links(),
    );
    let window = FakeWindow::default();

    let outcome = server
        .sign_in()
        .page_loaded(&server.url("/login"), server.port, &window);

    assert_eq!(
        outcome,
        Outcome::Failed("operator proof refused: <nope>".to_string())
    );
    assert!(window.loads().is_empty());
    assert!(server.requests.lock().unwrap().is_empty());
    let script = window.last_eval();
    assert!(script.contains("desktop-sign-in"), "{script}");
    assert!(
        script.contains("operator proof refused: &lt;nope&gt;"),
        "{script}"
    );
}

#[test]
fn a_refused_link_request_fails_without_repeating_any_secret() {
    let server = Server::new(mints(), 403, format!(r#"{{"echo":"{PROOF}"}}"#));
    let window = FakeWindow::default();

    let outcome = server
        .sign_in()
        .page_loaded(&server.url("/login"), server.port, &window);

    let Outcome::Failed(reason) = outcome else {
        panic!("{outcome:?}");
    };
    assert!(reason.contains("403"), "{reason}");
    assert!(!reason.contains(PROOF));
    assert!(!window.last_eval().contains(PROOF));
    assert!(window.loads().is_empty());
}

#[test]
fn a_link_path_that_is_not_a_login_link_is_never_loaded() {
    for path in [
        "http://evil.example/login?token=a",
        "//evil.example/login?token=a",
        "/login?token=a&next=http://evil.example",
        "/login?token=",
    ] {
        let server = Server::new(mints(), 200, format!(r#"{{"path":"{path}"}}"#));
        let window = FakeWindow::default();

        let outcome = server
            .sign_in()
            .page_loaded(&server.url("/login"), server.port, &window);

        assert!(matches!(outcome, Outcome::Failed(_)), "{path}: {outcome:?}");
        assert!(window.loads().is_empty(), "{path}");
    }
}

#[test]
fn pages_of_any_other_origin_are_left_alone() {
    let server = Server::healthy();
    let window = FakeWindow::default();
    let sign_in = server.sign_in();

    for url in [
        "tauri://localhost/index.html".to_string(),
        "http://example.com/login".to_string(),
        // The same port number as a prefix is a different port.
        format!("http://127.0.0.1:{}0/login", server.port),
        format!("http://127.0.0.1:{}.evil.example/login", server.port),
    ] {
        assert_eq!(
            sign_in.page_loaded(&url, server.port, &window),
            Outcome::Ignored,
            "{url}"
        );
    }
    assert_eq!(server.mint_count(), 0);
}

#[test]
fn the_button_mints_and_loads_a_fresh_link() {
    let server = Server::healthy();
    let window = FakeWindow::default();
    let sign_in = server.sign_in();
    sign_in.page_loaded(&server.url("/login"), server.port, &window);
    sign_in.page_loaded(&server.url("/login"), server.port, &window); // button shown

    let button = server.url(sign_in::BUTTON_PATH);
    assert!(sign_in::is_button_press(&button, server.port));
    assert!(window.last_eval().contains(sign_in::BUTTON_PATH));
    let outcome = sign_in.button_pressed(server.port, &window);

    assert_eq!(outcome, Outcome::LinkLoaded);
    assert_eq!(server.mint_count(), 2);
    assert_eq!(
        sign_in.page_loaded(&server.url(&link_path()), server.port, &window),
        Outcome::Submitted
    );
}

#[test]
fn the_button_does_nothing_unless_it_is_being_offered() {
    // A link to the button's path in dashboard content must not sign in.
    let server = Server::healthy();
    let window = FakeWindow::default();

    let outcome = server.sign_in().button_pressed(server.port, &window);

    assert_eq!(outcome, Outcome::Ignored);
    assert_eq!(server.mint_count(), 0);
}

#[test]
fn only_the_dashboard_origin_can_press_the_button() {
    let port = 4848;
    assert!(!sign_in::is_button_press(
        &format!("http://127.0.0.1:4849{}", sign_in::BUTTON_PATH),
        port
    ));
    assert!(!sign_in::is_button_press(
        &format!("http://example.com{}", sign_in::BUTTON_PATH),
        port
    ));
    assert!(!sign_in::is_button_press("http://127.0.0.1:4848/", port));
}

#[test]
fn a_reset_allows_automatic_sign_in_again() {
    let server = Server::healthy();
    let window = FakeWindow::default();
    let sign_in = server.sign_in();
    sign_in.page_loaded(&server.url("/login"), server.port, &window);

    sign_in.reset(); // the release restarted

    assert_eq!(
        sign_in.page_loaded(&server.url("/login"), server.port, &window),
        Outcome::LinkLoaded
    );
}

#[test]
fn a_socket_that_is_not_listening_yet_is_waited_for() {
    // The release opens its operator socket just after the HTTP listener.
    let socket = socket_path();
    let (port, _requests) = release(200, issues_links());
    let late = socket.clone();
    let server = thread::spawn(move || {
        thread::sleep(Duration::from_millis(200));
        operator(&late, mints())
    });
    let window = FakeWindow::default();

    let outcome = SignIn::with_socket(socket).page_loaded(
        &format!("http://127.0.0.1:{port}/login"),
        port,
        &window,
    );

    assert_eq!(outcome, Outcome::LinkLoaded);
    server.join().unwrap();
}

#[test]
fn a_socket_that_never_appears_fails_and_offers_the_button() {
    let window = FakeWindow::default();
    let sign_in = SignIn::with_socket(socket_path()).connect_wait(Duration::from_millis(50));

    let outcome = sign_in.page_loaded("http://127.0.0.1:4848/login", 4848, &window);

    assert!(matches!(outcome, Outcome::Failed(_)), "{outcome:?}");
    assert!(window.last_eval().contains("desktop-sign-in"));
}

#[test]
fn log_lines_never_carry_the_link_token() {
    let url = format!("http://127.0.0.1:4848/login?token={LINK_TOKEN}");
    assert_eq!(
        sign_in::redact(&url),
        "http://127.0.0.1:4848/login?<redacted>"
    );
    assert_eq!(
        sign_in::redact("http://127.0.0.1:4848/"),
        "http://127.0.0.1:4848/"
    );
}

#[test]
fn the_socket_path_matches_the_servers() {
    // Mirrors Archeto.MCP.OperatorProof.socket_path/1.
    let run = std::env::temp_dir();
    let data = Path::new("/data");
    let path = |explicit: Option<&str>, runtime: Option<PathBuf>| {
        sign_in::operator_socket_path(4849, explicit.map(PathBuf::from), runtime, Some(data))
    };
    assert_eq!(
        path(Some("/custom/op.sock"), Some(run.clone())),
        Some(PathBuf::from("/custom/op.sock"))
    );
    assert_eq!(
        path(None, Some(run.clone())),
        Some(run.join("arbiter").join("operator-4849.sock"))
    );
    assert_eq!(
        path(None, Some(PathBuf::from("/no/such/runtime/dir"))),
        Some(PathBuf::from("/data/run/operator-4849.sock"))
    );
    assert_eq!(
        path(None, None),
        Some(PathBuf::from("/data/run/operator-4849.sock"))
    );
}

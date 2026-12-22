//! Signing the desktop window in (bd-ifd6fm).
//!
//! The dashboard needs a login, and `arb dashboard login` prints a link that
//! signs in whatever browser opens it, never the app's window. The shell is
//! the operator already (it started the release), so it does what that command
//! does: mint a short-lived proof over the operator socket, ask the release
//! for a one-time link, load the link in its own webview and submit the
//! confirm form. The link is never printed, logged or handed to a browser.
//!
//! One automatic attempt per trip to the login page. If that lands back on the
//! login page (or fails), the page offers a **Sign in** button instead, so a
//! broken sign-in can't loop. Reaching the dashboard, or [`SignIn::reset`],
//! makes the next trip automatic again.

use crate::http;
use crate::status_page::escape;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

/// Where the injected **Sign in** button points. Never requested from the
/// server: the window layer cancels the navigation and signs in instead.
pub const BUTTON_PATH: &str = "/__archeto-desktop/sign-in";

/// The proof only has to outlive the one request that follows it.
const PROOF_TTL_SECS: u64 = 60;
const IO_TIMEOUT: Duration = Duration::from_secs(10);
/// The release opens its operator socket just after its HTTP listener.
const CONNECT_WAIT: Duration = Duration::from_secs(5);
const LINK_PREFIX: &str = "/login?token=";

/// The window being signed in.
pub trait Window {
    fn load(&self, url: &str);
    fn eval(&self, script: &str);
}

/// What the shell did about a page load or a button press.
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Ignored,
    LinkLoaded,
    /// The minted link's confirm form was submitted.
    Submitted,
    SignedIn,
    /// The login page now offers the **Sign in** button.
    Offered,
    /// Minting failed (the reason carries no secret); the button is offered.
    Failed(String),
}

#[derive(Default)]
enum Phase {
    #[default]
    Ready,
    Minting,
    /// The link (path and query) was handed to the window.
    Loading(String),
    Submitted,
    /// The automatic attempt is used up: only the button signs in.
    Offering,
}

#[derive(Default)]
struct Progress {
    phase: Phase,
    /// Bumped by `reset`, so a mint that was in flight is discarded.
    generation: u64,
}

pub struct SignIn {
    socket: Socket,
    connect_wait: Duration,
    progress: Mutex<Progress>,
}

enum Socket {
    Fixed(PathBuf),
    /// Resolved for the port the release was given.
    Default {
        data_home: Option<PathBuf>,
    },
}

impl SignIn {
    /// Sign in to the release whose data home is `data_home`.
    pub fn new(data_home: Option<PathBuf>) -> SignIn {
        SignIn::with(Socket::Default { data_home })
    }

    pub fn with_socket(socket: PathBuf) -> SignIn {
        SignIn::with(Socket::Fixed(socket))
    }

    fn with(socket: Socket) -> SignIn {
        SignIn {
            socket,
            connect_wait: CONNECT_WAIT,
            progress: Mutex::default(),
        }
    }

    /// How long to wait for the operator socket to start listening.
    pub fn connect_wait(mut self, wait: Duration) -> SignIn {
        self.connect_wait = wait;
        self
    }

    /// The window finished loading `url`; the release serves on `port`.
    /// Blocks while minting, so don't call it on the UI thread.
    pub fn page_loaded(&self, url: &str, port: u16, window: &dyn Window) -> Outcome {
        let Some(page) = dashboard_path(url, port) else {
            return Outcome::Ignored;
        };
        let mut progress = self.progress.lock().unwrap();
        if is_login_page(page) {
            return match progress.phase {
                Phase::Ready => self.attempt(progress, port, window),
                Phase::Minting => Outcome::Ignored,
                _ => {
                    progress.phase = Phase::Offering;
                    drop(progress);
                    window.eval(&offer_script(None));
                    Outcome::Offered
                }
            };
        }
        if page == "/login" || page.starts_with("/login?") {
            // A confirm page. Only ever submit the link we minted ourselves.
            return match &progress.phase {
                Phase::Loading(link) if link == page => {
                    progress.phase = Phase::Submitted;
                    drop(progress);
                    window.eval(SUBMIT_SCRIPT);
                    Outcome::Submitted
                }
                _ => Outcome::Ignored,
            };
        }
        match std::mem::take(&mut progress.phase) {
            Phase::Submitted => Outcome::SignedIn,
            Phase::Minting => {
                progress.phase = Phase::Minting;
                Outcome::Ignored
            }
            _ => Outcome::Ignored,
        }
    }

    /// The **Sign in** button was pressed. Does nothing unless the button is
    /// being offered, so a stray link to its path can't sign in.
    pub fn button_pressed(&self, port: u16, window: &dyn Window) -> Outcome {
        let progress = self.progress.lock().unwrap();
        match progress.phase {
            Phase::Offering => self.attempt(progress, port, window),
            _ => Outcome::Ignored,
        }
    }

    /// The release stopped or restarted: the next login page is a fresh one.
    pub fn reset(&self) {
        let mut progress = self.progress.lock().unwrap();
        progress.phase = Phase::Ready;
        progress.generation += 1;
    }

    fn attempt(
        &self,
        mut progress: std::sync::MutexGuard<'_, Progress>,
        port: u16,
        window: &dyn Window,
    ) -> Outcome {
        progress.phase = Phase::Minting;
        let generation = progress.generation;
        drop(progress);
        window.eval(&signing_in_script());

        let minted = self.mint_link(port);

        let mut progress = self.progress.lock().unwrap();
        if progress.generation != generation {
            return Outcome::Ignored;
        }
        match minted {
            Ok(link) => {
                let url = format!("http://127.0.0.1:{port}{link}");
                progress.phase = Phase::Loading(link);
                drop(progress);
                window.load(&url);
                Outcome::LinkLoaded
            }
            Err(reason) => {
                progress.phase = Phase::Offering;
                drop(progress);
                window.eval(&offer_script(Some(&reason)));
                Outcome::Failed(reason)
            }
        }
    }

    /// The path of a fresh one-time login link. Errors never quote a reply:
    /// replies are where the secrets are.
    fn mint_link(&self, port: u16) -> Result<String, String> {
        let socket = match &self.socket {
            Socket::Fixed(path) => path.clone(),
            Socket::Default { data_home } => default_operator_socket(port, data_home.as_deref())
                .ok_or("no data home to find the operator socket in")?,
        };
        let proof = mint_proof(&socket, self.connect_wait)?;
        let response = http::post_json_bearer(
            port,
            "/api/dashboard/login_tokens",
            "{}",
            &proof,
            IO_TIMEOUT,
        )
        .map_err(|e| format!("could not ask the server for a sign-in link: {e}"))?;
        if response.status != 200 {
            return Err(format!(
                "the server refused to issue a sign-in link (HTTP {})",
                response.status
            ));
        }
        serde_json::from_str::<serde_json::Value>(&response.body)
            .ok()
            .and_then(|body| body["path"].as_str().map(str::to_string))
            .filter(|path| is_login_link(path))
            .ok_or_else(|| "the server's sign-in link was unreadable".to_string())
    }
}

/// `POST /api/dashboard/login_tokens` needs operator proof: the one the CLI
/// gets, from the same socket (`Archeto.MCP.OperatorSocket`).
fn mint_proof(socket: &Path, connect_wait: Duration) -> Result<String, String> {
    let failed = |e: io::Error| format!("operator socket {}: {e}", socket.display());
    let deadline = Instant::now() + connect_wait;
    let mut stream = loop {
        match UnixStream::connect(socket) {
            Ok(stream) => break stream,
            Err(e)
                if Instant::now() < deadline
                    && matches!(
                        e.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                    ) =>
            {
                thread::sleep(Duration::from_millis(50));
            }
            Err(e) => return Err(failed(e)),
        }
    };
    stream.set_read_timeout(Some(IO_TIMEOUT)).map_err(failed)?;
    stream.set_write_timeout(Some(IO_TIMEOUT)).map_err(failed)?;
    let request = serde_json::json!({
        "op": "mint",
        "tier": "coordinator",
        "ttl": PROOF_TTL_SECS,
        "can_dispatch": false,
    });
    stream
        .write_all(format!("{request}\n").as_bytes())
        .map_err(failed)?;
    let mut line = String::new();
    BufReader::new(stream.take(64 * 1024))
        .read_line(&mut line)
        .map_err(failed)?;
    let reply: serde_json::Value = serde_json::from_str(&line).unwrap_or_default();
    if let Some(token) = reply["token"].as_str() {
        return Ok(token.to_string());
    }
    Err(reply["error"]["message"]
        .as_str()
        .unwrap_or("the operator socket sent an unreadable reply")
        .to_string())
}

/// The operator socket for the server on `port`. Mirrors
/// `Archeto.MCP.OperatorProof.socket_path/1`: `explicit`
/// (`ARB_OPERATOR_SOCKET`), else `<runtime_dir>/arbiter/` when that per-user
/// runtime dir exists, else `<data_home>/run/`.
pub fn operator_socket_path(
    port: u16,
    explicit: Option<PathBuf>,
    runtime_dir: Option<PathBuf>,
    data_home: Option<&Path>,
) -> Option<PathBuf> {
    if explicit.is_some() {
        return explicit;
    }
    runtime_dir
        .filter(|dir| dir.is_dir())
        .map(|dir| dir.join("arbiter"))
        .or_else(|| data_home.map(|home| home.join("run")))
        .map(|dir| dir.join(format!("operator-{port}.sock")))
}

/// [`operator_socket_path`] over this process's environment, which is the one
/// the release inherits. `ARCHETO_DATA_HOME` outranks the `WARDMAST_DATA_HOME`
/// the shell sets, as it does in the server.
pub fn default_operator_socket(port: u16, data_home: Option<&Path>) -> Option<PathBuf> {
    let var = |name: &str| {
        std::env::var_os(name)
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    };
    // The server takes its uid from /proc/self too: macOS has neither.
    let runtime = std::fs::metadata("/proc/self")
        .ok()
        .map(|m| PathBuf::from(format!("/run/user/{}", m.uid())));
    let archeto_home = var("ARCHETO_DATA_HOME");
    operator_socket_path(
        port,
        var("ARB_OPERATOR_SOCKET"),
        runtime,
        archeto_home.as_deref().or(data_home),
    )
}

/// The path and query of `url` when it is a page of the dashboard on `port`.
fn dashboard_path(url: &str, port: u16) -> Option<&str> {
    let rest = url.strip_prefix(&format!("http://127.0.0.1:{port}"))?;
    rest.starts_with('/')
        .then(|| rest.split('#').next().unwrap_or(rest))
}

/// The login page itself, as opposed to the confirm page of a link.
fn is_login_page(page: &str) -> bool {
    match page.split_once('?') {
        None => page == "/login",
        Some((path, query)) => {
            path == "/login" && !query.split('&').any(|p| p.starts_with("token="))
        }
    }
}

/// Exactly `/login?token=<url-safe base64>`: nothing that could leave the
/// dashboard or carry another parameter.
fn is_login_link(path: &str) -> bool {
    path.strip_prefix(LINK_PREFIX).is_some_and(|token| {
        !token.is_empty()
            && token
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    })
}

/// Whether navigating to `url` is a press of the injected button.
pub fn is_button_press(url: &str, port: u16) -> bool {
    dashboard_path(url, port) == Some(BUTTON_PATH)
}

/// `url` as it may be logged: a query that carries a token is removed.
pub fn redact(url: &str) -> String {
    match url.split_once('?') {
        Some((base, query)) if query.contains("token=") => format!("{base}?<redacted>"),
        _ => url.to_string(),
    }
}

const SUBMIT_SCRIPT: &str = "(function(){\
var form=document.getElementById('login-confirm-form');\
if(form){form.submit();}\
})();";

/// Replace the login page's browser instructions with `html`. The banner and
/// any flash message around them stay.
fn instructions_script(html: &str) -> String {
    let literal = serde_json::to_string(html).expect("a string always serialises");
    format!(
        "(function(){{\
var box=document.getElementById('login-browser-instructions');\
if(!box){{box=document.createElement('div');box.id='login-browser-instructions';\
(document.getElementById('dashboard-login')||document.body).appendChild(box);}}\
box.innerHTML={literal};\
}})();"
    )
}

fn signing_in_script() -> String {
    instructions_script("<p id=\"desktop-signing-in\" class=\"mt-4\">Signing in this window…</p>")
}

fn offer_script(reason: Option<&str>) -> String {
    let reason = reason
        .map(|r| {
            format!(
                "<p id=\"desktop-sign-in-error\" class=\"mt-2 text-sm opacity-70\">{}</p>",
                escape(r)
            )
        })
        .unwrap_or_default();
    instructions_script(&format!(
        "<p class=\"mt-4\">Archeto could not sign in this window automatically. \
Press <strong>Sign in</strong> to sign in this window.</p>{reason}\
<a id=\"desktop-sign-in\" class=\"btn btn-primary mt-6\" href=\"{BUTTON_PATH}\">Sign in</a>\
<p class=\"mt-4 text-sm opacity-70\">If it keeps failing, quit Archeto from its tray menu \
and open it again.</p>"
    ))
}

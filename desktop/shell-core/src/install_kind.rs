//! How this app was installed, recorded for the in-app updater (PKG 14).
//!
//! Only the shell knows its own executable path and `$APPIMAGE`, so it writes
//! `<data home>/desktop-install.json` at every launch:
//!
//! ```json
//! {"kind":"appimage","exe":"/home/me/Archeto.AppImage","release_dir":"/tmp/.mount_x/usr/lib/Archeto/release","shell_pid":4242,"shell_start":"123456"}
//! ```
//!
//! `shell_pid` / `shell_start` (the shell's pid and `release_lock::start_time`)
//! are what let the CLI tell "a shell is running and will relaunch the release"
//! from a record left behind by an earlier launch: the file is never removed,
//! and on Linux the data home is shared with a CLI-started server.
//!
//! The server (`Archeto.Release.InstallKind`) and the CLI updater
//! (`ArchetoCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard`) read it. Only
//! `appimage` and `macos-app` are updated in place; a `deb` is managed by apt and
//! is told how to update instead. The release's own data (database, keys) is
//! never inside the app, so nothing here is touched by an update.

use std::ffi::OsStr;
use std::fs;
use std::io;
use std::path::Path;

pub const FILE: &str = "desktop-install.json";

/// Classify the install from the environment the shell runs in.
///
/// * macOS: `macos-app`
/// * `$APPIMAGE` set: `appimage`
/// * a Linux executable under `/usr` or `/opt` (where a `.deb` or `.rpm` puts it):
///   `rpm` on an rpm-based host (an rpm database and no dpkg one), else `deb`
/// * anything else: `portable`, which the updater does not touch
pub fn detect(macos: bool, appimage: Option<&OsStr>, exe: Option<&Path>) -> &'static str {
    detect_with(macos, appimage, exe, rpm_host())
}

/// True on a host whose package manager is rpm (Fedora / RHEL): an rpm database
/// is present and dpkg's is not.
fn rpm_host() -> bool {
    let rpmdb = ["/var/lib/rpm", "/usr/lib/sysimage/rpm"]
        .iter()
        .any(|p| Path::new(p).is_dir());
    rpmdb && !Path::new("/var/lib/dpkg/info").is_dir()
}

/// `detect` with the package-manager probe explicit, so tests do not depend on the host.
pub fn detect_with(
    macos: bool,
    appimage: Option<&OsStr>,
    exe: Option<&Path>,
    rpm_host: bool,
) -> &'static str {
    if macos {
        return "macos-app";
    }
    if appimage.is_some_and(|v| !v.is_empty()) {
        return "appimage";
    }
    match exe {
        Some(p) if p.starts_with("/usr") || p.starts_with("/opt") => {
            if rpm_host {
                "rpm"
            } else {
                "deb"
            }
        }
        _ => "portable",
    }
}

/// Write the record atomically (temp file, then rename).
pub fn write(
    data_home: &Path,
    kind: &str,
    exe: Option<&Path>,
    release_dir: &Path,
) -> io::Result<()> {
    fs::create_dir_all(data_home)?;
    let body = serde_json::json!({
        "kind": kind,
        "exe": exe.map(|p| p.to_string_lossy().into_owned()),
        "release_dir": release_dir.to_string_lossy(),
        "shell_pid": std::process::id(),
        "shell_start": crate::release_lock::start_time(std::process::id()),
    });
    let tmp = data_home.join(format!("{FILE}.tmp"));
    fs::write(&tmp, body.to_string())?;
    fs::rename(&tmp, data_home.join(FILE))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn macos_is_a_macos_app() {
        assert_eq!(
            detect_with(
                true,
                None,
                Some(Path::new("/Applications/Archeto.app")),
                false,
            ),
            "macos-app"
        );
    }

    #[test]
    fn appimage_env_wins_over_the_exe_path() {
        let exe = PathBuf::from("/tmp/.mount_abc/usr/bin/archeto-desktop");
        assert_eq!(
            detect_with(
                false,
                Some(OsStr::new("/home/me/A.AppImage")),
                Some(&exe),
                false,
            ),
            "appimage"
        );
    }

    #[test]
    fn an_empty_appimage_var_is_not_an_appimage() {
        let exe = Path::new("/usr/bin/archeto-desktop");
        assert_eq!(
            detect_with(false, Some(OsStr::new("")), Some(exe), false),
            "deb"
        );
    }

    #[test]
    fn a_package_path_is_a_deb() {
        assert_eq!(
            detect_with(
                false,
                None,
                Some(Path::new("/usr/bin/archeto-desktop")),
                false,
            ),
            "deb"
        );
        assert_eq!(
            detect_with(
                false,
                None,
                Some(Path::new("/opt/Archeto/archeto-desktop")),
                false,
            ),
            "deb"
        );
    }

    #[test]
    fn a_package_path_on_an_rpm_host_is_an_rpm() {
        let exe = Path::new("/usr/bin/archeto-desktop");
        assert_eq!(detect_with(false, None, Some(exe), true), "rpm");
    }

    #[test]
    fn anything_else_is_portable_and_never_updated() {
        let exe = Path::new("/home/me/bin/archeto-desktop");
        assert_eq!(detect_with(false, None, Some(exe), true), "portable");
        assert_eq!(detect_with(false, None, None, true), "portable");
    }

    #[test]
    fn writes_a_record_the_server_can_read() {
        let dir = std::env::temp_dir().join(format!("arb-install-kind-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        write(
            &dir,
            "appimage",
            Some(Path::new("/x/A.AppImage")),
            Path::new("/m/release"),
        )
        .unwrap();
        let v: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(dir.join(FILE)).unwrap()).unwrap();
        assert_eq!(v["kind"], "appimage");
        assert_eq!(v["shell_pid"], std::process::id());
        assert_eq!(v["release_dir"], "/m/release");
        assert_eq!(v["exe"], "/x/A.AppImage");
        assert!(!dir.join(format!("{FILE}.tmp")).exists());
        let _ = fs::remove_dir_all(&dir);
    }
}

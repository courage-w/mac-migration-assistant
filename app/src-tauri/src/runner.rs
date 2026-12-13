//! Starts migrate.sh or migrate.ps1 with MIGRATE_UI=1 and turns its output
//! into events. Kept free of Tauri so the tests can drive the real scripts.

use crate::protocol::{parse_line, Event, Flavor};
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::thread;

pub fn flavor() -> Flavor {
    if cfg!(windows) {
        Flavor::Ps
    } else {
        Flavor::Sh
    }
}

/// The command for one run. `scripts` holds migrate.sh, migrate.ps1, Migrate.cmd and apps.tsv.
pub fn command(scripts: &Path, args: &[String], extra_env: &[(String, String)]) -> Command {
    let mut c = if cfg!(windows) {
        let mut c = Command::new("powershell.exe");
        c.args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
        ]);
        c.arg(scripts.join("migrate.ps1"));
        c
    } else {
        let mut c = Command::new("/bin/bash");
        c.arg(scripts.join("migrate.sh"));
        c
    };
    c.args(args).env("MIGRATE_UI", "1").env("NO_COLOR", "1");
    for (k, v) in extra_env {
        c.env(k, v);
    }
    if cfg!(target_os = "macos") {
        // Apps opened from Finder get a bare PATH; Homebrew's git, code and brew live here.
        let path = std::env::var("PATH").unwrap_or_default();
        c.env("PATH", format!("/opt/homebrew/bin:/usr/local/bin:{path}"));
    }
    c.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // Own process group, so Cancel stops tar, ssh and the rest along with bash.
        c.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        c.creation_flags(CREATE_NO_WINDOW);
    }
    c
}

/// Read a pipe line by line, tolerating bytes that aren't UTF-8 (old Windows code pages).
fn pump<R: Read + Send + 'static>(r: R, tx: mpsc::Sender<Event>) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let mut rd = BufReader::new(r);
        let mut buf = Vec::new();
        loop {
            buf.clear();
            match rd.read_until(b'\n', &mut buf) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    let line = String::from_utf8_lossy(&buf);
                    let ev = parse_line(&line);
                    if matches!(&ev, Event::Raw { text } if text.trim().is_empty()) {
                        continue;
                    }
                    if tx.send(ev).is_err() {
                        break;
                    }
                }
            }
        }
    })
}

/// Spawn the command; events arrive on the returned receiver until both pipes close.
pub fn spawn(mut cmd: Command) -> std::io::Result<(Child, mpsc::Receiver<Event>)> {
    let mut child = cmd.spawn()?;
    let (tx, rx) = mpsc::channel();
    let out = child.stdout.take().expect("piped stdout");
    let err = child.stderr.take().expect("piped stderr");
    pump(out, tx.clone());
    pump(err, tx);
    Ok((child, rx))
}

/// Stop a run and everything it started.
pub fn kill_tree(pid: u32) {
    #[cfg(unix)]
    unsafe {
        let pg = -(pid as i32);
        libc::kill(pg, libc::SIGTERM);
        thread::sleep(std::time::Duration::from_millis(400));
        libc::kill(pg, libc::SIGKILL);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let _ = Command::new("taskkill")
            .args(["/PID", &pid.to_string(), "/T", "/F"])
            .creation_flags(0x0800_0000)
            .status();
    }
}

/// Where the scripts are: bundled resources, or the repository when developing.
pub fn scripts_dir(resource_dir: Option<PathBuf>) -> Option<PathBuf> {
    let mut candidates = vec![];
    if let Some(d) = std::env::var_os("MMA_SCRIPTS_DIR") {
        candidates.push(PathBuf::from(d));
    }
    if let Some(r) = resource_dir {
        candidates.push(r.join("scripts"));
    }
    if cfg!(debug_assertions) {
        // Developing: the scripts at the top of the repository.
        candidates.push(
            PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("..")
                .join(".."),
        );
    }
    candidates
        .into_iter()
        .find(|d| d.join("migrate.sh").is_file() && d.join("migrate.ps1").is_file())
        .map(plain_path)
}

/// Windows hands out resource folders as `\\?\C:\...`; Windows PowerShell 5.1's
/// Join-Path can't take a drive from that form, so give scripts the ordinary path.
pub fn plain_path(p: PathBuf) -> PathBuf {
    let s = p.to_string_lossy();
    if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
        PathBuf::from(format!(r"\\{rest}"))
    } else if let Some(rest) = s.strip_prefix(r"\\?\") {
        PathBuf::from(rest)
    } else {
        p
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn plain_path_drops_the_long_path_prefix() {
        assert_eq!(
            plain_path(r"\\?\D:\a\scripts".into()),
            PathBuf::from(r"D:\a\scripts")
        );
        assert_eq!(
            plain_path(r"\\?\UNC\srv\share\x".into()),
            PathBuf::from(r"\\srv\share\x")
        );
        assert_eq!(plain_path("/usr/lib/x".into()), PathBuf::from("/usr/lib/x"));
    }

    use super::*;
    use crate::protocol::{backup_args, BackupOpts};
    use std::fs;

    fn repo() -> PathBuf {
        scripts_dir(None).expect("scripts in the repository")
    }

    /// Runs the real script for this OS against a made-up home and checks the events.
    #[test]
    fn a_real_scan_reports_items() {
        let t = tempfile::tempdir().unwrap();
        let home = t.path().join("home");
        fs::create_dir_all(home.join(".ssh")).unwrap();
        fs::write(home.join(".ssh").join("id_ed25519"), "key").unwrap();
        fs::write(home.join(".gitconfig"), "[user]\n\tname = t\n").unwrap();
        let o = BackupOpts {
            out: t.path().join("bak").display().to_string(),
            dry_run: true,
            ..Default::default()
        };
        let args = backup_args(&o, flavor()).unwrap();
        let h = home.display().to_string();
        let mut env = vec![("HOME".to_string(), h.clone())];
        if cfg!(windows) {
            env.push(("MIGRATE_OS".into(), "windows".into()));
            env.push(("USERPROFILE".into(), h.clone()));
            env.push(("APPDATA".into(), format!("{h}\\AppData\\Roaming")));
            env.push(("LOCALAPPDATA".into(), format!("{h}\\AppData\\Local")));
        }
        let (mut child, rx) = spawn(command(&repo(), &args, &env)).unwrap();
        let events: Vec<Event> = rx.iter().collect();
        assert!(child.wait().unwrap().success(), "{events:?}");
        assert!(events.iter().any(|e| matches!(e, Event::Step { .. })));
        assert!(
            events
                .iter()
                .any(|e| matches!(e, Event::Item { hint, .. } if hint == "ssh")),
            "{events:?}"
        );
        assert!(events.iter().any(|e| matches!(e, Event::Item { hint, bytes, .. } if hint == "dotfiles" && *bytes < 1_000_000)));
        assert!(!t.path().join("bak").exists(), "a scan writes nothing");
    }

    #[cfg(unix)]
    #[test]
    fn cancel_stops_the_whole_group() {
        let mut c = Command::new("/bin/sh");
        c.args(["-c", "sleep 30 & sleep 30; wait"])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        use std::os::unix::process::CommandExt;
        c.process_group(0);
        let (mut child, _rx) = spawn(c).unwrap();
        let start = std::time::Instant::now();
        kill_tree(child.id());
        child.wait().unwrap();
        assert!(start.elapsed().as_secs() < 5);
    }
}

//! Lets ssh ask the person at the window for a password or a host-key answer.
//!
//! When the app pulls a backup over SSH it sets SSH_ASKPASS to its own
//! executable and MMA_ASKPASS_DIR to a fresh folder only this user can read.
//! ssh then runs `<app> "<prompt>"`; `helper()` writes the prompt to
//! req-<pid>.txt in that folder and waits for ans-<pid>.txt, which the window
//! writes once the person answers. Nothing is kept: each answer file is
//! deleted as soon as it's read, and the folder when the run ends.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

pub const DIR_VAR: &str = "MMA_ASKPASS_DIR";
const CANCEL: &str = "\u{0}cancel";

/// If this process was started by ssh as the askpass helper, answer and
/// return the exit code; otherwise None and the app starts normally.
pub fn helper() -> Option<i32> {
    let dir = std::env::var_os(DIR_VAR)?;
    let prompt = std::env::args().nth(1).unwrap_or_default();
    Some(ask(Path::new(&dir), &prompt, Duration::from_secs(600)))
}

fn ask(dir: &Path, prompt: &str, timeout: Duration) -> i32 {
    if !dir.is_dir() {
        return 1;
    }
    let id = std::process::id();
    if write_private(&dir.join(format!("req-{id}.txt")), prompt).is_err() {
        return 1;
    }
    let ans = dir.join(format!("ans-{id}.txt"));
    let start = Instant::now();
    while start.elapsed() < timeout {
        if let Ok(a) = fs::read_to_string(&ans) {
            let _ = fs::remove_file(&ans);
            if a == CANCEL {
                return 1;
            }
            println!("{a}");
            return 0;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let _ = fs::remove_file(dir.join(format!("req-{id}.txt")));
    1
}

/// Write via a temp file and rename, so the reader never sees half a file.
pub fn write_private(path: &Path, text: &str) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    {
        let mut o = fs::OpenOptions::new();
        o.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            o.mode(0o600);
        }
        let mut f = o.open(&tmp)?;
        f.write_all(text.as_bytes())?;
    }
    fs::rename(&tmp, path)
}

/// A new folder for one run's questions, readable only by this user.
pub fn new_dir() -> std::io::Result<PathBuf> {
    let base = std::env::temp_dir();
    for n in 0..100u32 {
        let d = base.join(format!("mma-askpass-{}-{n}", std::process::id()));
        #[cfg_attr(not(unix), allow(unused_mut))]
        let mut b = fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            b.mode(0o700);
        }
        match b.create(&d) {
            Ok(()) => return Ok(d),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::other(
        "couldn't create a private folder for SSH questions",
    ))
}

/// Questions waiting in the folder: (id, prompt).
pub fn pending(dir: &Path) -> Vec<(String, String)> {
    let mut out = vec![];
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if let Some(id) = name
                .strip_prefix("req-")
                .and_then(|n| n.strip_suffix(".txt"))
            {
                if id.chars().all(|c| c.is_ascii_digit()) {
                    if let Ok(p) = fs::read_to_string(e.path()) {
                        let _ = fs::remove_file(e.path());
                        out.push((id.to_string(), p));
                    }
                }
            }
        }
    }
    out
}

/// The window's answer; None cancels.
pub fn answer(dir: &Path, id: &str, text: Option<&str>) -> std::io::Result<()> {
    if id.is_empty() || !id.chars().all(|c| c.is_ascii_digit()) {
        return Err(std::io::Error::other("bad question id"));
    }
    write_private(&dir.join(format!("ans-{id}.txt")), text.unwrap_or(CANCEL))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_question_round_trips() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path().to_path_buf();
        let asker = std::thread::spawn({
            let dir = dir.clone();
            move || ask(&dir, "me@old's password: ", Duration::from_secs(5))
        });
        let mut got = vec![];
        for _ in 0..50 {
            got = pending(&dir);
            if !got.is_empty() {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].1, "me@old's password: ");
        answer(&dir, &got[0].0, Some("hunter2")).unwrap();
        assert_eq!(asker.join().unwrap(), 0);
        assert_eq!(
            fs::read_dir(&dir).unwrap().count(),
            0,
            "nothing left behind"
        );
    }

    #[test]
    fn cancelling_fails_the_prompt() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path().to_path_buf();
        let asker = std::thread::spawn({
            let dir = dir.clone();
            move || ask(&dir, "Password:", Duration::from_secs(5))
        });
        let id = loop {
            if let Some((id, _)) = pending(&dir).pop() {
                break id;
            }
            std::thread::sleep(Duration::from_millis(20));
        };
        answer(&dir, &id, None).unwrap();
        assert_eq!(asker.join().unwrap(), 1);
    }

    #[test]
    fn refuses_odd_ids() {
        let d = tempfile::tempdir().unwrap();
        assert!(answer(d.path(), "../x", Some("a")).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn the_folder_is_private() {
        use std::os::unix::fs::PermissionsExt;
        let d = new_dir().unwrap();
        assert_eq!(
            fs::metadata(&d).unwrap().permissions().mode() & 0o777,
            0o700
        );
        fs::remove_dir(d).unwrap();
    }
}

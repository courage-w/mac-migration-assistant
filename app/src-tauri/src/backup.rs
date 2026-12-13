//! Reads a backup folder the way the scripts write it (restore-map.tsv,
//! source-os.txt, transfer-size.txt ...), and finds backups on this computer
//! and its drives, so the window can show what's in one before restoring.

use serde::Serialize;
use std::fs;
use std::path::{Path, PathBuf};

pub const CATEGORIES: [(&str, &str); 5] = [
    ("Configs", "Settings and keys"),
    ("Projects", "Code projects"),
    ("Browser_Profiles", "Browsers"),
    ("Media_Docs", "Files and media"),
    ("Game_Saves", "Game saves"),
];

#[derive(Serialize, Debug, PartialEq, Eq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Category {
    pub key: String,
    pub label: String,
    pub count: usize,
    pub items: Vec<String>,
}

#[derive(Serialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
pub struct BackupInfo {
    pub dir: String,
    /// windows, mac or linux. Backups from the old Windows app have no source-os.txt: windows.
    pub source_os: String,
    pub source_home: Option<String>,
    pub bytes: Option<u64>,
    pub categories: Vec<Category>,
    pub has_checksums: bool,
    pub has_apps: bool,
    /// A restore already started from this folder; running again resumes it.
    pub started: bool,
    pub portability_issues: usize,
}

fn read_trim(p: &Path) -> Option<String> {
    fs::read_to_string(p)
        .ok()
        .map(|s| s.trim().trim_start_matches('\u{feff}').to_string())
        .filter(|s| !s.is_empty())
}

/// The folder itself if it's a backup, or a migration_backup folder inside it.
pub fn resolve(dir: &Path) -> Option<PathBuf> {
    if dir.join("restore-map.tsv").is_file() {
        return Some(dir.to_path_buf());
    }
    let inner = dir.join("migration_backup");
    inner.join("restore-map.tsv").is_file().then_some(inner)
}

pub fn read(dir: &Path) -> Result<BackupInfo, String> {
    let dir = resolve(dir).ok_or_else(|| {
        format!("{} isn't a backup. Choose the folder that has restore-map.tsv in it (usually called migration_backup).", dir.display())
    })?;
    let map = fs::read_to_string(dir.join("restore-map.tsv"))
        .map_err(|e| format!("Couldn't read the backup: {e}"))?;
    let mut categories: Vec<Category> = CATEGORIES
        .iter()
        .map(|(k, l)| Category {
            key: k.to_string(),
            label: l.to_string(),
            count: 0,
            items: vec![],
        })
        .collect();
    for line in map.lines() {
        let f: Vec<&str> = line.trim_end_matches('\r').split('\t').collect();
        if f.len() < 3 || f[0].is_empty() {
            continue;
        }
        let top = f[1].split('/').next().unwrap_or("");
        if let Some(c) = categories.iter_mut().find(|c| c.key == top) {
            c.count += 1;
            c.items.push(f[2].to_string());
        }
    }
    categories.retain(|c| c.count > 0);
    let source_os = match read_trim(&dir.join("source-os.txt")).as_deref() {
        Some("mac") => "mac",
        Some("linux") => "linux",
        _ => "windows",
    }
    .to_string();
    let manifests = dir.join("Configs").join("manifests");
    let has_apps = [
        "winget.json",
        "brew.txt",
        "flatpak.txt",
        "snap.txt",
        "linux-packages.txt",
    ]
    .iter()
    .any(|f| manifests.join(f).is_file());
    let portability_issues = fs::read_to_string(dir.join("portability.tsv"))
        .map(|s| s.lines().filter(|l| !l.trim().is_empty()).count())
        .unwrap_or(0);
    Ok(BackupInfo {
        dir: dir.display().to_string(),
        source_os,
        source_home: read_trim(&dir.join("source-home.txt")),
        bytes: read_trim(&dir.join("transfer-size.txt")).and_then(|s| s.parse().ok()),
        categories,
        has_checksums: dir.join("MANIFEST.sha256").is_file(),
        has_apps,
        started: dir.join(".restore-state").is_file(),
        portability_issues,
    })
}

#[derive(Serialize, Debug, Clone, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Found {
    pub dir: String,
    pub source_os: String,
    /// Where it is, in words: "your home folder", "USB drive Kingston"
    pub place: String,
}

/// Backups in the usual places: the home folder, Desktop, Downloads, and the
/// top of every mounted drive.
pub fn find(home: &Path) -> Vec<Found> {
    let mut spots: Vec<(PathBuf, String)> = vec![
        (home.to_path_buf(), "your home folder".into()),
        (home.join("Desktop"), "your Desktop".into()),
        (home.join("Downloads"), "your Downloads".into()),
    ];
    for (root, name) in drives() {
        spots.push((root, format!("drive {name}")));
    }
    let mut out: Vec<Found> = vec![];
    for (spot, place) in spots {
        if let Some(d) = resolve(&spot) {
            let dir = d.display().to_string();
            if out.iter().any(|f| f.dir == dir) {
                continue;
            }
            let source_os = read(&d)
                .map(|i| i.source_os)
                .unwrap_or_else(|_| "windows".into());
            out.push(Found {
                dir,
                source_os,
                place,
            });
        }
    }
    out
}

#[cfg(unix)]
fn list_dirs(p: &Path) -> Vec<PathBuf> {
    fs::read_dir(p)
        .map(|r| {
            r.flatten()
                .map(|e| e.path())
                .filter(|p| p.is_dir())
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(unix)]
fn name_of(p: &Path) -> String {
    p.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| p.display().to_string())
}

#[cfg(target_os = "macos")]
fn drives() -> Vec<(PathBuf, String)> {
    list_dirs(Path::new("/Volumes"))
        .into_iter()
        .filter(|p| p.read_link().is_err())
        .map(|p| (p.clone(), name_of(&p)))
        .collect()
}

#[cfg(all(unix, not(target_os = "macos")))]
fn drives() -> Vec<(PathBuf, String)> {
    let user = std::env::var("USER").unwrap_or_default();
    let mut roots = vec![];
    for base in [
        format!("/media/{user}"),
        format!("/run/media/{user}"),
        "/media".into(),
        "/mnt".into(),
    ] {
        for p in list_dirs(Path::new(&base)) {
            if !roots.iter().any(|(r, _): &(PathBuf, String)| r == &p) {
                roots.push((p.clone(), name_of(&p)));
            }
        }
    }
    roots
}

#[cfg(windows)]
fn drives() -> Vec<(PathBuf, String)> {
    let sys = std::env::var("SystemDrive")
        .unwrap_or_else(|_| "C:".into())
        .to_uppercase();
    (b'A'..=b'Z')
        .map(|c| format!("{}:", c as char))
        .filter(|d| *d != sys)
        .map(|d| PathBuf::from(format!("{d}\\")))
        .filter(|p| p.is_dir())
        .map(|p| {
            let n = p.display().to_string().trim_end_matches('\\').to_string();
            (p, n)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn backup(dir: &Path, os: Option<&str>, map: &str) {
        fs::create_dir_all(dir.join("Configs/manifests")).unwrap();
        fs::write(dir.join("restore-map.tsv"), map).unwrap();
        if let Some(os) = os {
            fs::write(dir.join("source-os.txt"), format!("{os}\n")).unwrap();
        }
    }

    #[test]
    fn reads_categories_and_metadata() {
        let t = tempfile::tempdir().unwrap();
        backup(
            t.path(),
            Some("mac"),
            "ssh\tConfigs/ssh\tSSH keys and config\t/Users/a/.ssh\r\nprojects\tProjects/app\tapp\t/Users/a/code/app\r\nprojects\tProjects/web\tweb\t/x\n\n",
        );
        fs::write(t.path().join("transfer-size.txt"), "12345\n").unwrap();
        fs::write(t.path().join("source-home.txt"), "/Users/a\n").unwrap();
        fs::write(t.path().join("Configs/manifests/brew.txt"), "brew git\n").unwrap();
        fs::write(
            t.path().join("portability.tsv"),
            "case-collision\tProjects/app/A\ncase-collision\tProjects/app/a\n",
        )
        .unwrap();
        let i = read(t.path()).unwrap();
        assert_eq!(i.source_os, "mac");
        assert_eq!(i.bytes, Some(12345));
        assert_eq!(i.source_home.as_deref(), Some("/Users/a"));
        assert!(i.has_apps && !i.has_checksums && !i.started);
        assert_eq!(i.portability_issues, 2);
        assert_eq!(i.categories.len(), 2);
        assert_eq!(
            i.categories[0],
            Category {
                key: "Configs".into(),
                label: "Settings and keys".into(),
                count: 1,
                items: vec!["SSH keys and config".into()]
            }
        );
        assert_eq!(i.categories[1].count, 2);
    }

    #[test]
    fn old_backups_without_source_os_are_from_windows() {
        let t = tempfile::tempdir().unwrap();
        backup(
            t.path(),
            None,
            "ssh\tConfigs/ssh\tSSH\tC:\\Users\\a\\.ssh\n",
        );
        assert_eq!(read(t.path()).unwrap().source_os, "windows");
    }

    #[test]
    fn finds_a_backup_one_level_down_and_refuses_other_folders() {
        let t = tempfile::tempdir().unwrap();
        backup(
            &t.path().join("migration_backup"),
            Some("linux"),
            "ssh\tConfigs/ssh\tSSH\t/h/.ssh\n",
        );
        let i = read(t.path()).unwrap();
        assert!(i.dir.ends_with("migration_backup"));
        let other = tempfile::tempdir().unwrap();
        assert!(read(other.path()).unwrap_err().contains("isn't a backup"));
    }

    #[test]
    fn find_looks_in_the_home_folder() {
        let t = tempfile::tempdir().unwrap();
        backup(
            &t.path().join("migration_backup"),
            Some("linux"),
            "ssh\tConfigs/ssh\tSSH\t/h/.ssh\n",
        );
        let f = find(t.path());
        assert_eq!(f[0].source_os, "linux");
        assert_eq!(f[0].place, "your home folder");
    }
}

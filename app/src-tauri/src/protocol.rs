//! The line protocol the scripts speak when MIGRATE_UI=1, and the command
//! lines the app builds for them. Pure functions, so they're unit-tested here.

use serde::{Deserialize, Serialize};

/// One line of script output.
#[derive(Serialize, Debug, PartialEq, Eq, Clone)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum Event {
    Step {
        text: String,
    },
    Ok {
        text: String,
    },
    Info {
        text: String,
    },
    Warn {
        text: String,
    },
    Fail {
        text: String,
    },
    Die {
        text: String,
    },
    Next {
        text: String,
    },
    Item {
        hint: String,
        category: String,
        label: String,
        bytes: u64,
        src: String,
    },
    Progress {
        done: u64,
        total: u64,
        label: String,
    },
    Result {
        key: String,
        value: String,
    },
    /// Anything else: tool output, ssh messages, a line from an older script.
    Raw {
        text: String,
    },
}

pub fn parse_line(line: &str) -> Event {
    let line = line.trim_end_matches(['\r', '\n']);
    let raw = || Event::Raw {
        text: line.to_string(),
    };
    let Some(rest) = line.strip_prefix("@mma\t") else {
        return raw();
    };
    let f: Vec<&str> = rest.split('\t').collect();
    let text = || f.get(1..).map(|t| t.join("\t")).unwrap_or_default();
    let num = |i: usize| f.get(i).and_then(|v| v.trim().parse::<u64>().ok());
    match f[0] {
        "step" => Event::Step { text: text() },
        "ok" => Event::Ok { text: text() },
        "info" => Event::Info { text: text() },
        "warn" => Event::Warn { text: text() },
        "fail" => Event::Fail { text: text() },
        "die" => Event::Die { text: text() },
        "next" => Event::Next { text: text() },
        "item" if f.len() >= 6 => Event::Item {
            hint: f[1].into(),
            category: f[2].into(),
            label: f[3].into(),
            bytes: num(4).unwrap_or(0),
            src: f[5..].join("\t"),
        },
        "progress" if f.len() >= 3 => match (num(1), num(2)) {
            (Some(done), Some(total)) => Event::Progress {
                done,
                total,
                label: f.get(3..).map(|t| t.join("\t")).unwrap_or_default(),
            },
            _ => raw(),
        },
        "result" if f.len() >= 3 => Event::Result {
            key: f[1].into(),
            value: f[2..].join("\t"),
        },
        _ => raw(),
    }
}

/// Which script runs on this OS.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Flavor {
    /// migrate.sh: --long-options
    Sh,
    /// migrate.ps1: -PascalCase switches
    Ps,
}

impl Flavor {
    fn flag(self, sh: &str, ps: &str) -> String {
        match self {
            Flavor::Sh => sh.to_string(),
            Flavor::Ps => ps.to_string(),
        }
    }
}

#[derive(Deserialize, Debug, Default, Clone)]
#[serde(rename_all = "camelCase", default)]
pub struct BackupOpts {
    pub out: String,
    pub projects: Vec<String>,
    pub only: Vec<String>,
    pub dry_run: bool,
    pub replace: bool,
}

#[derive(Deserialize, Debug, Clone)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum Source {
    Folder {
        dir: String,
    },
    Pull {
        target: String,
        remote: String,
        into: Option<String>,
    },
}

#[derive(Deserialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
pub struct RestoreOpts {
    pub source: Source,
    #[serde(default)]
    pub only: Vec<String>,
    #[serde(default)]
    pub copy: bool,
    #[serde(default)]
    pub dry_run: bool,
    #[serde(default)]
    pub skip_verify: bool,
    #[serde(default)]
    pub verify_only: bool,
    #[serde(default)]
    pub projects_dir: Option<String>,
}

fn check_names(only: &[String]) -> Result<String, String> {
    for o in only {
        if o.is_empty()
            || !o
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
        {
            return Err(format!("Not a category or item type: {o}"));
        }
    }
    Ok(only.join(","))
}

fn check_path(what: &str, p: &str) -> Result<(), String> {
    if p.trim().is_empty() {
        return Err(format!("Choose {what}."));
    }
    // A leading dash would be read as an option by the script.
    if p.starts_with('-') {
        return Err(format!("{what} can't start with a dash."));
    }
    Ok(())
}

pub fn backup_args(o: &BackupOpts, fl: Flavor) -> Result<Vec<String>, String> {
    check_path("where to save the backup", &o.out)?;
    let mut a = vec![
        "backup".to_string(),
        fl.flag("--out", "-Out"),
        o.out.clone(),
        fl.flag("--yes", "-Yes"),
    ];
    let projects: Vec<&String> = o.projects.iter().filter(|p| !p.trim().is_empty()).collect();
    if !projects.is_empty() {
        for p in &projects {
            check_path("a projects folder", p)?;
            if p.contains(',') {
                return Err(format!("Folder names with commas can't be added: {p}"));
            }
        }
        a.push(fl.flag("--projects", "-Projects"));
        a.push(
            projects
                .iter()
                .map(|p| p.as_str())
                .collect::<Vec<_>>()
                .join(","),
        );
    }
    if !o.only.is_empty() {
        a.push(fl.flag("--only", "-Only"));
        a.push(check_names(&o.only)?);
    }
    if o.dry_run {
        a.push(fl.flag("--dry-run", "-DryRun"));
    }
    if o.replace {
        a.push(fl.flag("--replace", "-Replace"));
    }
    Ok(a)
}

/// user@host, or host. No spaces, nothing ssh could read as an option.
pub fn check_target(t: &str) -> Result<(), String> {
    let t = t.trim();
    if t.is_empty() {
        return Err("Enter the old computer's address, like you@old-mac.local.".into());
    }
    if t.starts_with('-') || t.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("That address isn't valid. Use user@host, like you@old-mac.local.".into());
    }
    Ok(())
}

pub fn restore_args(o: &RestoreOpts, fl: Flavor) -> Result<Vec<String>, String> {
    let mut a = vec!["restore".to_string()];
    match &o.source {
        Source::Folder { dir } => {
            check_path("a backup folder", dir)?;
            a.push(fl.flag("--dir", "-Dir"));
            a.push(dir.clone());
        }
        Source::Pull {
            target,
            remote,
            into,
        } => {
            check_target(target)?;
            check_path("the backup folder on the old computer", remote)?;
            a.push(fl.flag("--pull", "-Pull"));
            a.push(target.trim().to_string());
            a.push(fl.flag("--remote", "-Remote"));
            a.push(remote.clone());
            if let Some(i) = into.as_ref().filter(|i| !i.trim().is_empty()) {
                check_path("where to download it", i)?;
                a.push(fl.flag("--into", "-Into"));
                a.push(i.clone());
            }
        }
    }
    a.push(fl.flag("--yes", "-Yes"));
    if !o.only.is_empty() {
        a.push(fl.flag("--only", "-Only"));
        a.push(check_names(&o.only)?);
    }
    if o.copy {
        a.push(fl.flag("--copy", "-Copy"));
    }
    if o.verify_only {
        a.push(fl.flag("--verify-only", "-VerifyOnly"));
    } else if o.skip_verify {
        a.push(fl.flag("--skip-verify", "-SkipVerify"));
    }
    if o.dry_run {
        a.push(fl.flag("--dry-run", "-DryRun"));
    }
    if let Some(p) = o.projects_dir.as_ref().filter(|p| !p.trim().is_empty()) {
        check_path("a projects folder", p)?;
        a.push(fl.flag("--projects-dir", "-ProjectsDir"));
        a.push(p.clone());
    }
    Ok(a)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_messages() {
        assert_eq!(
            parse_line("@mma\tstep\tCopying about 3 GB\n"),
            Event::Step {
                text: "Copying about 3 GB".into()
            }
        );
        assert_eq!(
            parse_line("@mma\twarn\tsomething\r\n"),
            Event::Warn {
                text: "something".into()
            }
        );
        assert_eq!(
            parse_line("@mma\tnext\tInstall Git"),
            Event::Next {
                text: "Install Git".into()
            }
        );
    }

    #[test]
    fn parses_items_progress_results() {
        assert_eq!(
            parse_line("@mma\titem\tssh\tConfigs\tSSH keys and config\t8192\t/home/a/.ssh"),
            Event::Item {
                hint: "ssh".into(),
                category: "Configs".into(),
                label: "SSH keys and config".into(),
                bytes: 8192,
                src: "/home/a/.ssh".into()
            }
        );
        assert_eq!(
            parse_line("@mma\tprogress\t3\t10\trepo1"),
            Event::Progress {
                done: 3,
                total: 10,
                label: "repo1".into()
            }
        );
        assert_eq!(
            parse_line("@mma\tresult\tbackup\tC:\\Users\\a\\migration_backup"),
            Event::Result {
                key: "backup".into(),
                value: "C:\\Users\\a\\migration_backup".into()
            }
        );
    }

    #[test]
    fn anything_else_is_raw() {
        for l in [
            "plain text",
            "@mma",
            "@mma\titem\tshort",
            "@mma\tprogress\tx\ty",
            "@mma\tunknown\tx",
            "@mmax\tok\ty",
        ] {
            assert!(matches!(parse_line(l), Event::Raw { .. }), "{l}");
        }
    }

    #[test]
    fn builds_backup_args_for_both_scripts() {
        let o = BackupOpts {
            out: "/tmp/b k".into(),
            projects: vec!["/x".into(), " ".into()],
            only: vec!["Configs".into(), "Projects".into()],
            dry_run: true,
            replace: true,
        };
        assert_eq!(
            backup_args(&o, Flavor::Sh).unwrap(),
            [
                "backup",
                "--out",
                "/tmp/b k",
                "--yes",
                "--projects",
                "/x",
                "--only",
                "Configs,Projects",
                "--dry-run",
                "--replace"
            ]
        );
        assert_eq!(
            backup_args(&o, Flavor::Ps).unwrap(),
            [
                "backup",
                "-Out",
                "/tmp/b k",
                "-Yes",
                "-Projects",
                "/x",
                "-Only",
                "Configs,Projects",
                "-DryRun",
                "-Replace"
            ]
        );
    }

    #[test]
    fn refuses_bad_backup_input() {
        let mut o = BackupOpts {
            out: "".into(),
            ..Default::default()
        };
        assert!(backup_args(&o, Flavor::Sh).is_err());
        o.out = "-rf".into();
        assert!(backup_args(&o, Flavor::Sh).is_err());
        o.out = "/ok".into();
        o.only = vec!["ssh;rm".into()];
        assert!(backup_args(&o, Flavor::Sh).is_err());
        o.only = vec![];
        o.projects = vec!["/a,b".into()];
        assert!(backup_args(&o, Flavor::Sh).is_err());
    }

    #[test]
    fn builds_restore_args() {
        let o = RestoreOpts {
            source: Source::Folder {
                dir: "D:\\migration_backup".into(),
            },
            only: vec!["Configs".into(), "apps".into()],
            copy: true,
            dry_run: false,
            skip_verify: false,
            verify_only: false,
            projects_dir: None,
        };
        assert_eq!(
            restore_args(&o, Flavor::Ps).unwrap(),
            [
                "restore",
                "-Dir",
                "D:\\migration_backup",
                "-Yes",
                "-Only",
                "Configs,apps",
                "-Copy"
            ]
        );
        let p = RestoreOpts {
            source: Source::Pull {
                target: " me@old.local ".into(),
                remote: "/Users/me/migration_backup".into(),
                into: None,
            },
            only: vec![],
            copy: false,
            dry_run: true,
            skip_verify: false,
            verify_only: false,
            projects_dir: Some("/home/me/code".into()),
        };
        assert_eq!(
            restore_args(&p, Flavor::Sh).unwrap(),
            [
                "restore",
                "--pull",
                "me@old.local",
                "--remote",
                "/Users/me/migration_backup",
                "--yes",
                "--dry-run",
                "--projects-dir",
                "/home/me/code"
            ]
        );
    }

    #[test]
    fn refuses_ssh_option_injection() {
        for t in ["-oProxyCommand=sh", "me @host", "", "a\nb"] {
            assert!(check_target(t).is_err(), "{t:?}");
        }
        assert!(check_target("me@old-mac.local").is_ok());
    }

    #[test]
    fn verify_only_wins_over_skip_verify() {
        let o = RestoreOpts {
            source: Source::Folder { dir: "/b".into() },
            only: vec![],
            copy: false,
            dry_run: false,
            skip_verify: true,
            verify_only: true,
            projects_dir: None,
        };
        let a = restore_args(&o, Flavor::Sh).unwrap();
        assert!(
            a.contains(&"--verify-only".to_string()) && !a.contains(&"--skip-verify".to_string())
        );
    }
}

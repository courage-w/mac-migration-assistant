//! Migration Assistant's window. The scripts do the migrating; this runs them
//! with MIGRATE_UI=1, shows their events, and asks the questions they would
//! have asked in a terminal.

pub mod askpass;
pub mod backup;
pub mod protocol;
pub mod runner;

use protocol::{backup_args, restore_args, BackupOpts, Event, RestoreOpts, Source};
use serde::Serialize;
use std::path::{Path, PathBuf};
use std::sync::{mpsc::RecvTimeoutError, Arc, Mutex};
use std::time::Duration;
use tauri::{AppHandle, Emitter, Manager, State, WindowEvent};
use tauri_plugin_opener::OpenerExt;

#[derive(Default)]
struct Run {
    pid: Option<u32>,
    cancelled: bool,
    askpass: Option<PathBuf>,
    /// Paths the window may open: the ones runs reported and backups it read.
    openable: Vec<PathBuf>,
}

#[derive(Default, Clone)]
struct AppState(Arc<Mutex<Run>>);

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct EnvInfo {
    os: &'static str,
    home: String,
    default_out: String,
    version: &'static str,
    scripts_found: bool,
    /// MMA_SMOKE=1: the window checks itself (scan through the real scripts) and quits.
    smoke: bool,
}

#[derive(Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct Exit {
    code: Option<i32>,
    cancelled: bool,
}

#[derive(Serialize, Clone)]
struct Question {
    id: String,
    prompt: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PathState {
    exists: bool,
    is_backup: bool,
    empty: bool,
    /// False for a folder this account isn't allowed to open, e.g. one another
    /// program made with its own permissions.
    readable: bool,
}

fn this_os() -> &'static str {
    if cfg!(windows) {
        "windows"
    } else if cfg!(target_os = "macos") {
        "mac"
    } else {
        "linux"
    }
}

/// The home folder the scripts will use: they read USERPROFILE on Windows and
/// HOME elsewhere, so the window follows the same variable.
fn home(app: &AppHandle) -> PathBuf {
    let var = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    std::env::var_os(var)
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| app.path().home_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."))
}

#[tauri::command]
fn env_info(app: AppHandle, state: State<AppState>) -> EnvInfo {
    let h = home(&app);
    let out = h.join("migration_backup");
    state.0.lock().unwrap().openable.push(out.clone());
    EnvInfo {
        os: this_os(),
        home: h.display().to_string(),
        default_out: out.display().to_string(),
        version: env!("CARGO_PKG_VERSION"),
        scripts_found: runner::scripts_dir(app.path().resource_dir().ok()).is_some(),
        smoke: smoke_mode(),
    }
}

#[tauri::command]
async fn find_backups(app: AppHandle) -> Vec<backup::Found> {
    backup::find(&home(&app))
}

#[tauri::command]
fn read_backup(dir: String, state: State<AppState>) -> Result<backup::BackupInfo, String> {
    let info = backup::read(Path::new(&dir))?;
    state
        .0
        .lock()
        .unwrap()
        .openable
        .push(PathBuf::from(&info.dir));
    Ok(info)
}

#[tauri::command]
fn path_state(path: String) -> PathState {
    path_state_of(Path::new(&path))
}

fn path_state_of(p: &Path) -> PathState {
    let listing = std::fs::read_dir(p);
    PathState {
        exists: p.exists(),
        is_backup: p.join("restore-map.tsv").is_file(),
        readable: listing.is_ok() || !p.is_dir(),
        // A folder it can't list isn't treated as empty: that's how a locked one got through.
        empty: match listing {
            Ok(mut r) => r.next().is_none(),
            Err(_) => !p.exists(),
        },
    }
}

fn start(
    app: AppHandle,
    state: &AppState,
    args: Vec<String>,
    with_askpass: bool,
) -> Result<(), String> {
    let mut run = state.0.lock().unwrap();
    if run.pid.is_some() {
        return Err("Something is already running.".into());
    }
    let scripts = runner::scripts_dir(app.path().resource_dir().ok())
        .ok_or("The migration scripts are missing from the app. Reinstall it.")?;
    let mut env = vec![];
    let mut ask_dir = None;
    if with_askpass {
        let d = askpass::new_dir().map_err(|e| e.to_string())?;
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        env.push(("SSH_ASKPASS".to_string(), exe.display().to_string()));
        env.push(("SSH_ASKPASS_REQUIRE".to_string(), "force".to_string()));
        if std::env::var_os("DISPLAY").is_none() {
            env.push(("DISPLAY".to_string(), "localhost:0".to_string()));
        }
        env.push((askpass::DIR_VAR.to_string(), d.display().to_string()));
        ask_dir = Some(d);
    }
    let (mut child, rx) = runner::spawn(runner::command(&scripts, &args, &env))
        .map_err(|e| format!("Couldn't start: {e}"))?;
    let pid = child.id();
    run.pid = Some(pid);
    run.cancelled = false;
    run.askpass = ask_dir.clone();
    drop(run);

    if let Some(dir) = ask_dir {
        let (app, st) = (app.clone(), state.clone());
        std::thread::spawn(move || {
            while st.0.lock().unwrap().pid == Some(pid) {
                for (id, prompt) in askpass::pending(&dir) {
                    let _ = app.emit("mma-askpass", Question { id, prompt });
                }
                std::thread::sleep(Duration::from_millis(150));
            }
        });
    }

    let st = state.clone();
    std::thread::spawn(move || {
        let mut exited_at = None;
        loop {
            match rx.recv_timeout(Duration::from_millis(100)) {
                Ok(ev) => {
                    if let Event::Result { value, .. } = &ev {
                        st.0.lock().unwrap().openable.push(PathBuf::from(value));
                    }
                    let _ = app.emit("mma-event", &ev);
                }
                Err(RecvTimeoutError::Disconnected) => break,
                Err(RecvTimeoutError::Timeout) => {
                    // A background ssh connection can hold the pipes open after the script ends.
                    if exited_at.is_none() && matches!(child.try_wait(), Ok(Some(_))) {
                        exited_at = Some(std::time::Instant::now());
                    }
                    if exited_at.is_some_and(|t| t.elapsed() > Duration::from_millis(500)) {
                        break;
                    }
                }
            }
        }
        let code = child.wait().ok().and_then(|s| s.code());
        let mut run = st.0.lock().unwrap();
        run.pid = None;
        if let Some(d) = run.askpass.take() {
            let _ = std::fs::remove_dir_all(d);
        }
        let _ = app.emit(
            "mma-exit",
            Exit {
                code,
                cancelled: run.cancelled,
            },
        );
    });
    Ok(())
}

#[tauri::command]
fn start_backup(app: AppHandle, state: State<AppState>, opts: BackupOpts) -> Result<(), String> {
    let args = backup_args(&opts, runner::flavor())?;
    start(app, &state, args, false)
}

#[tauri::command]
fn start_restore(app: AppHandle, state: State<AppState>, opts: RestoreOpts) -> Result<(), String> {
    let args = restore_args(&opts, runner::flavor())?;
    if let Source::Folder { dir } = &opts.source {
        state.0.lock().unwrap().openable.push(PathBuf::from(dir));
    }
    let pull = matches!(opts.source, Source::Pull { .. });
    start(app, &state, args, pull)
}

#[tauri::command]
fn cancel_run(state: State<AppState>) {
    let pid = {
        let mut run = state.0.lock().unwrap();
        run.cancelled = true;
        run.pid
    };
    if let Some(pid) = pid {
        runner::kill_tree(pid);
    }
}

#[tauri::command]
fn askpass_answer(
    state: State<AppState>,
    id: String,
    answer: Option<String>,
) -> Result<(), String> {
    let dir = state
        .0
        .lock()
        .unwrap()
        .askpass
        .clone()
        .ok_or("Nothing is asking.")?;
    askpass::answer(&dir, &id, answer.as_deref()).map_err(|e| e.to_string())
}

fn openable(state: &AppState, path: &str) -> Result<PathBuf, String> {
    let p = PathBuf::from(path);
    let ok = state
        .0
        .lock()
        .unwrap()
        .openable
        .iter()
        .any(|o| p == *o || p.starts_with(o));
    if ok && p.exists() {
        Ok(p)
    } else {
        Err(format!("Can't open {path}"))
    }
}

#[tauri::command]
fn open_path(app: AppHandle, state: State<AppState>, path: String) -> Result<(), String> {
    let p = openable(&state, &path)?;
    app.opener()
        .open_path(p.display().to_string(), None::<&str>)
        .map_err(|e| e.to_string())
}

#[tauri::command]
fn reveal_path(app: AppHandle, state: State<AppState>, path: String) -> Result<(), String> {
    let p = openable(&state, &path)?;
    app.opener()
        .reveal_item_in_dir(p)
        .map_err(|e| e.to_string())
}

fn smoke_mode() -> bool {
    std::env::var("MMA_SMOKE").is_ok_and(|v| v == "1")
}

/// End of a self-test run: print the verdict and exit with it.
#[tauri::command]
fn smoke_exit(app: AppHandle, ok: bool, detail: String) {
    if smoke_mode() {
        println!("smoke: {} {detail}", if ok { "ok" } else { "FAIL" });
        app.exit(if ok { 0 } else { 1 });
    }
}

#[tauri::command]
fn quit(app: AppHandle, state: State<AppState>) {
    if let Some(pid) = state.0.lock().unwrap().pid {
        runner::kill_tree(pid);
    }
    app.exit(0);
}

/// WebView2 browser arguments. Tauri's own defaults, plus anything a WebDriver
/// (msedgedriver) asks for: once an app sets its own arguments WebView2 ignores
/// WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS, so the window test could never attach.
#[cfg(windows)]
fn browser_args() -> String {
    let mut args = String::from(
        "--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection --autoplay-policy=no-user-gesture-required",
    );
    if let Ok(extra) = std::env::var("WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS") {
        if !extra.trim().is_empty() {
            args.push(' ');
            args.push_str(extra.trim());
        }
    }
    args
}

pub fn run() {
    let state = AppState::default();
    let st = state.clone();
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .manage(state)
        .setup(|app| {
            let conf = app.config().app.windows[0].clone();
            let builder = tauri::WebviewWindowBuilder::from_config(app.handle(), &conf)?;
            #[cfg(windows)]
            let builder = builder.additional_browser_args(&browser_args());
            builder.build()?;
            Ok(())
        })
        .on_window_event(move |w, e| {
            // Closing mid-run would leave half-moved files; let the window ask first.
            if let WindowEvent::CloseRequested { api, .. } = e {
                if st.0.lock().unwrap().pid.is_some() {
                    api.prevent_close();
                    let _ = w.emit("mma-close-requested", ());
                }
            }
        })
        .invoke_handler(tauri::generate_handler![
            env_info,
            find_backups,
            read_backup,
            path_state,
            start_backup,
            start_restore,
            cancel_run,
            askpass_answer,
            open_path,
            reveal_path,
            quit,
            smoke_exit
        ])
        .run(tauri::generate_context!())
        .expect("error while running Migration Assistant");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_missing_folder_is_empty_and_usable() {
        let t = tempfile::tempdir().unwrap();
        let s = path_state_of(&t.path().join("migration_backup"));
        assert!(!s.exists && s.empty && s.readable && !s.is_backup);
    }

    #[test]
    fn an_empty_folder_is_empty() {
        let t = tempfile::tempdir().unwrap();
        let s = path_state_of(t.path());
        assert!(s.exists && s.empty && s.readable);
    }

    #[cfg(unix)]
    #[test]
    fn a_folder_it_cant_open_is_neither_empty_nor_readable() {
        use std::os::unix::fs::PermissionsExt;
        let t = tempfile::tempdir().unwrap();
        let d = t.path().join("locked");
        std::fs::create_dir(&d).unwrap();
        std::fs::write(d.join("x"), "x").unwrap();
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o000)).unwrap();
        let can_still_read = std::fs::read_dir(&d).is_ok(); // root ignores permissions
        let s = path_state_of(&d);
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700)).unwrap();
        if !can_still_read {
            assert!(s.exists && !s.readable && !s.empty);
        }
    }
}

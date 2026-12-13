# Migration Assistant

Moves a developer's setup between Windows, macOS and Linux, in any direction: SSH and GPG keys, git and shell config, editor settings and extensions, code projects, Firefox profiles, browser bookmarks, fonts, documents and media, game saves, and a list of your apps matched to the new OS.

There are two scripts and one backup format. `migrate.sh` runs on macOS and Linux, `migrate.ps1` on Windows. Each one backs up the computer it runs on and restores a backup made by either of them. Every backup carries both scripts, so the new computer needs nothing but the backup folder.

Nothing on the new computer is overwritten. When a file already exists with different contents, the incoming copy lands beside it as `name (from Mac).ext`.

|  | to Windows | to macOS | to Linux |
|---|:-:|:-:|:-:|
| **from Windows** | ✓ | ✓ | ✓ |
| **from macOS** | ✓ | ✓ | ✓ |
| **from Linux** | ✓ | ✓ | ✓ |

## Quick start

**1. On the old computer**, download this repo and back up:

- Windows: double-click `Migrate.cmd` and choose 1.
- macOS or Linux: `bash migrate.sh backup`

The backup goes to `migration_backup` in your home folder.

**2. Move the backup** to the new computer: USB drive, network share, or pull it over SSH (below).

**3. On the new computer**, restore from inside the backup folder:

- Windows: double-click `Migrate.cmd` in the backup folder.
- macOS or Linux: `bash migrate.sh restore` in the backup folder.

Try `--dry-run` (`-DryRun` on Windows) first to see every move before it happens.

### Pulling over the network

From a Mac or Linux PC:

```bash
bash migrate.sh restore --pull you@old-pc.local --remote "C:/Users/you/migration_backup"
```

From Windows:

```powershell
powershell -ExecutionPolicy Bypass -File migrate.ps1 restore -Pull you@old-mac.local -Remote /Users/you/migration_backup
```

The old computer needs an SSH server: on Windows, OpenSSH Server (the backup prints the command to turn it on); on a Mac, System Settings › General › Sharing › Remote Login; on Linux, `openssh-server`.

## Desktop app

There's also an app with a window, for people who'd rather not open a terminal. It runs the same two scripts underneath, so backups made by the app and by the scripts are interchangeable.

Download it from [Releases](../../releases) (or the latest run of the **app** workflow under Actions):

| OS | File |
|---|---|
| Windows 10/11 | [Migration-Assistant-Windows-Setup.exe](https://github.com/courage-w/mac-migration-assistant/releases/latest/download/Migration-Assistant-Windows-Setup.exe) (installs for you only, no admin) or the [.msi](https://github.com/courage-w/mac-migration-assistant/releases/latest/download/Migration-Assistant-Windows.msi) |
| macOS 11+ | [Migration-Assistant-macOS.dmg](https://github.com/courage-w/mac-migration-assistant/releases/latest/download/Migration-Assistant-macOS.dmg) (Apple silicon and Intel) |
| Linux | [.AppImage](https://github.com/courage-w/mac-migration-assistant/releases/latest/download/Migration-Assistant-Linux.AppImage) (any distro), [.deb](https://github.com/courage-w/mac-migration-assistant/releases/latest/download/Migration-Assistant-Linux.deb) (Ubuntu, Debian) or [.rpm](https://github.com/courage-w/mac-migration-assistant/releases/latest/download/Migration-Assistant-Linux.rpm) (Fedora, openSUSE) |

On the old computer choose **Back up this computer**, untick anything you'd rather leave, and pick where the backup goes. On the new one choose **Restore a backup here**. The app lists backups it finds in your home folder and on plugged-in drives, or you point it at the folder. It can also pull the backup over SSH: it asks for the old computer's password in its own window and keeps nothing afterwards.

### Opening it the first time

The builds aren't code-signed yet, so each OS warns once:

- **macOS:** right-click the app in Applications, choose Open, then Open again. For Desktop, Documents and Downloads, allow access when asked, or turn the app on under System Settings › Privacy & Security › Full Disk Access.
- **Windows:** SmartScreen says it protected your PC. Click More info, then Run anyway.
- **Linux:** make the AppImage executable (`chmod +x`), or install the `.deb`/`.rpm`.

### What signing would take

Signing removes those warnings. It needs accounts in the maintainer's name, so it isn't set up here:

- **macOS:** an Apple Developer Program membership ($99 a year) for a Developer ID Application certificate, plus notarization. Tauri does both during the build when these secrets are set in the repo: `APPLE_CERTIFICATE`, `APPLE_CERTIFICATE_PASSWORD`, `APPLE_SIGNING_IDENTITY`, `APPLE_ID`, `APPLE_PASSWORD` (an app-specific password) and `APPLE_TEAM_ID`. Signing also keeps the Full Disk Access permission from resetting on every update.
- **Windows:** a code-signing certificate (OV or EV from a certificate authority, or Microsoft's Azure Trusted Signing, about $10 a month), set under `bundle.windows` in `app/src-tauri/tauri.conf.json`. SmartScreen warnings fade as a signed app builds a reputation.
- **Linux:** nothing required.

## Prerequisites

| OS | Needs | Optional |
|---|---|---|
| Windows 10/11 | Windows PowerShell 5.1 (built in) | winget for app installs, Git for repo fix-ups |
| macOS | bash 3.2 (built in) | Command Line Tools (`xcode-select --install`) for repo fix-ups, Homebrew for app installs |
| Linux | bash, tar, coreutils | flatpak and your package manager for app installs, git |

## Options

```
migrate.sh backup  [--out PATH] [--projects PATHS] [--only LIST] [--dry-run] [--yes]
migrate.sh restore [--dir PATH | --pull USER@HOST --remote PATH [--into PATH]]
                   [--projects-dir PATH] [--only LIST] [--copy | --move]
                   [--skip-verify | --verify-only] [--dry-run] [--yes]
```

`migrate.ps1` takes the same options in PowerShell style: `-Out`, `-Dir`, `-Pull`, `-Remote`, `-Only`, `-Copy`, `-DryRun`, `-Yes` and so on.

`--only` takes categories (`Configs`, `Projects`, `Browser_Profiles`, `Media_Docs`, `Game_Saves`) or item types (`ssh`, `gnupg`, `dotfiles`, `xdg-config`, `cloud-cli`, `vscode`, `cursor`, `firefox`, `chromium`, `minecraft-java`, `apps` …):

```bash
bash migrate.sh backup --only ssh,gnupg,dotfiles     # just keys and config
bash migrate.sh restore --only vscode                # after installing VS Code, to add extensions
bash migrate.sh restore --only Configs,apps          # settings and keys, plus the app list
bash migrate.sh restore --verify-only                # is the copy intact?
```

### Move or copy

When the backup sits on the new computer's own disk, files are moved into place: instant, and no extra space. The backup folder is used up as it goes. From an external or network drive the restore copies, so the drive stays intact. `--copy` and `--move` override either default. If any checksum fails, the restore switches to copy mode on its own so you can retry from the same backup.

### Running it again

Safe. The restore records what it finished in `.restore-state` inside the backup and skips it next time. Identical files are left alone, and a project or profile it already restored is merged into, never duplicated. `--only` ignores the record and redoes what you name.

## What goes where

| Item | Windows | macOS | Linux |
|---|---|---|---|
| SSH keys | `%USERPROFILE%\.ssh`, locked to you with icacls | `~/.ssh`, 700/600 | `~/.ssh`, 700/600, SELinux labels restored |
| Git config | credential helper → Git Credential Manager | → `osxkeychain` | → `cache` (8 h) |
| GnuPG | `%APPDATA%\gnupg` | `~/.gnupg` | `~/.gnupg` |
| AWS, kube, Azure, gh, Docker | user folder / `%APPDATA%\GitHub CLI` | `~/.aws` … `~/.config/gh` | same |
| nvim, alacritty, starship … | `%LOCALAPPDATA%\nvim`, `%APPDATA%\alacritty` … | `~/.config/…` | `~/.config/…` |
| VS Code, Insiders, Cursor, VSCodium | `%APPDATA%\Code\User` …, extensions reinstalled | `~/Library/Application Support/Code/User` … | `~/.config/Code/User` … |
| Fonts | per-user Fonts folder, registered | `~/Library/Fonts` | `~/.local/share/fonts`, cache rebuilt |
| Firefox, Zen, Thunderbird | profile copied and registered in `profiles.ini` | same | same (also Snap and Flatpak installs) |
| Chrome, Edge, Brave, Vivaldi, Chromium | bookmarks exported as HTML to import | same | same |
| Code projects | `%USERPROFILE%\Projects` | `~/Projects` | `~/Projects` |
| Minecraft, Prism, Ryujinx, Dolphin, Steam userdata | each launcher's folder | same | same |
| Desktop, Documents, Pictures, Music, Videos, Downloads | `From Mac` (etc.) inside the matching folder | same (Videos → Movies) | same, via XDG user dirs |
| Installed apps | `install-apps.ps1` (winget) | `Brewfile` (Homebrew) | `install-apps.sh` (Flathub + apt/dnf/pacman/zypper) |

Anything without a home on the new OS goes to `Documents/<old computer> Extras`.

### Fix-ups across operating systems

- **Paths.** Config lines pointing into the old home folder (`/Users/jane/…`, `/home/jane/…`) are rewritten to the new one. Lines pointing at things that can't exist here (`C:\…`, `.exe`, `/opt/homebrew/…`) are commented out with `# disabled by migration`, never deleted.
- **Line endings.** Config files from Windows lose their CRLF on macOS and Linux, where it breaks shells and SSH.
- **SSH config.** `UseKeychain` (Apple only) is disabled elsewhere; `ControlMaster` and friends are disabled on Windows, whose OpenSSH doesn't support them.
- **Git repos.** From Windows, executable bits and symlinks are rebuilt from git's index and Windows-only `core.*` settings removed. Onto Windows, `core.filemode` is turned off and symlinks are checked out as git for Windows expects.
- **Apps.** [`apps.tsv`](apps.tsv) maps 110 apps across winget, Homebrew, Flathub and native Linux packages. A same-OS move skips the table and reinstalls the exact list (`winget import`, `brew bundle`, your package manager).

## What doesn't come across, and why

- **Chromium passwords, cookies and extensions.** They're encrypted with a key tied to the old computer (DPAPI on Windows, the keychain on macOS, the keyring on Linux). Sign in to the browser and sync brings them back. Firefox passwords do come across inside the profile.
- **Programs.** The app list matches them to the new OS; review it, then run it.
- **Caches and rebuildable folders:** `node_modules`, virtualenvs, `target`, `.gradle`, `.next`, browser caches, Minecraft game files.
- **Names another OS rejects.** Windows refuses `:` `?` `*` and trailing dots in names, and Windows and macOS treat `File` and `file` as one name. The backup lists such files in `portability.tsv` and the restore tells you which ones need renaming by hand.

## Security

The backup holds your SSH keys, cloud credentials and `.netrc`-style password files. It's created readable only by you (mode 700, or an icacls grant on Windows), and the restore locks each secret down again. Keep it off shared drives and delete it once the new computer is set up.

## Troubleshooting

**macOS: "Operation not permitted" writing to Desktop, Documents or Downloads.** System Settings › Privacy & Security › Files and Folders (or Full Disk Access) › allow Terminal, then run the restore again. It picks up where it stopped.

**Windows: the window closes at once.** Run `Migrate.cmd` from the folder that has `migrate.ps1` beside it. The window stays open at the end and shows any error with its line number; the log is `restore.log` or `backup.log` in the backup folder.

**Pull says it can't read the backup.** Check the host name, that the SSH server is running, and that the backup finished: `transfer-size.txt` must exist in it. A Microsoft-account login on Windows uses the account password, not the PIN.

**Checksums don't match.** Copy the backup again. If you continue anyway, damaged files are restored as they are and the backup is left untouched.

**A git repo shows hundreds of changed files.** Usually line endings or file modes. `git diff --stat` shows which; `git add --renormalize .` fixes line endings.

## Development

```bash
bash tests/test_migrate.sh      # every macOS/Linux direction (MIGRATE_OS lets one machine play both)
bash tests/test_cross.sh        # every direction involving Windows, with pwsh playing the PC
```

```powershell
.\tests\test_migrate.ps1        # on real Windows: robocopy, icacls, long paths
```

The app lives in `app/`: a small Rust core (`app/src-tauri`, built with [Tauri](https://tauri.app)) that runs the scripts with `MIGRATE_UI=1`, where each message becomes a tab-separated `@mma` line, and a plain HTML interface in `app/ui`.

```bash
cd app && npm ci
npx tauri dev                                   # run it
(cd src-tauri && cargo test)                    # unit tests; one runs the real script
npx tauri build --debug --no-bundle && xvfb-run -a node tests/e2e.mjs   # clicks through the real window on Linux
npx tauri build                                 # installers for this OS
```

The e2e test also pulls over SSH when `MMA_E2E_SSH="user@host|/path/to/migration_backup|password"` is set.

CI runs all three on Ubuntu, macOS (stock bash 3.2) and Windows (PowerShell 5.1).

Two constraints keep the scripts running on a fresh machine. `migrate.sh` must stay bash 3.2-safe: no associative arrays, `mapfile` or `${var,,}`, and no GNU-only flags. `migrate.ps1` must stay plain ASCII and PowerShell 5.1-safe: no `??`, ternaries or `&&`.

## Website

`site/index.html` is the product page: one static file, no build step. `vercel.json` points Vercel at it, so importing the repo on Vercel deploys it as is.

## License

MIT

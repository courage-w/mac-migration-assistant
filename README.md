# Mac Migration Assistant

Moves a developer's life from a Windows PC to a Mac: SSH and GPG keys, git and shell config, VS Code / Cursor settings and extensions, code projects, browser profiles, documents and media, game saves, and a Homebrew list of the Mac versions of your Windows apps.

There are two halves. The Windows app scans the PC and writes a backup folder. `mac_restore.sh` runs on the Mac, checks every file against its checksum, and puts each thing where macOS expects it.

Nothing on the Mac is overwritten. When a file already exists with different contents, the Windows copy lands beside it as `name (from Windows).ext`.

## Quick start

On the PC:

1. Download this repo and unzip it anywhere.
2. Double-click `Start_Mac_Migration_Assistant.cmd`. Windows PowerShell 5.1 (built into Windows 10 and 11) is all it needs.
3. Scan, pick what to bring, and let it write the backup (by default `C:\Users\<you>\mac_migration_backup`).

On the Mac, either pull the backup straight over the network:

```bash
bash mac_restore.sh --pull you@PC-NAME.local --remote "C:/Users/you/mac_migration_backup"
```

or copy the backup folder over (USB drive, AirDrop, cloud) and run the copy of the script inside it:

```bash
bash ~/mac_migration_backup/mac_restore.sh
```

Try `--dry-run` first if you want to see every move before it happens.

## Prerequisites

| Where | What | Why |
|---|---|---|
| PC | Windows 10/11 with Windows PowerShell 5.1 | Runs the scanner and backup |
| PC | OpenSSH Server (Settings › System › Optional features) | Only for `--pull` |
| Mac | macOS with its stock bash 3.2 | Nothing to install |
| Mac | Xcode Command Line Tools (`xcode-select --install`) | Optional: fixes up git repos (exec bits, symlinks, `core.*` settings) |
| Mac | Homebrew | Optional: installs the generated `Brewfile` |

## mac_restore.sh options

```
--pull USER@HOST     Download the backup from the PC over SSH first
--remote PATH        Backup folder on the PC, e.g. "C:/Users/you/mac_migration_backup"
--into PATH          Where to download it on the Mac (default: your home folder)
--dir PATH           Restore from this backup folder instead of the script's folder
--projects-dir PATH  Where code projects go (default: ~/Projects)
--only LIST          Only restore these, comma separated (see below)
--copy               Copy out of the backup instead of moving (needs twice the space)
--move               Move even from an external drive
--skip-verify        Don't check checksums
--verify-only        Check checksums, then stop
--dry-run, -n        Show what would happen; change nothing
--yes, -y            Accept the default answer to every question
```

`--only` takes categories (`Projects`, `Configs`, `Browser_Profiles`, `Media_Docs`, `Game_Saves`) or item types (`ssh`, `gnupg`, `dotfiles`, `vscode`, `cursor`, `firefox`, `chromium`, `minecraft-java`, `apps` …). Examples:

```bash
bash mac_restore.sh --only ssh,gnupg,dotfiles      # just keys and config
bash mac_restore.sh --only vscode                  # after installing VS Code, to add extensions
bash mac_restore.sh --verify-only                  # is the copy intact?
```

### Move or copy

When the backup sits on the Mac's own disk, files are moved into place: instant, and no extra space. The backup folder is used up as it goes. From an external drive (`/Volumes/…`) the script copies, so the drive stays intact. `--copy` and `--move` override either default. If any checksum fails, the script switches to copy mode on its own so you can retry from the same backup.

### Running it again

Safe. The script records what it finished in `.restore-state` inside the backup and skips it next time; identical files are left alone; a project or profile it already restored is merged into, never duplicated. `--only` ignores the record and redoes what you name.

## What happens to what

| From Windows | On the Mac |
|---|---|
| `.ssh` | `~/.ssh`, `IdentityFile C:\Users\…` rewritten to `~/.ssh/…`, permissions set to 700/600/644, `known_hosts` merged |
| `.gitconfig` | `~/.gitconfig` with `credential.helper` → `osxkeychain`, `autocrlf=true` → `input`, Windows paths commented out |
| `.netrc`, `.git-credentials`, `.npmrc`, `.pypirc` | `~`, mode 600 (the `(from Windows)` copy too) |
| `.gnupg` | `~/.gnupg`, or `~/.gnupg-from-windows` with an import command if you already have a keyring |
| `.aws`, `.kube`, `.azure`, `gh`, `.docker` | Their Mac locations, locked to your user; Docker `credsStore` → `osxkeychain` |
| Git Bash `.bashrc` etc. | `~`, with a reminder that macOS uses zsh |
| VS Code, Insiders, Cursor, VSCodium | `~/Library/Application Support/<app>/User`, then offers to reinstall your extensions |
| Code projects | `~/Projects`, executable bits and symlinks rebuilt from git's index, Windows-only `core.*` settings removed |
| Firefox, Zen, Thunderbird | Profiles copied and registered as “(Windows)” in `profiles.ini` |
| Chrome, Edge, Brave and other Chromium browsers | Bookmarks exported as HTML for Safari/Chrome import |
| Fonts | `~/Library/Fonts` (.ttf/.otf/.ttc/.otc) |
| Minecraft, Prism, Steam userdata, Ryujinx, Dolphin | Each emulator's or launcher's Mac folder |
| Desktop, Documents, Pictures, Music, Videos, Downloads | `From Windows PC` inside the matching Mac folder |
| Installed apps (winget list) | `Brewfile` in the backup, over 100 Windows apps mapped to casks/formulae |
| Anything else | `~/Documents/Windows PC Extras` |

## What doesn't come across, and why

- **Chromium passwords, cookies and extensions.** Windows encrypts them with a key tied to that PC (DPAPI). Sign in to the browser on the Mac and sync brings them back.
- **Programs.** Windows `.exe` files don't run on macOS. The `Brewfile` lists the Mac equivalents; review it, then `brew bundle --file=…/Brewfile`.
- **Windows-only config.** Lines pointing at `C:\…` paths or `.exe` files are commented out with `# disabled by migration`, never deleted, so you can see what to replace.
- **Minecraft game files.** Versions, libraries and the launcher are skipped; the Mac launcher downloads its own. Worlds, packs and settings come across.

## Troubleshooting

**“Operation not permitted” writing to Desktop, Documents or Downloads.** macOS asks before Terminal may touch those. System Settings › Privacy & Security › Files and Folders (or Full Disk Access) › allow Terminal, then run the script again. It picks up where it stopped.

**`--pull` says it can't read the backup.** Check the PC's name (`hostname` on the PC, add `.local`), that OpenSSH Server is running (`Get-Service sshd`), and that the backup finished: `transfer-size.txt` must exist in the backup folder. A Microsoft-account login uses the account password, not the PIN.

**The download stopped part way.** Run the same command again; it starts the download over.

**Checksums don't match.** Copy the backup again. If you continue anyway, damaged files are restored as they are and the backup is left untouched.

**A git repo shows hundreds of changed files.** Usually line endings. The script sets `core.autocrlf=input`; `git status` after `git add --renormalize .` shows what really changed.

**The Windows app doesn't open.** Run `Debug.cmd` from the same folder. It writes `debug-output.txt` and copies the app log (`%LOCALAPPDATA%\MacMigrationAssistant\app.log`) to `app-log-copy.txt`. Both files can contain your user name and folder paths, so read them before posting them anywhere.

## Development

```bash
bash tests/test_mac_restore.sh
```

The tests build a fake Windows backup (CRLF config files, a git repo with lost exec bits, conflicting secrets) and restore it into a throwaway home folder. They run on Linux and macOS; CI runs both, macOS on the stock bash 3.2. `shellcheck` runs as part of the suite when installed.

`mac_restore.sh` must keep working on bash 3.2: no associative arrays, no `mapfile`, no `${var,,}`, and BSD `sed`/`stat`/`du` flags only through the portable helpers in the script.

## License

MIT

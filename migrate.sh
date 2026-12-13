#!/usr/bin/env bash
#
#  migrate.sh  ·  Migration Assistant for macOS and Linux
#
#  Backs up this computer, or restores a backup made on Windows, macOS or Linux,
#  putting each thing where this OS expects it: SSH keys in ~/.ssh, editor
#  settings in the editor's folder, projects in ~/Projects, Firefox profiles
#  registered with Firefox, game saves in the launcher, apps as an install list.
#  The Windows half is migrate.ps1; both read and write the same backup format.
#
#  Usage
#    bash migrate.sh                       # asks whether to back up or restore
#    bash migrate.sh backup [--out PATH]
#    bash migrate.sh restore [--dir PATH | --pull USER@HOST --remote PATH]
#    bash migrate.sh --help
#
#  Nothing on this computer is ever overwritten. If a file already exists and is
#  different, the incoming copy lands next to it as "name (from Windows).ext".
#
#  Written for the bash 3.2 that ships with macOS: no associative arrays, no
#  mapfile, no ${var,,}. BSD and GNU tools both work.

set -u
set -o pipefail

VERSION="2.1.1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ─────────────────────────────── options ────────────────────────────────

CMD=""
DRY=0; YES=0; REPLACE=0; MODE=""; VERIFY=1; VERIFY_ONLY=0
ONLY=""; DIR=""; OUT=""; PROJECT_ROOTS=""
PULL_TARGET=""; PULL_REMOTE=""; PULL_PARENT="$HOME"
PROJECTS_DIR="$HOME/Projects"

usage() {
  cat <<'EOF'
migrate.sh: move your files and settings between Windows, macOS and Linux

  bash migrate.sh backup  [options]   Back up this computer
  bash migrate.sh restore [options]   Restore a backup onto this computer

Backup
  --out PATH           Where to write the backup (default: ~/migration_backup)
  --projects PATHS     Extra folders to search for git projects, comma separated
  --replace            Replace an older backup already at --out

Restore
  --dir PATH           Restore this backup folder (default: the folder this script is in)
  --pull USER@HOST     Download the backup from the old computer over SSH first
  --remote PATH        Backup folder on the old computer, e.g. "C:/Users/you/migration_backup"
  --into PATH          Where to download it (default: your home folder)
  --projects-dir PATH  Where code projects go (default: ~/Projects)
  --copy               Copy out of the backup instead of moving (needs twice the space)
  --move               Move even from an external drive
  --skip-verify        Don't check checksums
  --verify-only        Check checksums, then stop

Both
  --only LIST          Only these, comma separated. Categories: Projects, Configs,
                       Browser_Profiles, Media_Docs, Game_Saves. Or item types:
                       ssh, gnupg, dotfiles, xdg-config, cloud-cli, vscode, firefox,
                       chromium, minecraft-java, apps ...
  --dry-run, -n        Show what would happen; change nothing
  --yes, -y            Accept the default answer to every question
  --version, --help
EOF
}

# Options that take a value. Refuse a missing one: a bare `shift 2` on the last
# argument fails silently in bash and the loop never ends.
need() {
  case "${2:-}" in
    ""|-*) echo "$1 needs a value" >&2; usage >&2; exit 2 ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    backup|restore)  [ -z "$CMD" ] || { echo "Choose backup or restore, not both" >&2; exit 2; }; CMD="$1"; shift ;;
    --out)           need "$@"; OUT="$2"; shift 2 ;;
    --projects)      need "$@"; PROJECT_ROOTS="$2"; shift 2 ;;
    --pull)          need "$@"; PULL_TARGET="$2"; shift 2 ;;
    --remote)        need "$@"; PULL_REMOTE="$2"; shift 2 ;;
    --into)          need "$@"; PULL_PARENT="$2"; shift 2 ;;
    --dir)           need "$@"; DIR="$2"; shift 2 ;;
    --projects-dir)  need "$@"; PROJECTS_DIR="$2"; shift 2 ;;
    --only)          need "$@"; ONLY=",$(printf '%s' "$2" | tr -d ' '),"; shift 2 ;;
    --copy)          MODE="copy"; shift ;;
    --move)          MODE="move"; shift ;;
    --skip-verify)   VERIFY=0; shift ;;
    --verify-only)   VERIFY_ONLY=1; shift ;;
    --dry-run|-n)    DRY=1; shift ;;
    --yes|-y)        YES=1; shift ;;
    --replace)       REPLACE=1; shift ;;
    --version)       echo "migrate.sh $VERSION"; exit 0 ;;
    -h|--help)       usage; exit 0 ;;
    *)               echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
# Restore-only flags imply restore.
if [ -z "$CMD" ] && { [ -n "$PULL_TARGET$DIR" ] || [ "$VERIFY_ONLY" = 1 ]; }; then CMD=restore; fi

# ─────────────────────────────── output ─────────────────────────────────

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  B=$'\033[1m'; D=$'\033[2m'; R=$'\033[0m'
  ACC=$'\033[38;5;209m'; GRN=$'\033[38;5;71m'; YEL=$'\033[38;5;178m'; RED=$'\033[38;5;167m'
else
  B=""; D=""; R=""; ACC=""; GRN=""; YEL=""; RED=""
fi

LOG="${TMPDIR:-/tmp}/migrate.$$.log"
NEXT="$(mktemp "${TMPDIR:-/tmp}/migrate_next.XXXXXX")"
LAST_CONFLICT=""; VERIFY_FAILED=0; STATE=""
WARNINGS=0; FAILURES=0; CONFLICTS=0; FILES=0; SAME=0; REPOS=0; TCC_HINT=0
trap 'rm -f "$NEXT"' EXIT

# MIGRATE_UI=1: the desktop app is reading. Every message becomes one line
# "@mma<TAB>kind<TAB>field…" on stdout, in order, so it never has to parse
# the human layout. Other output still appears and is shown as plain log.
UI="${MIGRATE_UI:-0}"
ev()    { local IFS=$'\t'; printf '@mma\t%s\n' "$(printf '%s' "$*" | tr '\n\r' '  ')"; }

log()   { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; }
say()   { printf '%s\n' "$*"; }
step()  { if [ "$UI" = 1 ]; then ev step "$*"; else printf '\n%s%s%s %s%s\n' "$B" "$ACC" "▸" "$*" "$R"; fi; log "== $*"; }
ok()    { if [ "$UI" = 1 ]; then ev ok "$*"; else printf '  %s✓%s %s\n' "$GRN" "$R" "$*"; fi; log "ok   $*"; }
info()  { if [ "$UI" = 1 ]; then ev info "$*"; else printf '  %s%s%s\n' "$D" "$*" "$R"; fi; log "info $*"; }
warn()  { if [ "$UI" = 1 ]; then ev warn "$*"; else printf '  %s!%s %s\n' "$YEL" "$R" "$*"; fi; log "warn $*"; WARNINGS=$((WARNINGS + 1)); }
fail()  { if [ "$UI" = 1 ]; then ev fail "$*"; else printf '  %s✗%s %s\n' "$RED" "$R" "$*" >&2; fi; log "FAIL $*"; FAILURES=$((FAILURES + 1)); }
die()   { if [ "$UI" = 1 ]; then ev die "$*"; else printf '\n%s✗ %s%s\n' "$RED" "$*" "$R" >&2; fi; log "DIE  $*"; exit 1; }
later() { grep -qxF -- "$*" "$NEXT" 2>/dev/null || printf '%s\n' "$*" >> "$NEXT"; }

pretty() {
  case "$1" in
    "$HOME")   printf '~' ;;
    "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;;
    *)         printf '%s' "$1" ;;
  esac
}

human_kb() {
  awk -v k="${1:-0}" 'BEGIN { split("KB MB GB TB", u, " "); i = 1; v = k + 0;
    while (v >= 1024 && i < 4) { v /= 1024; i++ }
    if (v >= 100 || i == 1) printf "%.0f %s", v, u[i]; else printf "%.1f %s", v, u[i] }'
}
size_kb() { du -sk "$1" 2>/dev/null | awk '{ print $1 + 0 }'; }
# Apparent size (bytes the files hold), not disk blocks. macOS du: -A; GNU du: --apparent-size.
apparent_kb() {
  { du -sAk "$1" 2>/dev/null || du -sk --apparent-size "$1" 2>/dev/null || du -sk "$1" 2>/dev/null; } | awk 'NR == 1 { print $1 + 0 }'
}
plural() { if [ "$1" = 1 ]; then printf '%s %s' "$1" "$2"; else printf '%s %s' "$1" "${3:-${2}s}"; fi; }

# ask "Question" y|n   → returns 0 for yes. Reads the keyboard even when stdin is busy.
ask() {
  local q="$1" def="${2:-y}" hint a
  if [ "$def" = y ]; then hint="[Y/n]"; else hint="[y/N]"; fi
  if [ "$YES" = 1 ] || ! ( : </dev/tty ) 2>/dev/null; then
    [ "$def" = y ]; return
  fi
  printf '  %s?%s %s %s%s%s ' "$ACC" "$R" "$q" "$D" "$hint" "$R"
  IFS= read -r a </dev/tty || a=""
  case "$a" in
    "")     [ "$def" = y ] ;;
    [Yy]*)  return 0 ;;
    *)      return 1 ;;
  esac
}

have() { command -v "$1" >/dev/null 2>&1; }

# ────────────────────────────── this OS ─────────────────────────────────
#
#  MIGRATE_OS overrides detection; the tests use it to exercise the macOS
#  layout on Linux.

case "${MIGRATE_OS:-$(uname -s)}" in
  mac|Darwin) OS=mac ;;
  linux|Linux) OS=linux ;;
  *) echo "migrate.sh runs on macOS and Linux. On Windows, use migrate.ps1 (double-click Migrate.cmd)." >&2; exit 1 ;;
esac
is_mac() { [ "$OS" = mac ]; }
os_name() { case "$1" in mac) echo "Mac" ;; linux) echo "Linux PC" ;; *) echo "Windows PC" ;; esac; }

APPSUP="$HOME/Library/Application Support"
XCONFIG="${XDG_CONFIG_HOME:-$HOME/.config}"
XDATA="${XDG_DATA_HOME:-$HOME/.local/share}"

# The first of several candidate folders that exists, else the last one.
first_dir() { local d; for d in "$@"; do [ -d "$d" ] && { printf '%s' "$d"; return; }; done; printf '%s' "$d"; }

xdg_dir() {   # xdg_dir DESKTOP Desktop → the user's folder for that, on Linux
  local d=""
  have xdg-user-dir && d="$(xdg-user-dir "$1" 2>/dev/null)"
  if [ -z "$d" ] || [ "$d" = "$HOME" ]; then d="$HOME/$2"; fi
  printf '%s' "$d"
}

# Where each kind of thing lives on this OS. Used to find things when backing
# up and to place them when restoring.
path_for() {
  case "$OS:$1" in
    mac:vscode)            echo "$APPSUP/Code/User" ;;
    mac:vscode-insiders)   echo "$APPSUP/Code - Insiders/User" ;;
    mac:cursor)            echo "$APPSUP/Cursor/User" ;;
    mac:vscodium)          echo "$APPSUP/VSCodium/User" ;;
    mac:sublime)           echo "$APPSUP/Sublime Text/Packages/User" ;;
    mac:fonts)             echo "$HOME/Library/Fonts" ;;
    mac:firefox)           echo "$APPSUP/Firefox" ;;
    mac:thunderbird)       echo "$APPSUP/Thunderbird" ;;
    mac:zen)               echo "$APPSUP/zen" ;;
    mac:minecraft-java)    echo "$APPSUP/minecraft" ;;
    mac:prism)             echo "$APPSUP/PrismLauncher" ;;
    mac:ryujinx)           echo "$APPSUP/Ryujinx/bis/user/save" ;;
    mac:dolphin)           echo "$APPSUP/Dolphin" ;;
    mac:steam)             echo "$APPSUP/Steam" ;;
    mac:media-desktop)     echo "$HOME/Desktop" ;;
    mac:media-documents)   echo "$HOME/Documents" ;;
    mac:media-pictures)    echo "$HOME/Pictures" ;;
    mac:media-music)       echo "$HOME/Music" ;;
    mac:media-videos)      echo "$HOME/Movies" ;;
    mac:media-downloads)   echo "$HOME/Downloads" ;;

    linux:vscode)          echo "$XCONFIG/Code/User" ;;
    linux:vscode-insiders) echo "$XCONFIG/Code - Insiders/User" ;;
    linux:cursor)          echo "$XCONFIG/Cursor/User" ;;
    linux:vscodium)        echo "$XCONFIG/VSCodium/User" ;;
    linux:sublime)         echo "$XCONFIG/sublime-text/Packages/User" ;;
    linux:fonts)           echo "$XDATA/fonts" ;;
    linux:firefox)         first_dir "$HOME/snap/firefox/common/.mozilla/firefox" "$HOME/.var/app/org.mozilla.firefox/.mozilla/firefox" "$HOME/.mozilla/firefox" ;;
    linux:thunderbird)     first_dir "$HOME/snap/thunderbird/common/.thunderbird" "$HOME/.var/app/org.mozilla.Thunderbird/.thunderbird" "$HOME/.thunderbird" ;;
    linux:zen)             first_dir "$HOME/.var/app/app.zen_browser.zen/.zen" "$HOME/.zen" ;;
    linux:minecraft-java)  echo "$HOME/.minecraft" ;;
    linux:prism)           first_dir "$HOME/.var/app/org.prismlauncher.PrismLauncher/data/PrismLauncher" "$XDATA/PrismLauncher" ;;
    linux:ryujinx)         echo "$XCONFIG/Ryujinx/bis/user/save" ;;
    linux:dolphin)         first_dir "$HOME/.var/app/org.DolphinEmu.dolphin-emu/data/dolphin-emu" "$HOME/.dolphin-emu" "$XDATA/dolphin-emu" ;;
    linux:steam)           first_dir "$HOME/.steam/steam" "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam" "$XDATA/Steam" ;;
    linux:media-desktop)   xdg_dir DESKTOP Desktop ;;
    linux:media-documents) xdg_dir DOCUMENTS Documents ;;
    linux:media-pictures)  xdg_dir PICTURES Pictures ;;
    linux:media-music)     xdg_dir MUSIC Music ;;
    linux:media-videos)    xdg_dir VIDEOS Videos ;;
    linux:media-downloads) xdg_dir DOWNLOAD Downloads ;;
  esac
}

# Mozilla keeps profiles in a "Profiles" subfolder on macOS and Windows, and
# directly in the app folder on Linux.
profile_sub() { if is_mac; then echo "Profiles/"; else echo ""; fi; }

# Chromium-family browsers: label|mac folder|linux folder
CHROMIUMS="Chrome|Google/Chrome|google-chrome
Edge|Microsoft Edge|microsoft-edge
Brave|BraveSoftware/Brave-Browser|BraveSoftware/Brave-Browser
Vivaldi|Vivaldi|vivaldi
Chromium|Chromium|chromium
Opera|com.operasoftware.Opera|opera"

# Package manager on this Linux, for app lists.
linux_pm() {
  if have apt-get; then echo apt; elif have dnf; then echo dnf; elif have pacman; then echo pacman
  elif have zypper; then echo zypper; else echo none; fi
}
pm_install() {   # the command that installs packages with this Linux's manager
  case "$(linux_pm)" in
    apt) echo "sudo apt-get install -y" ;; dnf) echo "sudo dnf install -y" ;;
    pacman) echo "sudo pacman -S --needed --noconfirm" ;; zypper) echo "sudo zypper install -y" ;;
    *) echo "" ;;
  esac
}
install_hint() {   # install_hint MACPKG LINUXPKG → how to install a tool on this OS
  if is_mac; then printf 'brew install %s' "$1"
  elif [ -n "$(pm_install)" ]; then printf '%s %s' "$(pm_install)" "$2"
  else printf 'install %s with your package manager' "$2"; fi
}

# /usr/bin/git on a fresh Mac is a stub that pops up an installer, so check first.
have_git() {
  have git || return 1
  if [ "$(uname -s)" = Darwin ] && [ "$(command -v git)" = "/usr/bin/git" ]; then
    xcode-select -p >/dev/null 2>&1 || return 1
  fi
  return 0
}

sha_sum()   { if have shasum; then shasum -a 256 "$@"; else sha256sum "$@"; fi; }
sha_check() { if have shasum; then shasum -a 256 -c "$@"; else sha256sum -c "$@"; fi; }

# Single-quote a string for a remote POSIX shell.
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# The app table shipped next to this script (and copied into every backup).
apps_table() {
  local t
  for t in "${DIR:+$DIR/apps.tsv}" "$SCRIPT_DIR/apps.tsv"; do [ -n "$t" ] && [ -f "$t" ] && { printf '%s' "$t"; return 0; }; done
  return 1
}

# ═════════════════════════════════ BACKUP ═══════════════════════════════

# copy_tree SRC DST ["exclude patterns"]: tar pipe, so modes, times and
# symlinks survive and sockets are skipped, on both BSD and GNU tar. Patterns are
# space separated and never expanded by the shell.
copy_tree() {
  local src="$1" dst="$2" x ex=()
  set -f
  for x in ${3:-}; do ex[${#ex[@]}]="--exclude=$x"; done
  set +f
  mkdir -p "$dst" || return 1
  ( cd "$src" && tar -cf - ${ex[@]+"${ex[@]}"} . 2>>"$LOG" ) | ( cd "$dst" && tar -xpf - 2>>"$LOG" )
}

# Regenerable or machine-bound files left out of every backup.
EXCL_PROJECT="node_modules .venv venv __pycache__ .pytest_cache .mypy_cache .tox target .gradle .next .nuxt .terraform Pods DerivedData .DS_Store"
EXCL_MOZILLA="cache2 startupCache lock .parentlock parent.lock crashes minidumps datareporting saved-telemetry-pings Crash?Reports Pending?Pings"
EXCL_EDITOR="workspaceStorage History globalStorage"
EXCL_GNUPG="S.* *.lock random_seed .#*"

# What to look for. Prints hint<TAB>rel<TAB>label<TAB>source path, one per item.
# Dotfiles in ~ that travel, as one item.
DOTFILES=".gitconfig .gitignore_global .gitmessage .bashrc .bash_profile .bash_aliases .profile
.zshrc .zprofile .zshenv .aliases .inputrc .vimrc .tmux.conf .editorconfig .npmrc .yarnrc
.netrc .git-credentials .pypirc .wgetrc .curlrc .psqlrc .sqliterc .gemrc .condarc"

# Size of one scanned item in KB. Dotfiles live in ~ itself, so count only the files that go.
item_kb() {   # hint src
  local f kb=0 k
  if [ "$1" = dotfiles ]; then
    for f in $DOTFILES; do [ -f "$2/$f" ] && { k="$(size_kb "$2/$f")"; kb=$((kb + ${k:-0})); }; done
    printf '%s\n' "$kb"
  else
    size_kb "$2"
  fi
}

scan_items() {
  local f d name label macp linp src seen="," root
  for f in $DOTFILES; do
    [ -f "$HOME/$f" ] && { printf 'dotfiles\tConfigs/dotfiles\tDotfiles\t%s\n' "$HOME"; break; }
  done
  [ -d "$HOME/.ssh" ]   && printf 'ssh\tConfigs/ssh\tSSH keys and config\t%s\n' "$HOME/.ssh"
  [ -d "$HOME/.gnupg" ] && printf 'gnupg\tConfigs/gnupg\tGnuPG keyring\t%s\n' "$HOME/.gnupg"
  for d in aws kube azure docker; do
    [ -d "$HOME/.$d" ] && printf 'cloud-cli\tConfigs/cloud/%s\t%s CLI settings\t%s\n' "$d" "$d" "$HOME/.$d"
  done
  [ -d "$XCONFIG/gh" ] && printf 'cloud-cli\tConfigs/cloud/gh\tGitHub CLI settings\t%s\n' "$XCONFIG/gh"
  for name in nvim fish alacritty kitty wezterm ghostty starship.toml helix zed lazygit; do
    [ -e "$XCONFIG/$name" ] && printf 'xdg-config\tConfigs/xdg/%s\t%s config\t%s\n' "$name" "$name" "$XCONFIG/$name"
  done
  for name in vscode:Code vscode-insiders:"VS Code Insiders" cursor:Cursor vscodium:VSCodium sublime:"Sublime Text"; do
    src="$(path_for "${name%%:*}")"
    [ -d "$src" ] && printf '%s\tConfigs/editors/%s\t%s settings\t%s\n' "${name%%:*}" "${name%%:*}" "${name#*:}" "$src"
  done
  src="$(path_for fonts)"
  [ -d "$src" ] && [ -n "$(ls -A "$src" 2>/dev/null)" ] && printf 'fonts\tConfigs/fonts\tFonts you installed\t%s\n' "$src"

  for name in firefox:Firefox zen:Zen thunderbird:Thunderbird; do
    src="$(path_for "${name%%:*}")"
    [ -f "$src/profiles.ini" ] && printf '%s\tBrowser_Profiles/%s\t%s\t%s\n' "${name%%:*}" "${name#*:}" "${name#*:}" "$src"
  done
  while IFS='|' read -r label macp linp; do
    if is_mac; then src="$APPSUP/$macp"; else src="$XCONFIG/$linp"; fi
    [ -f "$src/Local State" ] && printf 'chromium\tBrowser_Profiles/%s\t%s\t%s\n' "$label" "$label" "$src"
  done <<EOF
$CHROMIUMS
EOF

  src="$(path_for minecraft-java)"; [ -d "$src/saves" ] && printf 'minecraft-java\tGame_Saves/Minecraft\tMinecraft worlds and settings\t%s\n' "$src"
  src="$(path_for prism)";          [ -d "$src/instances" ] && printf 'prism\tGame_Saves/PrismLauncher\tPrism Launcher instances\t%s\n' "$src"
  src="$(path_for ryujinx)";        [ -d "$src" ] && printf 'ryujinx\tGame_Saves/Ryujinx\tRyujinx saves\t%s\n' "$src"
  src="$(path_for dolphin)";        [ -d "$src" ] && printf 'dolphin\tGame_Saves/Dolphin\tDolphin saves\t%s\n' "$src"
  src="$(path_for steam)/userdata"; [ -d "$src" ] && printf 'steam-userdata\tGame_Saves/Steam\tSteam userdata\t%s\n' "$src"

  for name in desktop:Desktop documents:Documents pictures:Pictures music:Music videos:Videos downloads:Downloads; do
    src="$(path_for "media-${name%%:*}")"
    [ -d "$src" ] && [ -n "$(ls -A "$src" 2>/dev/null)" ] &&
      printf 'media-%s\tMedia_Docs/%s\t%s\t%s\n' "${name%%:*}" "${name#*:}" "${name#*:}" "$src"
  done

  # Git projects: folders holding .git under the usual places, up to 3 levels deep.
  { printf '%s\n' "$HOME/Projects" "$HOME/projects" "$HOME/code" "$HOME/Code" "$HOME/dev" "$HOME/Developer" \
                  "$HOME/src" "$HOME/repos" "$HOME/git" "$HOME/workspace"
    printf '%s' "$PROJECT_ROOTS" | tr ',' '\n'; echo; } |
  while IFS= read -r root; do
    [ -n "$root" ] && [ -d "$root" ] || continue
    root="$(cd "$root" && pwd)"
    case "$seen" in *",$root,"*) continue ;; esac; seen="$seen$root,"
    find "$root" -mindepth 1 -maxdepth 4 -name .git -prune -print 2>/dev/null | while IFS= read -r d; do
      d="$(dirname "$d")"
      printf 'projects\tProjects/%s\t%s\t%s\n' "${d#"$root"/}" "$(basename "$d")" "$d"
    done
  done | awk -F'\t' '
    # A repo inside another repo (a submodule or vendored copy) travels with its parent.
    { for (i = 1; i <= n; i++) if (index($4 "/", p[i] "/") == 1 && $4 != p[i]) next
      if (!seen[$2]++) { n++; p[n] = $4; print } }'
}

backup_item() {   # hint rel label src out
  local hint="$1" rel="$2" label="$3" src="$4" out="$5" dst f
  dst="$out/$rel"
  case "$hint" in
    dotfiles)
      mkdir -p "$dst"
      for f in $DOTFILES; do
        [ -f "$src/$f" ] || continue
        cp -p "$src/$f" "$dst/" 2>>"$LOG" || return 1
      done ;;
    ssh)        copy_tree "$src" "$dst" 'cm-* *.sock agent.*' ;;
    gnupg)      copy_tree "$src" "$dst" "$EXCL_GNUPG" ;;
    cloud-cli)  copy_tree "$src" "$dst" 'cache http-cache logs commands telemetry buildx' ;;
    xdg-config) if [ -d "$src" ]; then copy_tree "$src" "$dst"; else mkdir -p "$(dirname "$dst")" && cp -p "$src" "$dst"; fi ;;
    vscode|vscode-insiders|cursor|vscodium|sublime) copy_tree "$src" "$dst" "$EXCL_EDITOR" ;;
    fonts)      copy_tree "$src" "$dst" ;;
    firefox|zen|thunderbird) copy_tree "$src" "$dst" "$EXCL_MOZILLA" ;;
    chromium)
      # Only what moves between computers: bookmarks per profile, and profile names.
      # Passwords and cookies are encrypted with a key that stays on this computer.
      mkdir -p "$dst"
      cp -p "$src/Local State" "$dst/" 2>>"$LOG"
      for f in "$src"/*/Bookmarks; do
        [ -f "$f" ] || continue
        mkdir -p "$dst/$(basename "$(dirname "$f")")" && cp -p "$f" "$dst/$(basename "$(dirname "$f")")/"
      done ;;
    minecraft-java) copy_tree "$src" "$dst" 'versions libraries assets runtime logs crash-reports webcache* *.jar' ;;
    prism)      copy_tree "$src" "$dst" 'libraries assets meta cache logs' ;;
    projects)   copy_tree "$src" "$dst" "$EXCL_PROJECT" ;;
    *)          copy_tree "$src" "$dst" '.DS_Store' ;;
  esac
}

# App lists for the restore side to match against apps.tsv.
backup_manifests() {
  local m="$1/Configs/manifests" cli name pm
  mkdir -p "$m"
  for name in code:vscode code-insiders:code-insiders cursor:cursor codium:vscodium; do
    cli="${name%%:*}"
    have "$cli" && "$cli" --list-extensions --show-versions </dev/null > "$m/${name#*:}-extensions.txt" 2>>"$LOG"
  done
  is_mac && [ -x "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" ] && [ ! -s "$m/vscode-extensions.txt" ] &&
    "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" --list-extensions --show-versions </dev/null > "$m/vscode-extensions.txt" 2>>"$LOG"
  if have brew; then
    { brew leaves 2>/dev/null | sed 's/^/brew /'; brew list --cask -1 2>/dev/null | sed 's/^/cask /'; } > "$m/brew.txt"
  fi
  if [ "$OS" = linux ]; then
    have flatpak && flatpak list --app --columns=application 2>/dev/null | sed '/^$/d' > "$m/flatpak.txt"
    have snap && snap list 2>/dev/null | awk 'NR > 1 && $1 !~ /^(core[0-9]*|bare|snapd|gtk-common-themes|gnome-[0-9-]+|kde-frameworks.*|mesa-.*)$/ { print $1 }' > "$m/snap.txt"
    pm="$(linux_pm)"
    {
      echo "# pm=$pm"
      case "$pm" in
        apt)    apt-mark showmanual 2>/dev/null ;;
        dnf)    dnf repoquery --userinstalled --qf '%{name}\n' 2>/dev/null ;;
        pacman) pacman -Qqe 2>/dev/null ;;
        zypper) zypper --quiet search --installed-only --type package 2>/dev/null | awk -F'|' 'NR > 2 { gsub(/ /, "", $2); print $2 }' ;;
      esac
    } > "$m/linux-packages.txt"
  fi
  find "$m" -type f -empty -delete 2>/dev/null
}

# Names that a Windows or macOS disk can't hold as they are. The restore side
# reports these instead of failing on them.
portability_scan() {   # out → writes portability.tsv
  local out="$1"
  ( cd "$out" && find Configs Projects Browser_Profiles Media_Docs Game_Saves \( -type f -o -type l -o -type d \) -print 2>/dev/null ) |
    awk -v out="$out" '
      function base(p) { sub(/.*\//, "", p); return p }
      {
        b = base($0); up = toupper(b); sub(/\..*$/, "", up)
        if (b ~ /[<>:"\\|?*]/ || b ~ /[\001-\037]/ || b ~ /[ .]$/ || up ~ /^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])$/)
          print "windows-name\t" $0
        if (length($0) > 200) print "windows-long-path\t" $0
        l = tolower($0)
        if (l in seen && seen[l] != $0) print "case-collision\t" $0
        else seen[l] = $0
      }' > "$out/portability.tsv"
  ( cd "$out" && find Configs Projects Browser_Profiles Media_Docs Game_Saves -type l 2>/dev/null | awk '{ print "symlink\t" $0 }' ) >> "$out/portability.tsv"
  [ -s "$out/portability.tsv" ] || rm -f "$out/portability.tsv"
}

write_manifest() {   # out
  ( cd "$1" && find Configs Projects Browser_Profiles Media_Docs Game_Saves -type f -print0 2>/dev/null |
      xargs -0 -r sh -c 'if command -v shasum >/dev/null; then shasum -a 256 "$@"; else sha256sum "$@"; fi' sh ) > "$1/MANIFEST.sha256"
}

write_report() {   # out items-file
  local out="$1" items="$2" hint rel label src
  {
    printf '# Migration backup\n\nMade on %s by migrate.sh %s on %s (%s).\n\n' "$(date '+%Y-%m-%d %H:%M')" "$VERSION" "$(os_name "$OS")" "$(uname -sr)"
    printf '## What is in it\n\n| Item | From | Size |\n|---|---|---|\n'
    while IFS=$'\t' read -r hint rel label src; do
      printf '| %s | `%s` | %s |\n' "$label" "$(pretty "$src")" "$(human_kb "$(size_kb "$out/$rel")")"
    done < "$items"
    printf '\n## Left out on purpose\n\n'
    printf -- '- Caches and things a tool rebuilds: %s\n' "$(printf '%s' "$EXCL_PROJECT" | sed 's/ /, /g')"
    printf -- '- Browser passwords and cookies for Chrome, Edge, Brave and other Chromium browsers: they are encrypted to this computer. Only bookmarks are saved; sign in on the new computer to bring the rest back.\n'
    printf -- '- Programs themselves. `Configs/manifests` lists what was installed; the restore matches it to the new OS.\n'
    if [ -f "$out/portability.tsv" ]; then
      printf '\n## Names another OS may not accept\n\n'
      printf 'Windows refuses some names (`:` `?` `*`, trailing dots, CON, NUL ...) and macOS and Windows treat `File` and `file` as the same name. These files are in the backup; restoring onto those systems skips or renames them and says so.\n\n'
      printf '| Problem | Path |\n|---|---|\n'
      awk -F'\t' 'NR <= 200 { printf "| %s | `%s` |\n", $1, $2 }' "$out/portability.tsv"
    fi
    printf '\n**This folder holds your SSH keys, tokens and passwords files. Keep it private and delete it once the new computer is set up.**\n'
  } > "$out/MIGRATION_REPORT.md"
}

run_backup() {
  local items total_kb avail hint rel label src n=0 kb
  OUT="${OUT:-$HOME/migration_backup}"
  case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
  printf '\n%s%sMigration Assistant%s %s· backup %s · %s%s\n' "$B" "$ACC" "$R" "$D" "$VERSION" "$(os_name "$OS")" "$R"
  [ "$DRY" = 1 ] && info "Dry run: nothing will be written."

  step "Looking for things to bring"
  items="$(mktemp "${TMPDIR:-/tmp}/migrate_items.XXXXXX")"
  scan_items > "$items"
  # Never back up the backup.
  awk -F'\t' -v o="$OUT" 'index($4 "/", o "/") != 1' "$items" > "$items.x" && mv "$items.x" "$items"
  [ -s "$items" ] || die "Found nothing to back up."

  while IFS=$'\t' read -r hint rel label src; do
    kb="$(item_kb "$hint" "$src")"
    if [ "$UI" = 1 ]; then ev item "$hint" "${rel%%/*}" "$label" "$((${kb:-0} * 1024))" "$src"
    else printf '  %-34s %s%s%s\n' "$label" "$D" "$(human_kb "$kb")" "$R"; fi
  done < "$items"

  # Choose
  if [ -n "$ONLY" ]; then
    awk -F'\t' -v w="$ONLY" '{ split($2, c, "/"); if (index(w, "," $1 ",") || index(w, "," c[1] ",")) print }' "$items" > "$items.x"
  elif ask "Back up all of it?" y; then
    cp "$items" "$items.x"
  else
    : > "$items.x"
    while IFS=$'\t' read -r hint rel label src <&3; do
      ask "Include $label ($(human_kb "$(item_kb "$hint" "$src")"))?" y && printf '%s\t%s\t%s\t%s\n' "$hint" "$rel" "$label" "$src" >> "$items.x"
    done 3< "$items"
  fi
  mv "$items.x" "$items"
  [ -s "$items" ] || die "Nothing selected."

  total_kb=0
  while IFS=$'\t' read -r hint rel label src; do kb="$(item_kb "$hint" "$src")"; total_kb=$((total_kb + ${kb:-0})); done < "$items"

  if [ "$DRY" = 1 ]; then
    step "Would write"
    while IFS=$'\t' read -r hint rel label src; do info "$(pretty "$src") → $(pretty "$OUT/$rel")"; done < "$items"
    rm -f "$items"; say ""; return 0
  fi

  if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
    [ -f "$OUT/restore-map.tsv" ] || die "$(pretty "$OUT") exists and isn't a backup. Pick another place with --out."
    [ "$REPLACE" = 1 ] || ask "Replace the old backup in $(pretty "$OUT")?" n || die "Stopped. Move the old backup or use --out."
    rm -rf "$OUT" || die "Couldn't remove the old backup."
  fi
  mkdir -p "$OUT" || die "Can't create $(pretty "$OUT")"
  chmod 700 "$OUT"
  avail="$(df -Pk "$OUT" | awk 'NR == 2 { print $4 }')"
  if [ -n "$avail" ] && [ "$total_kb" -gt "$avail" ]; then
    die "Not enough space: about $(human_kb "$total_kb") needed, $(human_kb "$avail") free. Use --out on a bigger drive."
  fi
  LOG="$OUT/backup.log"; log "migrate.sh $VERSION backup on $(uname -sr)"

  step "Copying about $(human_kb "$total_kb")"
  : > "$OUT/restore-map.tsv"
  local i=0 count; count="$(wc -l < "$items" | tr -d ' ')"
  while IFS=$'\t' read -r hint rel label src; do
    i=$((i + 1)); [ "$UI" = 1 ] && ev progress "$i" "$count" "$label"
    if backup_item "$hint" "$rel" "$label" "$src" "$OUT"; then
      printf '%s\t%s\t%s\t%s\n' "$hint" "$rel" "$label" "$src" >> "$OUT/restore-map.tsv"
      ok "$label"; n=$((n + 1))
    else
      fail "$label couldn't be copied (details in $(pretty "$LOG"))"
    fi
  done < "$items"

  step "Finishing"
  backup_manifests "$OUT"
  printf '%s\n' "$OS" > "$OUT/source-os.txt"
  printf '%s\n' "$HOME" > "$OUT/source-home.txt"
  portability_scan "$OUT"
  [ -f "$OUT/portability.tsv" ] && warn "$(plural "$(wc -l < "$OUT/portability.tsv" | tr -d ' ')" name) may need renaming on another OS (listed in MIGRATION_REPORT.md)"
  write_manifest "$OUT"; ok "Checksums for $(plural "$(wc -l < "$OUT/MANIFEST.sha256" | tr -d ' ')" file)"
  write_report "$OUT" "$items"
  # The restore tools travel with the backup, so the new computer needs nothing else.
  for f in migrate.sh migrate.ps1 Migrate.cmd apps.tsv; do
    [ -f "$SCRIPT_DIR/$f" ] && cp -p "$SCRIPT_DIR/$f" "$OUT/"
  done
  [ -f "$OUT/migrate.ps1" ] || warn "migrate.ps1 isn't next to this script, so the backup can't restore onto Windows by itself"
  apparent_kb "$OUT" | awk '{ print $1 * 1024 }' > "$OUT/transfer-size.txt"
  rm -f "$items"

  step "Done"
  ok "$(plural "$n" item) backed up to $(pretty "$OUT") ($(human_kb "$(size_kb "$OUT")"))"
  [ "$FAILURES" -gt 0 ] && fail "$(plural "$FAILURES" item) failed. Details in $(pretty "$LOG")"
  if [ "$UI" = 1 ]; then ev result backup "$OUT"; ev result log "$LOG"; return 0; fi
  printf '\n%sOn the new computer%s\n' "$B" "$R"
  printf '  %s1.%s Copy %s over (USB drive, network share), or pull it over SSH from there.\n' "$ACC" "$R" "$(pretty "$OUT")"
  printf '  %s2.%s macOS or Linux: %sbash migrate.sh restore%s inside the folder\n' "$ACC" "$R" "$B" "$R"
  printf '     Windows: double-click %sMigrate.cmd%s inside the folder\n' "$B" "$R"
  printf '\n  %sThe backup holds keys and passwords. Delete it once you are done.%s\n\n' "$D" "$R"
  [ "$FAILURES" -eq 0 ]
}

# ════════════════════════════════ RESTORE ═══════════════════════════════
#
#  place SRC DST
#    DST missing (or an empty folder)  → SRC is moved/copied there whole
#    DST exists                        → folders merge file by file; identical
#                                        files are skipped; different ones are
#                                        saved as "name (from Windows).ext"

conflict_name() {
  local p="$1" dir base ext="" n=1 cand
  dir="$(dirname "$p")"; base="$(basename "$p")"
  case "$base" in
    .*.*|[!.]*.*) ext=".${base##*.}"; base="${base%.*}" ;;
  esac
  cand="$dir/$base (from $SRC_LABEL)$ext"
  while [ -e "$cand" ]; do
    n=$((n + 1)); cand="$dir/$base (from $SRC_LABEL $n)$ext"
  done
  printf '%s' "$cand"
}

tcc_check() {
  # macOS asks before Terminal may write into Desktop, Documents and Downloads.
  is_mac || return 0
  case "$1" in
    "$HOME/Desktop"*|"$HOME/Documents"*|"$HOME/Downloads"*)
      if [ "$TCC_HINT" = 0 ]; then
        TCC_HINT=1
        later "If macOS blocked Terminal from Desktop/Documents/Downloads: System Settings › Privacy & Security › Files and Folders (or Full Disk Access) › allow Terminal, then run this script again. It picks up where it left off."
      fi ;;
  esac
}

xfer() {
  mkdir -p "$(dirname "$2")" 2>/dev/null || { tcc_check "$2"; return 1; }
  if [ "$MODE" = move ]; then
    mv "$1" "$2" 2>>"$LOG" || { tcc_check "$2"; return 1; }
  else
    cp -pR "$1" "$2" 2>>"$LOG" || { tcc_check "$2"; return 1; }
  fi
}

count_files() { find "$1" \( -type f -o -type l \) 2>/dev/null | wc -l | tr -d ' '; }

place_file() {
  local src="$1" dst="$2" alt
  if [ -e "$dst" ] || [ -L "$dst" ]; then
    if { [ -L "$src" ] && [ "$(readlink "$src")" = "$(readlink "$dst" 2>/dev/null)" ]; } ||
       { [ ! -L "$src" ] && [ ! -L "$dst" ] && cmp -s "$src" "$dst"; }; then
      SAME=$((SAME + 1))
      [ "$MODE" = move ] && rm -f "$src"
      return 0
    fi
    alt="$(conflict_name "$dst")"
    if xfer "$src" "$alt"; then
      CONFLICTS=$((CONFLICTS + 1)); FILES=$((FILES + 1))
      log "conflict: kept $(pretty "$dst"); incoming version saved as $(basename "$alt")"
      LAST_CONFLICT="$alt"
    else
      fail "Couldn't write $(pretty "$alt")"; return 1
    fi
  else
    if xfer "$src" "$dst"; then FILES=$((FILES + 1)); else fail "Couldn't write $(pretty "$dst")"; return 1; fi
  fi
}

merge_dir() {
  local src="$1" dst="$2" f
  while IFS= read -r -d '' f; do
    place_file "$f" "$dst/${f#"$src"/}"
  done < <(find "$src" \( -type f -o -type l \) -print0 2>/dev/null)
  [ "$MODE" = move ] && find "$src" -depth -type d -empty -exec rmdir {} \; 2>/dev/null
  return 0
}

place() {
  local src="$1" dst="$2" n
  LAST_CONFLICT=""
  [ -e "$src" ] || { warn "Missing from the backup: ${src#"$DIR"/}"; return 1; }
  if [ "$DRY" = 1 ]; then
    info "would put ${src#"$DIR"/} → $(pretty "$dst")"; return 0
  fi
  if [ -d "$src" ]; then
    if [ ! -e "$dst" ] || { [ -d "$dst" ] && [ -z "$(ls -A "$dst" 2>/dev/null)" ]; }; then
      [ -d "$dst" ] && rmdir "$dst" 2>/dev/null
      n="$(count_files "$src")"
      if xfer "$src" "$dst"; then FILES=$((FILES + n)); else fail "Couldn't write $(pretty "$dst")"; return 1; fi
    else
      merge_dir "$src" "$dst"
    fi
  else
    place_file "$src" "$dst"
  fi
}

# A previous run's destinations, so re-running merges instead of duplicating.
state_has() { [ -f "$STATE" ] && grep -qxF -- "$1" "$STATE"; }
state_add() { [ "$DRY" = 1 ] || { state_has "$1" || printf '%s\n' "$1" >> "$STATE"; }; }

# Pick a destination for something that must not be merged into an unrelated folder.
fresh_dest() {
  local d="$1"
  if [ -e "$d" ] && [ -n "$(ls -A "$d" 2>/dev/null)" ] && ! state_has "$d"; then
    conflict_name "$d"
  else
    printf '%s' "$d"
  fi
}

is_text()  { [ -s "$1" ] && LC_ALL=C grep -Iq . "$1" 2>/dev/null; }
# Windows line endings break shell and ssh config on Unix. Only touch files from Windows.
strip_cr() {
  [ "$DRY" = 1 ] && return 0
  [ "$SRC_OS" = windows ] || return 0
  is_text "$1" || return 0
  LC_ALL=C grep -q $'\r' "$1" 2>/dev/null || return 0
  local t; t="$(mktemp)"; LC_ALL=C tr -d '\r' < "$1" > "$t" && cat "$t" > "$1"; rm -f "$t"
}
sed_inplace() {  # sed_inplace FILE sed-args...   (portable: BSD and GNU sed differ on -i)
  local f="$1" t; shift
  [ "$DRY" = 1 ] && return 0
  is_text "$f" || return 0
  t="$(mktemp)"
  if LC_ALL=C sed -E "$@" "$f" > "$t"; then cat "$t" > "$f"; fi
  rm -f "$t"
}

# Comment out config lines that point at Windows paths or .exe files.
WINPATH='([A-Za-z]:[\\/]|\\\\\.\\pipe|\.exe([[:space:]"]|$))'

# Point paths under the old home folder at this one (macOS ⇄ Linux, or a new user name).
fix_home() {
  local f="$1" old new
  [ "$SRC_OS" != windows ] && [ -n "$SRC_HOME" ] && [ "$SRC_HOME" != "$HOME" ] || return 0
  old="$(printf '%s' "$SRC_HOME" | sed 's/[][\.*^$#+?(){}|]/\\&/g')"
  new="$(printf '%s' "$HOME" | sed 's/[&#\\]/\\&/g')"
  sed_inplace "$f" -e "s#$old(/|\"|'|[[:space:]]|$)#$new\\1#g"
}

# Which credential helper git should use here.
git_helper() { if is_mac; then echo osxkeychain; else echo "cache --timeout=28800"; fi; }

# ───────────────────────────── handlers ─────────────────────────────────

restore_projects() {
  local src="$1" rel="${2#Projects/}" dst
  dst="$(fresh_dest "$PROJECTS_DIR/$rel")"
  place "$src" "$dst" || return 1
  state_add "$dst"
  [ "$DRY" = 1 ] && return 0
  fix_repo "$dst"
}

fix_repo() {
  local d="$1" meta path n
  [ -e "$d/.git" ] || return 0
  REPOS=$((REPOS + 1))
  if ! have_git; then
    if is_mac; then later "Install Xcode Command Line Tools (xcode-select --install), then run this script again to tidy up git repos."
    else later "Install git ($(install_hint git git)), then run this script again to tidy up git repos."; fi
    return 0
  fi

  if [ "$SRC_OS" = windows ]; then
    # Windows can't store the executable bit, so put it back from git's index.
    git -C "$d" -c core.quotePath=false ls-files -s 2>/dev/null |
      while IFS=$'\t' read -r meta path; do
        case "$meta" in 100755\ *) [ -f "$d/$path" ] && chmod +x "$d/$path" ;; esac
      done

    # Settings git for Windows writes into every repo.
    [ "$(git -C "$d" config --local core.filemode 2>/dev/null)" = "false" ] && git -C "$d" config --local --unset core.filemode
    [ "$(git -C "$d" config --local core.autocrlf 2>/dev/null)" = "true" ]  && git -C "$d" config --local core.autocrlf input
    if [ "$(git -C "$d" config --local core.symlinks 2>/dev/null)" = "false" ]; then
      git -C "$d" config --local --unset core.symlinks
      # Symlinks were checked out on Windows as small text files; recreate the real links.
      git -C "$d" -c core.quotePath=false ls-files -s 2>/dev/null |
        while IFS=$'\t' read -r meta path; do
          case "$meta" in 120000\ *)
            [ -f "$d/$path" ] && [ ! -L "$d/$path" ] && rm -f "$d/$path" && git -C "$d" checkout -- "$path" 2>/dev/null ;;
          esac
        done
    fi
  fi

  n="$(git -C "$d" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${n:-0}" -gt 0 ]; then
    info "$(basename "$d"): $n uncommitted changes (carried over from the $(os_name "$SRC_OS"))"
  fi
}

restore_gitconfig() {
  local f="$1" helper
  helper="$(git_helper)"
  strip_cr "$f"
  fix_home "$f"
  # Keychain helpers are per OS; a same-OS move keeps whatever was set up.
  [ "$SRC_OS" != "$OS" ] && sed_inplace "$f" \
    -e "s/^([[:space:]]*helper[[:space:]]*=[[:space:]]*).*(manager|wincred|osxkeychain|libsecret|gnome-keyring).*$/\\1$helper/"
  sed_inplace "$f" \
    -e 's/^([[:space:]]*autocrlf[[:space:]]*=[[:space:]]*)[Tt]rue[[:space:]]*$/\1input/' \
    -e "\#^[[:space:]]*[A-Za-z][A-Za-z0-9.-]*[[:space:]]*=.*$WINPATH#s/^/# disabled by migration (Windows path): /"
  if [ "$DRY" = 0 ] && grep -q '^# disabled by migration.*excludes[Ff]ile' "$f" \
     && { [ -f "$HOME/.gitignore_global" ] || [ -f "$(dirname "$f")/.gitignore_global" ]; }; then
    printf '\n[core]\n\texcludesfile = ~/.gitignore_global\n' >> "$f"
  fi
  if grep -q 'helper = osxkeychain' "$f" 2>/dev/null; then
    later "Git now stores passwords in the macOS keychain. The first push asks once."
  elif grep -q 'helper = cache' "$f" 2>/dev/null; then
    later "Git remembers passwords for 8 hours. To keep them in your keyring instead, set credential.helper to libsecret (Git Credential Manager also works)."
  fi
  place "$f" "$HOME/.gitconfig"
  if [ -n "${LAST_CONFLICT:-}" ]; then
    later "You already had a ~/.gitconfig. The incoming one is $(pretty "$LAST_CONFLICT"): copy over the parts you want."
  fi
}

restore_dotfiles() {
  local src="$1" f name
  for f in "$src"/.[!.]* "$src"/..?* "$src"/*; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"
    strip_cr "$f"
    case "$name" in
      .gitconfig)
        restore_gitconfig "$f" ;;
      .wslconfig|.minttyrc)
        place "$f" "$EXTRAS/Settings/Dotfiles/$name" ;;
      .bashrc|.bash_profile|.bash_aliases|.profile|.zshrc|.zprofile|.zshenv)
        fix_home "$f"
        # Check before placing: in move mode the file is gone afterwards.
        if [ "$SRC_OS" = windows ]; then
          is_mac && later "macOS uses zsh. Your Git Bash files ($name) are in ~; copy what you need into ~/.zshrc."
        elif [ "$SRC_OS" != "$OS" ] && grep -qE '(^|[^[:alnum:]_-])(brew|apt|apt-get|dnf|pacman)([^[:alnum:]_-]|$)|homebrew|/opt/local|/snap/' "$f" 2>/dev/null; then
          later "$name came from a $(os_name "$SRC_OS") and mentions tools installed the $(os_name "$SRC_OS") way (Homebrew, apt ...). Check it."
        fi
        place "$f" "$HOME/$name"
        [ -n "${LAST_CONFLICT:-}" ] && later "You already had ~/$name. The incoming one is $(pretty "$LAST_CONFLICT")." ;;
      .netrc|.git-credentials|.pypirc|.npmrc)
        # Secrets: lock down both the restored file and any "(from ...)" copy.
        place "$f" "$HOME/$name" && [ "$DRY" = 0 ] && chmod 600 "$HOME/$name" ${LAST_CONFLICT:+"$LAST_CONFLICT"} 2>/dev/null ;;
      *)
        place "$f" "$HOME/$name" ;;
    esac
  done
}

restore_ssh() {
  local src="$1" dst="$HOME/.ssh" f name keys=""
  [ "$DRY" = 0 ] && { mkdir -p "$dst"; chmod 700 "$dst"; }
  while IFS= read -r -d '' f; do
    name="${f#"$src"/}"
    strip_cr "$f"
    case "$name" in
      config)
        fix_home "$f"
        sed_inplace "$f" \
          -e 's#^([[:space:]]*[Ii]dentity[Ff]ile[[:space:]]+)"[A-Za-z]:[\\/][Uu]sers[\\/][^\\/]+[\\/]\.ssh[\\/]([^"]*)"#\1~/.ssh/\2#' \
          -e 's#^([[:space:]]*[Ii]dentity[Ff]ile[[:space:]]+)[A-Za-z]:[\\/][Uu]sers[\\/][^\\/]+[\\/]\.ssh[\\/]#\1~/.ssh/#' \
          -e '/^[[:space:]]*[Ii]dentity[Ff]ile/s#\\#/#g' \
          -e "\#^[[:space:]]*[A-Za-z]+[[:space:]]+.*$WINPATH#s/^/# disabled by migration (Windows path): /"
        # UseKeychain is Apple-only; other OpenSSH builds refuse to start with it.
        is_mac || sed_inplace "$f" -e 's/^([[:space:]]*[Uu]se[Kk]eychain[[:space:]].*)$/# disabled by migration (macOS only): \1/'
        place "$f" "$dst/config"
        [ -n "${LAST_CONFLICT:-}" ] && later "You already had ~/.ssh/config. The incoming one is $(pretty "$LAST_CONFLICT")."
        ;;
      known_hosts)
        if [ "$DRY" = 1 ]; then info "would merge known_hosts"
        elif [ -f "$dst/known_hosts" ]; then
          grep -vxF -f "$dst/known_hosts" "$f" >> "$dst/known_hosts" 2>/dev/null
          [ "$MODE" = move ] && rm -f "$f"
        else
          place "$f" "$dst/known_hosts"
        fi ;;
      known_hosts.old|*.log|agent.*) ;;
      *)
        place "$f" "$dst/$name"
        case "$name" in
          *.pub|authorized_keys|*/*) ;;
          *) grep -q 'PRIVATE KEY' "$dst/$name" 2>/dev/null && keys="$keys ~/.ssh/$name" ;;
        esac ;;
    esac
  done < <(find "$src" -type f -print0 2>/dev/null)
  if [ "$DRY" = 0 ]; then
    while IFS= read -r -d '' f; do
      case "$(basename "$f")" in
        *.pub|known_hosts*|authorized_keys) chmod 644 "$f" ;;
        *) chmod 600 "$f" ;;
      esac
    done < <(find "$dst" -type f -print0 2>/dev/null)
    # Fedora and other SELinux systems refuse keys with the wrong label.
    have restorecon && restorecon -R "$dst" 2>/dev/null
  fi
  if [ -n "$keys" ] && is_mac; then
    later "Save your SSH key passphrases in the macOS keychain:  ssh-add --apple-use-keychain$keys"
  fi
}

restore_gnupg() {
  local src="$1" dst="$HOME/.gnupg" f
  for f in "$src"/*.conf; do
    [ -f "$f" ] && { strip_cr "$f"; fix_home "$f"; sed_inplace "$f" -e "\#$WINPATH#s/^/# disabled by migration (Windows path): /"
      # pinentry programs differ per OS; let gpg pick this one's default.
      [ "$SRC_OS" != "$OS" ] && sed_inplace "$f" -e 's/^([[:space:]]*pinentry-program[[:space:]].*)$/# disabled by migration: \1/'; }
  done
  if [ -d "$dst" ] && [ -n "$(ls -A "$dst" 2>/dev/null)" ] && ! state_has "$dst"; then
    dst="$HOME/.gnupg-from-$SRC_OS"
    later "You already had a GnuPG keyring. Import the old keys with:  gpg --homedir ~/.gnupg-from-$SRC_OS --export-secret-keys --armor | gpg --import"
  fi
  place "$src" "$dst" && state_add "$dst"
  [ "$DRY" = 0 ] && chmod -R go-rwx "$dst" 2>/dev/null
  have gpg || later "Install GnuPG to use your keys:  $(install_hint "gnupg pinentry-mac" gnupg)"
}

restore_cloud_cli() {
  local src="$1" leaf dst store
  leaf="$(basename "$src")"
  case "$leaf" in
    aws)    dst="$HOME/.aws" ;;
    kube)   dst="$HOME/.kube" ;;
    azure)  dst="$HOME/.azure" ;;
    gh)     dst="$XCONFIG/gh" ;;
    docker)
      dst="$HOME/.docker"
      if [ -f "$src/config.json" ]; then
        if is_mac; then store="osxkeychain"; else store=""; fi
        if [ -n "$store" ]; then
          sed_inplace "$src/config.json" -e 's/"credsStore"[[:space:]]*:[[:space:]]*"[^"]*"/"credsStore": "'"$store"'"/'
        else
          # No keychain helper is guaranteed on Linux; docker falls back to config.json.
          sed_inplace "$src/config.json" -e 's/"credsStore"[[:space:]]*:[[:space:]]*"[^"]*",?//'
        fi
      fi ;;
    *)      dst="$EXTRAS/Settings/$leaf" ;;
  esac
  [ "$DRY" = 0 ] && find "$src" -type f -size -1024k 2>/dev/null | while IFS= read -r f; do strip_cr "$f"; fix_home "$f"; done
  place "$src" "$dst"
  [ "$DRY" = 0 ] && chmod -R go-rwx "$dst" 2>/dev/null
  if [ "$DRY" = 0 ] && grep -rqE '[A-Za-z]:\\' "$dst" 2>/dev/null; then
    warn "$(pretty "$dst") still mentions Windows paths (C:\\…). Edit those entries."
  fi
}

restore_xdg() {   # SRC name
  local src="$1" name; name="$(basename "$src")"
  if [ -d "$src" ]; then
    find "$src" -type f -size -1024k 2>/dev/null | while IFS= read -r f; do fix_home "$f"; done
  else
    fix_home "$src"
  fi
  place "$src" "$XCONFIG/$name"
}

app_name() { case "$1" in vscode) echo "VS Code" ;; vscode-insiders) echo "VS Code Insiders" ;; cursor) echo "Cursor" ;; vscodium) echo "VSCodium" ;; *) echo "$1" ;; esac; }

restore_editor() {   # SRC hint
  local src="$1" hint="$2" cli bundle manifest ext list n=0 bin=""
  case "$hint" in
    vscode)          cli=code;          bundle="/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"; manifest=vscode-extensions.txt ;;
    vscode-insiders) cli=code-insiders; bundle="/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/bin/code"; manifest=code-insiders-extensions.txt ;;
    cursor)          cli=cursor;        bundle="/Applications/Cursor.app/Contents/Resources/app/bin/cursor"; manifest=cursor-extensions.txt ;;
    vscodium)        cli=codium;        bundle="/Applications/VSCodium.app/Contents/Resources/app/bin/codium"; manifest=vscodium-extensions.txt ;;
  esac
  place "$src" "$(path_for "$hint")"
  [ -n "${LAST_CONFLICT:-}" ] && later "$(app_name "$hint"): you already had settings; incoming copies were saved with “(from $SRC_LABEL)” in the name."
  list="$DIR/Configs/manifests/$manifest"
  [ -s "$list" ] || return 0
  if have "$cli"; then bin="$(command -v "$cli")"; elif is_mac && [ -x "$bundle" ]; then bin="$bundle"; fi
  if [ -z "$bin" ]; then
    later "Install $(app_name "$hint"), then run this script with --only $hint to add your $(wc -l < "$list" | tr -d ' ') extensions."
    return 0
  fi
  [ "$DRY" = 1 ] && { info "would install $(wc -l < "$list" | tr -d ' ') $(app_name "$hint") extensions"; return 0; }
  if ask "Install your $(wc -l < "$list" | tr -d ' ') $(app_name "$hint") extensions?" y; then
    while IFS= read -r ext; do
      ext="$(printf '%s' "$ext" | tr -d '\r' | sed 's/@.*$//')"
      [ -n "$ext" ] || continue
      if "$bin" --install-extension "$ext" --force </dev/null >/dev/null 2>&1; then n=$((n + 1)); else warn "Extension not installed: $ext"; fi
    done < "$list"
    ok "$n $(app_name "$hint") extensions installed"
  fi
}

restore_fonts() {
  local src="$1" f n=0 skipped=0 dst
  dst="$(path_for fonts)"
  while IFS= read -r -d '' f; do
    case "$(printf '%s' "$f" | tr '[:upper:]' '[:lower:]')" in
      *.ttf|*.otf|*.ttc|*.otc) place "$f" "$dst/$(basename "$f")" && n=$((n + 1)) ;;
      *) skipped=$((skipped + 1)) ;;
    esac
  done < <(find "$src" -type f -print0 2>/dev/null)
  [ "$skipped" -gt 0 ] && info "$skipped font files in formats this OS can't use (.fon/.fnt/.dfont) left out"
  [ "$DRY" = 0 ] && [ "$n" -gt 0 ] && [ "$OS" = linux ] && have fc-cache && fc-cache -f "$dst" >/dev/null 2>&1
  return 0
}

mozilla_profiles() {   # profiles.ini → lines of "name<TAB>isrelative<TAB>path"
  LC_ALL=C tr -d '\r' < "$1" | awk -F= '
    function flush() { if (inp && path != "") print name "\t" rel "\t" path }
    /^\[Profile[0-9]+\]/ { flush(); inp = 1; name = ""; path = ""; rel = "1"; next }
    /^\[/                { flush(); inp = 0; next }
    inp && $1 == "Name"       { name = substr($0, 6) }
    inp && $1 == "Path"       { path = substr($0, 6) }
    inp && $1 == "IsRelative" { rel = $2 }
    END { flush() }'
}

restore_mozilla() {   # SRC hint label
  local src="$1" hint="$2" label="$3" app proc base ini name rel path pdir newbase dest n tries=0 added=0 sub
  case "$hint" in
    firefox)     app="Firefox";     proc="firefox" ;;
    zen)         app="Zen";         proc="zen" ;;
    thunderbird) app="Thunderbird"; proc="thunderbird" ;;
  esac
  base="$(path_for "$hint")"; sub="$(profile_sub)"
  ini="$src/profiles.ini"
  [ -f "$ini" ] || { warn "$label: no profiles.ini in the backup; keeping it in Extras"; place "$src" "$EXTRAS/Browser profiles/$label"; return; }

  while [ "$DRY" = 0 ] && pgrep -xi "$proc" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -gt 3 ] || ! ask "$app is open. Quit it, then continue?" y; then
      warn "$label skipped because $app is running. Run again with --only $hint."
      return 1
    fi
    sleep 1
  done

  [ "$DRY" = 0 ] && mkdir -p "$base/$sub"
  if [ "$DRY" = 0 ] && [ ! -f "$base/profiles.ini" ]; then
    printf '[General]\nStartWithLastProfile=1\nVersion=2\n' > "$base/profiles.ini"
  fi

  while IFS=$'\t' read -r name rel path; do
    path="$(printf '%s' "$path" | tr '\\' '/')"
    if [ "$rel" != "1" ]; then warn "$label profile “$name” lived outside the app folder ($path) and wasn't backed up"; continue; fi
    pdir="$src/$path"
    [ -d "$pdir" ] || continue
    newbase="$(basename "$pdir")-$SRC_OS"
    dest="$base/$sub$newbase"
    if [ -e "$dest" ] && ! state_has "$dest"; then
      n=2; while [ -e "$base/$sub$newbase-$n" ]; do n=$((n + 1)); done
      newbase="$newbase-$n"; dest="$base/$sub$newbase"
    fi
    place "$pdir" "$dest" || continue
    state_add "$dest"
    [ "$DRY" = 1 ] && continue
    rm -rf "$dest/compatibility.ini" "$dest/parent.lock" "$dest/.parentlock" "$dest/lock" "$dest/startupCache" 2>/dev/null
    if ! grep -qxF "Path=$sub$newbase" "$base/profiles.ini"; then
      n=0; while grep -q "^\[Profile$n\]" "$base/profiles.ini"; do n=$((n + 1)); done
      if grep -q '^\[Profile' "$base/profiles.ini"; then
        printf '\n[Profile%d]\nName=%s (%s)\nIsRelative=1\nPath=%s%s\n' "$n" "${name:-default}" "$SRC_LABEL" "$sub" "$newbase" >> "$base/profiles.ini"
      else
        printf '\n[Profile%d]\nName=%s (%s)\nIsRelative=1\nPath=%s%s\nDefault=1\n' "$n" "${name:-default}" "$SRC_LABEL" "$sub" "$newbase" >> "$base/profiles.ini"
      fi
    fi
    added=$((added + 1))
  done < <(mozilla_profiles "$ini")

  if [ "$added" -gt 0 ]; then
    ok "$label: $(plural "$added" profile) registered"
    if [ "$hint" = thunderbird ]; then
      later "Thunderbird: open Help › Troubleshooting Information › about:profiles and make the “($SRC_LABEL)” profile the default. Your mail, accounts and filters are in it."
    else
      later "$label: open about:profiles in the address bar and click “Set as default profile” on the “($SRC_LABEL)” one. Bookmarks, history, passwords and extensions come with it."
    fi
    case "$base" in */snap/*|*/.var/app/*) later "$label here is a Snap/Flatpak; if the profile doesn't show up, open $label once, close it, and run this script again with --only $hint." ;; esac
  fi
}

export_bookmarks() {   # USERDATA OUTDIR LABEL → prints number of files written
  local ud="$1" out="$2" label="$3" js
  mkdir -p "$out"
  if is_mac && have osascript; then
    # osascript, not python3: on a fresh Mac python3 is a stub that pops up an installer.
    js="$(mktemp "${TMPDIR:-/tmp}/bm.XXXXXX")"
    cat > "$js" <<'JXA'
ObjC.import('Foundation');
function run(argv) {
  var ud = argv[0], out = argv[1], label = argv[2];
  var fm = $.NSFileManager.defaultManager;
  function read(p) {
    var s = $.NSString.stringWithContentsOfFileEncodingError(p, $.NSUTF8StringEncoding, null);
    return (s && !s.isNil()) ? ObjC.unwrap(s) : null;
  }
  function esc(s) { return String(s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;'); }
  var names = {};
  try { var ls = JSON.parse(read(ud + '/Local State')); var ic = ls.profile.info_cache; for (var k in ic) names[k] = ic[k].name; } catch (e) {}
  var dirs = ObjC.deepUnwrap(fm.contentsOfDirectoryAtPathError(ud, null)) || [];
  var count = 0;
  dirs.forEach(function (d) {
    var raw = read(ud + '/' + d + '/Bookmarks'); if (!raw) return;
    var j; try { j = JSON.parse(raw); } catch (e) { return; }
    var html = ['<!DOCTYPE NETSCAPE-Bookmark-file-1>', '<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">', '<TITLE>Bookmarks</TITLE>', '<H1>Bookmarks</H1>', '<DL><p>'];
    function walk(node, depth) {
      var pad = new Array(depth + 1).join('    ');
      if (node.type === 'url') { html.push(pad + '<DT><A HREF="' + esc(node.url) + '">' + esc(node.name) + '</A>'); return; }
      if (!node.children) return;
      html.push(pad + '<DT><H3>' + esc(node.name) + '</H3>'); html.push(pad + '<DL><p>');
      node.children.forEach(function (c) { walk(c, depth + 1); });
      html.push(pad + '</DL><p>');
    }
    var roots = j.roots || {};
    ['bookmark_bar', 'other', 'synced'].forEach(function (r) { if (roots[r]) walk(roots[r], 1); });
    html.push('</DL><p>');
    var pname = String(names[d] || d).replace(/[\/:\\]/g, '-');
    $(html.join('\n')).writeToFileAtomicallyEncodingError(out + '/' + label + ' - ' + pname + '.html', true, $.NSUTF8StringEncoding, null);
    count++;
  });
  return String(count);
}
JXA
    osascript -l JavaScript "$js" "$ud" "$out" "$label" 2>>"$LOG"
    rm -f "$js"
  elif have python3; then
    python3 - "$ud" "$out" "$label" <<'PY' 2>>"$LOG"
import html, json, os, re, sys
ud, out, label = sys.argv[1:4]
names = {}
try:
    with open(os.path.join(ud, "Local State"), encoding="utf-8") as fh:
        names = {k: v.get("name", k) for k, v in json.load(fh)["profile"]["info_cache"].items()}
except Exception:
    pass
count = 0
for d in sorted(os.listdir(ud)):
    p = os.path.join(ud, d, "Bookmarks")
    if not os.path.isfile(p):
        continue
    try:
        with open(p, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        continue
    lines = ['<!DOCTYPE NETSCAPE-Bookmark-file-1>', '<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">',
             '<TITLE>Bookmarks</TITLE>', '<H1>Bookmarks</H1>', '<DL><p>']
    def walk(node, depth):
        pad = "    " * depth
        if node.get("type") == "url":
            lines.append('%s<DT><A HREF="%s">%s</A>' % (pad, html.escape(node.get("url", "")), html.escape(node.get("name", ""))))
            return
        if "children" not in node:
            return
        lines.append("%s<DT><H3>%s</H3>" % (pad, html.escape(node.get("name", ""))))
        lines.append("%s<DL><p>" % pad)
        for c in node["children"]:
            walk(c, depth + 1)
        lines.append("%s</DL><p>" % pad)
    roots = data.get("roots", {})
    for r in ("bookmark_bar", "other", "synced"):
        if r in roots:
            walk(roots[r], 1)
    lines.append("</DL><p>")
    pname = re.sub(r'[/:\\]', "-", names.get(d, d))
    with open(os.path.join(out, "%s - %s.html" % (label, pname)), "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines))
    count += 1
print(count)
PY
  else
    echo 0
  fi
}

restore_chromium() {   # SRC label
  local src="$1" label="$2" n kb
  if [ "$DRY" = 1 ]; then info "would export $label bookmarks to $(pretty "$EXTRAS/Bookmarks")"; return 0; fi
  n="$(export_bookmarks "$src" "$EXTRAS/Bookmarks" "$label" | tail -n 1 | tr -dc '0-9')"
  if [ "${n:-0}" -gt 0 ]; then
    ok "$label: bookmarks from $(plural "$n" profile) saved as HTML in $(pretty "$EXTRAS/Bookmarks")"
    if is_mac; then
      later "Import bookmarks: Safari › File › Import From › Bookmarks HTML File (Chrome: Bookmarks › Import), and pick a file in $(pretty "$EXTRAS/Bookmarks")."
    else
      later "Import bookmarks: in your browser's bookmark manager choose Import › HTML file, and pick a file in $(pretty "$EXTRAS/Bookmarks")."
    fi
  fi
  later "$label: sign in on this computer to bring back passwords and extensions. They're encrypted to the old computer, so they can't be copied as files."
  # Backups made by migrate.sh hold only bookmarks; older Windows backups hold the whole profile.
  kb="$(size_kb "$src")"
  if [ "${kb:-0}" -gt 10240 ] && ask "Keep the raw $label profile ($(human_kb "$kb")) in $(pretty "$EXTRAS")? You'd only need it for manual recovery." n; then
    place "$src" "$EXTRAS/Browser profiles/$label"
  fi
}

restore_minecraft() {
  local src="$1" base e name w dst
  base="$(path_for minecraft-java)"
  for e in "$src"/* "$src"/.[!.]*; do
    [ -e "$e" ] || continue
    name="$(basename "$e")"
    case "$name" in
      launcher_*|*.exe|*.dll|*.jar|versions|libraries|assets|runtime|logs|crash-reports|webcache*) continue ;;
      saves)
        for w in "$e"/*; do
          [ -d "$w" ] || continue
          dst="$(fresh_dest "$base/saves/$(basename "$w")")"
          place "$w" "$dst" && state_add "$dst"
        done ;;
      *) place "$e" "$base/$name" ;;
    esac
  done
  later "Minecraft: install the launcher from minecraft.net; your worlds, resource packs and settings are already in place."
}

restore_prism() {
  local src="$1" f
  while IFS= read -r -d '' f; do
    strip_cr "$f"
    # Java lives somewhere else on every OS; let Prism find this one's.
    [ "$SRC_OS" != "$OS" ] && sed_inplace "$f" -e '/^JavaPath=/d' -e 's/^OverrideJavaLocation=true/OverrideJavaLocation=false/'
  done < <(find "$src" -name '*.cfg' -type f -print0 2>/dev/null)
  place "$src" "$(path_for prism)"
}

restore_steam() {
  local src="$1" steam
  steam="$(path_for steam)"
  if [ -d "$steam" ]; then
    place "$src" "$steam/userdata"
  else
    place "$src" "$EXTRAS/Game saves/Steam userdata"
    later "Steam: install it and sign in. Steam Cloud restores most saves; anything else is in $(pretty "$EXTRAS/Game saves/Steam userdata")."
  fi
}

restore_dolphin() {
  local src="$1" d base
  base="$(path_for dolphin)"
  for d in GC Wii StateSaves ScreenShots; do
    [ -d "$src/$d" ] && place "$src/$d" "$base/$d"
  done
  return 0
}

restore_archive() {   # SRC rel
  local src="$1" rel="$2" cat dst
  case "${rel%%/*}" in
    Configs)          cat="Settings" ;;
    Game_Saves)       cat="Game saves" ;;
    Browser_Profiles) cat="Browser profiles" ;;
    Media_Docs)       cat="Files" ;;
    Projects)         cat="Projects" ;;
    *)                cat="Other" ;;
  esac
  dst="$(fresh_dest "$EXTRAS/$cat/$(basename "$src")")"
  place "$src" "$dst" && state_add "$dst"
}

restore_entry() {   # hint rel label original
  local hint="$1" rel="$2" label="$3" src="$DIR/$2"
  local fails_before="$FAILURES" scratch="" saved_mode="$MODE"
  if [ -f "$STATE" ] && grep -qxF "done	$rel" "$STATE" && [ -z "$ONLY" ]; then
    return 0
  fi
  if [ ! -e "$src" ]; then
    warn "$label: not in this backup folder"; return 0
  fi
  printf '  %s›%s %s\n' "$D" "$R" "$label"
  # These handlers fix files (line endings, paths) before placing them.
  # In copy mode, work on a scratch copy so the backup itself stays untouched.
  if [ "$MODE" = copy ] && [ "$DRY" = 0 ]; then
    case "$hint" in
      dotfiles|ssh|gnupg|cloud-cli|prism|xdg-config)
        scratch="$(mktemp -d "${TMPDIR:-/tmp}/mmr.XXXXXX")"
        if cp -pR "$src" "$scratch/" 2>>"$LOG"; then
          src="$scratch/$(basename "$src")"; MODE=move
        else
          rm -rf "$scratch"; fail "$label: couldn't make a working copy (disk full?); skipped"; return 0
        fi ;;
    esac
  fi
  case "$hint" in
    projects)        restore_projects "$src" "$rel" ;;
    dotfiles)        restore_dotfiles "$src" ;;
    ssh)             restore_ssh "$src" ;;
    gnupg)           restore_gnupg "$src" ;;
    cloud-cli)       restore_cloud_cli "$src" ;;
    xdg-config)      restore_xdg "$src" ;;
    vscode|vscode-insiders|cursor|vscodium) restore_editor "$src" "$hint" ;;
    sublime)         place "$src" "$(path_for sublime)" ;;
    fonts)           restore_fonts "$src" ;;
    firefox|zen|thunderbird) restore_mozilla "$src" "$hint" "$label" ;;
    chromium)        restore_chromium "$src" "$label" ;;
    minecraft-java)  restore_minecraft "$src" ;;
    prism)           restore_prism "$src" ;;
    steam-userdata)  restore_steam "$src" ;;
    ryujinx)         place "$src" "$(path_for ryujinx)" ;;
    dolphin)         restore_dolphin "$src" ;;
    media-*)         place "$src" "$(path_for "$hint")/From $SRC_LONG" ;;
    *)               restore_archive "$src" "$rel" ;;
  esac
  MODE="$saved_mode"
  [ -n "$scratch" ] && rm -rf "$scratch"
  if [ "$DRY" = 0 ] && [ "$FAILURES" = "$fails_before" ] && ! grep -qxF "done	$rel" "$STATE" 2>/dev/null; then
    printf 'done\t%s\n' "$rel" >> "$STATE"
  fi
  return 0
}

# ─────────────────────────────── apps ───────────────────────────────────
#
#  The old computer's app list, matched to this OS through apps.tsv. Same-OS
#  migrations reinstall the exact list instead.

# Source app IDs as "kind<TAB>id": winget, brew, cask, flatpak, native.
source_app_ids() {
  local m="$DIR/Configs/manifests"
  [ -f "$m/winget.json" ] && LC_ALL=C tr -d '\r' < "$m/winget.json" |
    grep -o '"PackageIdentifier"[[:space:]]*:[[:space:]]*"[^"]*"' | awk -F'"' '{ print "winget\t" $4 }'
  [ -f "$m/brew.txt" ] && awk '$1 == "brew" || $1 == "cask" { print $1 "\t" $2 }' "$m/brew.txt"
  [ -f "$m/flatpak.txt" ] && awk 'NF { print "flatpak\t" $1 }' "$m/flatpak.txt"
  [ -f "$m/linux-packages.txt" ] && awk '!/^#/ && NF { print "native\t" $1 }' "$m/linux-packages.txt"
}

# resolve TABLE TARGET PM < ids → "kind<TAB>name<TAB>label" to install, or "nomatch<TAB>id"
resolve_apps() {
  awk -F'\t' -v target="$2" -v pm="$3" '
    function globre(p) { gsub(/[.+?()^$]/, "\\\\&", p); gsub(/\*/, ".*", p); return "^" p "$" }
    function native(v, pm,   n, a, i, kv) {
      if (v == "-") return ""
      if (v !~ /=/) return v
      n = split(v, a, " "); for (i = 1; i <= n; i++) { split(a[i], kv, "="); if (kv[1] == pm) return kv[2] }
      return ""
    }
    function hit(i, kind, id,   n, a, j, v) {
      if (kind == "winget") { n = split(win[i], a, "|"); for (j = 1; j <= n; j++) if (a[j] != "-" && id ~ globre(a[j])) return 1; return 0 }
      if (kind == "brew")    return br[i] == id
      if (kind == "cask")    return br[i] == "cask:" id
      if (kind == "flatpak") return fp[i] == id
      if (kind == "native") {
        if (lx[i] == "-") return 0
        n = split(lx[i], a, " "); for (j = 1; j <= n; j++) { v = a[j]; sub(/^[a-z]+=/, "", v); if (v == id) return 1 }
        return 0
      }
    }
    FNR == NR { if ($0 ~ /^#/ || $1 == "key" || NF < 6) next
                n++; key[n] = $1; lab[n] = $2; win[n] = $3; br[n] = $4; fp[n] = $5; lx[n] = $6; next }
    {
      found = 0
      for (i = 1; i <= n; i++) if (hit(i, $1, $2)) { found = i; break }
      if (!found) { if ($1 != "native") print "nomatch\t" $2; next }
      if (done[key[found]]++) next
      i = found
      if (target == "mac") {
        if (br[i] == "-") { print "nomatch\t" $2; next }
        if (br[i] ~ /^cask:/) print "cask\t" substr(br[i], 6) "\t" lab[i]; else print "brew\t" br[i] "\t" lab[i]
      } else {
        v = native(lx[i], pm)
        if (fp[i] != "-") print "flatpak\t" fp[i] "\t" lab[i]
        else if (v != "") print "native\t" v "\t" lab[i]
        else print "nomatch\t" $2
      }
    }' "$1" -
}

build_app_list() {   # → sets APP_FILE, APP_COUNT
  local m="$DIR/Configs/manifests" table pm ids out kind name label unmatched=0 cmd
  APP_FILE=""; APP_COUNT=0
  ids="$(source_app_ids | sort -u)"
  [ -n "$ids" ] || return 0
  pm="$(linux_pm)"

  if is_mac; then
    out="$DIR/Brewfile"
    {
      echo "# Apps from your $(os_name "$SRC_OS"), for this Mac. Delete any line you don't want, then:"
      echo "#   brew bundle --file=\"$out\""
      echo
    } > "$out.tmp"
    if [ "$SRC_OS" = mac ]; then
      awk '$1 == "brew" { printf "brew \"%s\"\n", $2 } $1 == "cask" { printf "cask \"%s\"\n", $2 }' "$m/brew.txt" >> "$out.tmp"
    else
      table="$(apps_table)" || { warn "apps.tsv is missing, so apps can't be matched"; rm -f "$out.tmp"; return 0; }
      printf '%s\n' "$ids" | resolve_apps "$table" mac "" | while IFS=$'\t' read -r kind name label; do
        case "$kind" in
          brew|cask) printf '%-40s # %s\n' "$kind \"$name\"" "$label" ;;
          nomatch)   printf '# no match: %s\n' "$name" ;;
        esac
      done >> "$out.tmp"
    fi
    APP_COUNT="$(grep -cE '^(brew|cask) ' "$out.tmp" || true)"
  else
    out="$DIR/install-apps.sh"
    cmd="$(pm_install)"
    {
      echo "#!/usr/bin/env bash"
      echo "# Apps from your $(os_name "$SRC_OS"), for this Linux PC. Delete any line you don't want, then:"
      echo "#   bash \"$out\""
      echo "# Each app installs on its own line, so one failure doesn't stop the rest."
      echo
      echo "ok() { \"\$@\" || echo \"  not installed: \${*: -1}\"; }"
      if ! have flatpak && [ -n "$cmd" ]; then echo "ok $cmd flatpak"; fi
      echo "flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo"
    } > "$out.tmp"
    if [ "$SRC_OS" = linux ]; then
      [ -f "$m/flatpak.txt" ] && sed 's/^/ok flatpak install --user -y flathub /' "$m/flatpak.txt" >> "$out.tmp"
      [ -f "$m/snap.txt" ] && sed 's/^/ok sudo snap install /' "$m/snap.txt" >> "$out.tmp"
      if [ -f "$m/linux-packages.txt" ] && grep -qxF "# pm=$pm" "$m/linux-packages.txt" && [ -n "$cmd" ]; then
        grep -v '^#' "$m/linux-packages.txt" | sed "s/^/ok $cmd /" >> "$out.tmp"
        ids="$(printf '%s\n' "$ids" | grep -v '^native')"
      fi
    fi
    if [ "$SRC_OS" != linux ] || grep -q '^native' <<<"$ids"; then
      table="$(apps_table)" || { warn "apps.tsv is missing, so apps can't be matched"; rm -f "$out.tmp"; return 0; }
      printf '%s\n' "$ids" | grep -v '^flatpak' | resolve_apps "$table" linux "$pm" | while IFS=$'\t' read -r kind name label; do
        case "$kind" in
          flatpak) printf 'ok flatpak install --user -y flathub %-40s # %s\n' "$name" "$label" ;;
          native)  if [ -n "$cmd" ]; then printf 'ok %s %-30s # %s\n' "$cmd" "$name" "$label"; else printf '# %s (install with your package manager)\n' "$name"; fi ;;
          nomatch) printf '# no match: %s\n' "$name" ;;
        esac
      done >> "$out.tmp"
    fi
    APP_COUNT="$(grep -c '^ok ' "$out.tmp" || true)"
    [ -n "$cmd" ] && ! have flatpak && APP_COUNT=$((APP_COUNT - 1))
  fi
  unmatched="$(grep -c '^# no match' "$out.tmp" || true)"
  [ "$unmatched" -gt 0 ] && printf '\n# The lines above marked "no match" have no automatic equivalent here.\n' >> "$out.tmp"
  mv "$out.tmp" "$out"
  APP_FILE="$out"
}

offer_apps() {
  build_app_list
  [ -n "$APP_FILE" ] && [ "${APP_COUNT:-0}" -gt 0 ] || return 0
  step "Apps"
  ok "Matched $APP_COUNT apps from the $(os_name "$SRC_OS"): $(pretty "$APP_FILE")"
  if is_mac; then
    if have brew; then
      if ask "Install those $APP_COUNT apps with Homebrew now? (Review the list first if you're unsure.)" n; then
        brew bundle --file="$APP_FILE" </dev/null || warn "Some apps didn't install; brew printed which."
      else
        later "Install your apps when ready:  brew bundle --file=\"$(pretty "$APP_FILE")\""
      fi
    else
      later "Install Homebrew (brew.sh), then:  brew bundle --file=\"$(pretty "$APP_FILE")\""
    fi
  else
    if ask "Install those $APP_COUNT apps now? (Asks for your password; review the list first if you're unsure.)" n; then
      bash "$APP_FILE" </dev/tty || warn "Some apps didn't install; see above."
    else
      later "Install your apps when ready:  bash \"$(pretty "$APP_FILE")\""
    fi
  fi
}

# ─────────────────────────────── pull ───────────────────────────────────

pull_backup() {
  local remote parent leaf size avail rc dest pid cur pct remote_cmd size_cmd
  [ -n "$PULL_REMOTE" ] || die "--pull needs --remote, the backup folder on the old computer"
  remote="$(printf '%s' "$PULL_REMOTE" | tr '\\' '/')"; remote="${remote%/}"
  parent="${remote%/*}"; leaf="${remote##*/}"
  case "$remote" in
    [A-Za-z]:/*)   # Windows: OpenSSH starts cmd.exe; tar.exe ships with Windows 10 and later.
      size_cmd="type \"$(printf '%s' "$remote" | tr '/' '\\')\\transfer-size.txt\""
      remote_cmd="tar -cf - -C \"$parent\" \"$leaf\"" ;;
    *)
      size_cmd="cat $(sq "$remote/transfer-size.txt")"
      remote_cmd="tar -cf - -C $(sq "$parent") $(sq "$leaf")" ;;
  esac
  SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=/tmp/mm-%C" -o ControlPersist=300 -o ServerAliveInterval=30 -o ConnectTimeout=15)

  step "Connecting to $PULL_TARGET"
  info "Sign in with the old computer's password (for a Microsoft account, that's the account password)."
  size="$(ssh "${SSH_OPTS[@]}" "$PULL_TARGET" "$size_cmd" 2>>"$LOG" | tr -dc '0-9')"
  [ -n "$size" ] || die "Couldn't read the backup there. Check the address, that SSH is on, and that the backup finished."
  ok "Backup found: $(human_kb $((size / 1024)))"

  mkdir -p "$PULL_PARENT" || die "Can't create $PULL_PARENT"
  avail="$(df -Pk "$PULL_PARENT" | awk 'NR == 2 { print $4 }')"
  if [ -n "$avail" ] && [ "$((size / 1024))" -gt "$avail" ]; then
    die "Not enough space: need $(human_kb $((size / 1024))), $(human_kb "$avail") free here."
  fi

  dest="$PULL_PARENT/$leaf"
  if [ -e "$dest" ] && ! ask "$(pretty "$dest") already exists. Update it in place?" y; then
    die "Stopped. Move the old folder or use --into to pick another place."
  fi

  step "Copying $(human_kb $((size / 1024)))"
  if have pv; then
    ssh "${SSH_OPTS[@]}" "$PULL_TARGET" "$remote_cmd" | pv -s "$size" | tar -xf - -C "$PULL_PARENT"
    rc=$?
  else
    ( set -o pipefail; ssh "${SSH_OPTS[@]}" "$PULL_TARGET" "$remote_cmd" 2>>"$LOG" | tar -xf - -C "$PULL_PARENT" 2>>"$LOG" ) &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      sleep 3
      cur="$(apparent_kb "$dest")"
      [ $((cur * 1024)) -gt "$size" ] && cur=$((size / 1024))
      pct=$(( size > 0 ? cur * 1024 * 100 / size : 0 )); [ "$pct" -gt 100 ] && pct=100
      printf '\r  %s%3d%%%s  %s of %s   ' "$B" "$pct" "$R" "$(human_kb "$cur")" "$(human_kb $((size / 1024)))"
    done
    wait "$pid"; rc=$?
    printf '\r%60s\r' ""
  fi
  ssh "${SSH_OPTS[@]}" -O exit "$PULL_TARGET" >/dev/null 2>&1
  [ "$rc" -eq 0 ] || die "The copy stopped early (code $rc). Run the same command again to start the download over."
  ok "Downloaded to $(pretty "$dest")"
  DIR="$dest"
}

# ─────────────────────────────── verify ─────────────────────────────────

verify_backup() {
  local manifest="$DIR/MANIFEST.sha256" total fails
  if [ ! -f "$manifest" ]; then
    warn "This backup has no checksums (it was made with verification off). Skipping the check."
    return 0
  fi
  total="$(wc -l < "$manifest" | tr -d ' ')"
  step "Checking $total files against their checksums"
  fails="$(mktemp)"
  # Windows writes the manifest with CRLF; strip it so either tool reads it.
  ( cd "$DIR" && LC_ALL=C tr -d '\r' < MANIFEST.sha256 | sha_check - 2>/dev/null ) | {
    i=0
    while IFS= read -r line; do
      i=$((i + 1))
      case "$line" in *": OK") ;; *) printf '%s\n' "$line" >> "$fails" ;; esac
      if [ $((i % 250)) -eq 0 ]; then
        if [ "$UI" = 1 ]; then ev progress "$i" "$total" "Checking files"; elif [ -t 1 ]; then printf '\r  %d of %d' "$i" "$total"; fi
      fi
    done
    [ "$UI" = 0 ] && [ -t 1 ] && printf '\r%40s\r' ""
  }
  if [ -s "$fails" ]; then
    VERIFY_FAILED="$(wc -l < "$fails" | tr -d ' ')"
    fail "$VERIFY_FAILED files don't match what was on the old computer:"
    head -n 15 "$fails" | sed 's/^/      /'
    [ "$VERIFY_FAILED" -gt 15 ] && info "…and $((VERIFY_FAILED - 15)) more (see $(pretty "$LOG"))"
    cat "$fails" >> "$LOG"
    rm -f "$fails"
    if [ "$MODE" = move ] && [ "$DRY" = 0 ]; then
      info "Restoring will continue in copy mode so the backup folder stays intact for a second attempt."
      MODE=copy
    fi
    [ "$VERIFY_ONLY" = 1 ] && return 1
    ask "Restore anyway? (Damaged files are restored as they are.)" n || die "Stopped. Copy the backup again and re-run."
  else
    ok "All $total files match"
  fi
  rm -f "$fails" 2>/dev/null
}

# ──────────────────────────── restore main ──────────────────────────────

run_restore() {
  local cats c n l pass hint rel label orig reason path
  printf '\n%s%sMigration Assistant%s %s· restore %s · %s%s\n' "$B" "$ACC" "$R" "$D" "$VERSION" "$(os_name "$OS")" "$R"
  [ "$DRY" = 1 ] && info "Dry run: nothing will be changed."

  [ -n "$PULL_TARGET" ] && pull_backup

  if [ -z "$DIR" ]; then
    if   [ -f "$SCRIPT_DIR/restore-map.tsv" ];                then DIR="$SCRIPT_DIR"
    elif [ -f "$HOME/migration_backup/restore-map.tsv" ];     then DIR="$HOME/migration_backup"
    elif [ -f "$HOME/mac_migration_backup/restore-map.tsv" ]; then DIR="$HOME/mac_migration_backup"
    else die "Can't find a backup. Use --dir PATH, or --pull to download one."
    fi
  fi
  DIR="$(cd "$DIR" 2>/dev/null && pwd)" || die "Backup folder not found."
  [ -f "$DIR/restore-map.tsv" ] || die "$DIR doesn't look like a Migration Assistant backup (no restore-map.tsv)."

  # Backups from the Windows app before 2.0 carry no source-os.txt.
  SRC_OS="$(LC_ALL=C tr -d '\r' < "$DIR/source-os.txt" 2>/dev/null | head -n 1)"
  case "$SRC_OS" in mac|linux|windows) ;; *) SRC_OS=windows ;; esac
  SRC_HOME="$(LC_ALL=C tr -d '\r' < "$DIR/source-home.txt" 2>/dev/null | head -n 1)"
  SRC_LONG="$(os_name "$SRC_OS")"
  case "$SRC_OS" in mac) SRC_LABEL="Mac" ;; linux) SRC_LABEL="Linux" ;; *) SRC_LABEL="Windows" ;; esac
  EXTRAS="$(path_for media-documents)/$SRC_LONG Extras"

  if [ "$DRY" = 0 ] && [ -w "$DIR" ]; then
    cat "$LOG" >> "$DIR/restore.log" 2>/dev/null; rm -f "$LOG"; LOG="$DIR/restore.log"
  fi
  STATE="$DIR/.restore-state"
  log "migrate.sh $VERSION restore on $(uname -sr), backup $DIR from $SRC_OS"

  if [ -z "$MODE" ]; then
    case "$DIR" in
      /Volumes/*|/media/*|/run/media/*|/mnt/*) MODE=copy ;;  # external drive: leave it untouched
      *) MODE=move ;;                                          # same disk: moving is instant and needs no extra space
    esac
  fi

  step "Backup from a $SRC_LONG"
  info "$(pretty "$DIR") · $(human_kb "$(size_kb "$DIR")")"
  [ "$MODE" = move ] && info "Files are moved out of the backup folder into place (instant, no extra space). Use --copy to keep it intact."

  if [ "$VERIFY_ONLY" = 1 ]; then verify_backup; local rc=$?; say ""; return "$rc"; fi
  [ "$VERIFY" = 1 ] && verify_backup

  step "What's in it"
  cats="Configs Projects Browser_Profiles Media_Docs Game_Saves"
  for c in $cats; do
    n="$(awk -F'\t' -v c="$c" 'index($2, c "/") == 1 { n++ } END { print n + 0 }' "$DIR/restore-map.tsv")"
    [ "$n" -gt 0 ] || continue
    case "$c" in
      Configs) l="Settings & keys" ;; Projects) l="Code projects" ;; Browser_Profiles) l="Browsers" ;;
      Media_Docs) l="Files & media" ;; Game_Saves) l="Game saves" ;;
    esac
    printf '  %-18s %s%3d item%s%s   %s\n' "$l" "$D" "$n" "$( [ "$n" = 1 ] || echo s)" "$R" "$(human_kb "$(size_kb "$DIR/$c")")"
  done

  # Names this OS can't hold, found when the backup was made.
  if [ -f "$DIR/portability.tsv" ]; then
    n=0
    while IFS=$'\t' read -r reason path; do
      case "$OS:$reason" in mac:case-collision) n=$((n + 1)); log "case collision: $path" ;; esac
    done < "$DIR/portability.tsv"
    [ "$n" -gt 0 ] && warn "$(plural "$n" file) differ from another only by upper/lower case; macOS keeps one of each pair. The other is saved with “(from $SRC_LABEL)”. List in $(pretty "$DIR/portability.tsv")"
  fi

  WANT=""
  if [ -n "$ONLY" ]; then
    WANT="$ONLY"
  elif ask "Restore everything?" y; then
    WANT=",all,"
  else
    WANT=","
    for c in $cats; do
      grep -q "	$c/" "$DIR/restore-map.tsv" || continue
      case "$c" in
        Configs) l="settings, keys and dotfiles" ;; Projects) l="code projects (into $(pretty "$PROJECTS_DIR"))" ;;
        Browser_Profiles) l="browser profiles" ;; Media_Docs) l="documents, photos, music and videos" ;; Game_Saves) l="game saves" ;;
      esac
      ask "Restore $l?" y && WANT="$WANT$c,"
    done
    ask "Make a list of your apps to install here?" y && WANT="${WANT}apps,"
  fi

  step "Putting things in place"
  [ "$DRY" = 0 ] && touch "$STATE"
  local done_n=0 all_n; all_n="$(grep -c . "$DIR/restore-map.tsv" || true)"
  # Settings first (so git/ssh are ready before projects), then everything else in backup order.
  for pass in 1 2; do
    while IFS=$'\t' read -r hint rel label orig <&3; do
      [ -n "$hint" ] || continue
      rel="$(printf '%s' "$rel" | tr -d '\r')"; orig="$(printf '%s' "$orig" | tr -d '\r')"
      case "$rel" in Configs/*) [ "$pass" = 1 ] || continue ;; *) [ "$pass" = 2 ] || continue ;; esac
      done_n=$((done_n + 1)); [ "$UI" = 1 ] && ev progress "$done_n" "$all_n" "$label"
      wanted "$hint" "$rel" || continue
      restore_entry "$hint" "$rel" "$label" "$orig"
    done 3< "$DIR/restore-map.tsv"
  done

  # The app list comes with a full restore, or when "apps" is named (asked, or in --only).
  if [ "$DRY" = 0 ] && { case "$WANT" in *",all,"*|*",apps,"*) true ;; *) false ;; esac; }; then
    offer_apps
  fi

  # Tidy up empty folders left behind by moves
  if [ "$DRY" = 0 ] && [ "$MODE" = move ]; then
    for c in $cats; do [ -d "$DIR/$c" ] && find "$DIR/$c" -depth -type d -empty -exec rmdir {} \; 2>/dev/null; done
  fi

  step "Done"
  if [ "$DRY" = 1 ]; then
    info "Dry run finished. Run again without --dry-run to do it."
  else
    ok "$(plural "$FILES" "file") restored$( [ "$SAME" -gt 0 ] && printf ', %s already identical' "$SAME")"
    [ "$REPOS" -gt 0 ]     && ok "$(plural "$REPOS" "git repository" "git repositories") in $(pretty "$PROJECTS_DIR")"
    [ "$CONFLICTS" -gt 0 ] && warn "$(plural "$CONFLICTS" file) already existed with different contents; the incoming versions were saved as “… (from $SRC_LABEL)”"
    [ "$FAILURES" -gt 0 ]  && fail "$(plural "$FAILURES" item) couldn't be written. Details in $(pretty "$LOG")"
    [ -d "$EXTRAS" ]       && info "Things without a home on this OS are in $(pretty "$EXTRAS")"
  fi

  if [ "$UI" = 1 ]; then
    [ -s "$NEXT" ] && while IFS= read -r l; do ev next "$l"; done < "$NEXT"
    [ -n "${APP_FILE:-}" ] && [ -f "$APP_FILE" ] && ev result apps "$APP_FILE"
    [ -d "$EXTRAS" ] && ev result extras "$EXTRAS"
    [ "$DRY" = 0 ] && ev result log "$LOG"
    [ "$FAILURES" -eq 0 ]; return
  fi
  if [ -s "$NEXT" ]; then
    printf '\n%sStill to do%s\n' "$B" "$R"
    n=0
    while IFS= read -r l; do n=$((n + 1)); printf '  %s%d.%s %s\n' "$ACC" "$n" "$R" "$l"; done < "$NEXT"
  fi
  if [ "$DRY" = 0 ]; then
    [ -f "$DIR/MIGRATION_REPORT.md" ] && printf '\n  %sThe report from the old computer is %s/MIGRATION_REPORT.md.%s' "$D" "$(pretty "$DIR")" "$R"
    printf '\n  %sLog: %s%s\n' "$D" "$(pretty "$LOG")" "$R"
    [ "$MODE" = move ] && printf '  %sOnce you have checked everything, delete %s: it holds your keys.%s\n' "$D" "$(pretty "$DIR")" "$R"
  fi
  printf '\n'
  [ "$FAILURES" -eq 0 ]
}

wanted() {   # hint rel
  case "$WANT" in *",all,"*) return 0 ;; esac
  case "$WANT" in *",$1,"*|*",${2%%/*},"*) return 0 ;; esac
  return 1
}

# ──────────────────────────────── main ──────────────────────────────────

if [ -z "$CMD" ]; then
  if [ -f "$SCRIPT_DIR/restore-map.tsv" ]; then
    CMD=restore      # run from inside a backup folder
  elif ( : </dev/tty ) 2>/dev/null && [ "$YES" = 0 ]; then
    printf '\n%s%sMigration Assistant%s %s%s%s\n\n' "$B" "$ACC" "$R" "$D" "$VERSION" "$R"
    printf '  %s1%s  Back up this %s to move it somewhere else\n' "$ACC" "$R" "$(os_name "$OS")"
    printf '  %s2%s  Restore a backup onto this %s\n\n' "$ACC" "$R" "$(os_name "$OS")"
    printf '  Choose 1 or 2: '
    IFS= read -r a </dev/tty || a=""
    case "$a" in 1) CMD=backup ;; 2) CMD=restore ;; *) echo "Nothing chosen."; exit 2 ;; esac
  else
    usage >&2; exit 2
  fi
fi

case "$CMD" in
  backup)  run_backup ;;
  restore) run_restore ;;
esac

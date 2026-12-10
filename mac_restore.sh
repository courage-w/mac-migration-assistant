#!/usr/bin/env bash
#
#  mac_restore.sh  ·  Mac side of Mac Migration Assistant
#
#  Pulls a backup from a Windows PC, checks every file against its checksum,
#  then puts each thing where macOS expects it: SSH keys in ~/.ssh, VS Code
#  settings in ~/Library/Application Support/Code, projects in ~/Projects,
#  Firefox profiles registered with Firefox, Minecraft worlds in the launcher.
#
#  Usage
#    bash mac_restore.sh --pull you@PC-NAME.local --remote "C:/Users/you/mac_migration_backup"
#    bash mac_restore.sh                       # restore the backup this script sits in
#    bash mac_restore.sh --dir /Volumes/USB/mac_migration_backup
#    bash mac_restore.sh --help
#
#  Nothing on the Mac is ever overwritten. If a file already exists and is
#  different, the Windows copy lands next to it as "name (from Windows).ext".
#
#  Written for the bash 3.2 that ships with macOS.

set -u
set -o pipefail

VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ─────────────────────────────── options ────────────────────────────────

DRY=0
YES=0
MODE=""                 # move | copy   (decided after the backup is located)
VERIFY=1
VERIFY_ONLY=0
ONLY=""
DIR=""
PULL_TARGET=""
PULL_REMOTE=""
PULL_PARENT="$HOME"
PROJECTS_DIR="$HOME/Projects"
EXTRAS="$HOME/Documents/Windows PC Extras"
APPSUP="$HOME/Library/Application Support"

usage() {
  cat <<'EOF'
mac_restore.sh: restore a Windows backup made by Mac Migration Assistant

  --pull USER@HOST     Download the backup from the PC over SSH first
  --remote PATH        Backup folder on the PC, e.g. "C:/Users/you/mac_migration_backup"
  --into PATH          Where to download it on the Mac (default: your home folder)
  --dir PATH           Restore from this backup folder instead of the script's folder
  --projects-dir PATH  Where code projects go (default: ~/Projects)
  --only LIST          Only restore these, comma separated. Categories: Projects,
                       Configs, Browser_Profiles, Media_Docs, Game_Saves. Or item types:
                       ssh, gnupg, dotfiles, vscode, firefox, chromium, minecraft-java ...
  --copy               Copy out of the backup instead of moving (needs twice the space)
  --move               Move even from an external drive
  --skip-verify        Don't check checksums
  --verify-only        Check checksums, then stop
  --dry-run            Show what would happen; change nothing
  --yes                Accept the default answer to every question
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
    --version)       echo "mac_restore.sh $VERSION"; exit 0 ;;
    -h|--help)       usage; exit 0 ;;
    *)               echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# ─────────────────────────────── output ─────────────────────────────────

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  B=$'\033[1m'; D=$'\033[2m'; R=$'\033[0m'
  ACC=$'\033[38;5;209m'; GRN=$'\033[38;5;71m'; YEL=$'\033[38;5;178m'; RED=$'\033[38;5;167m'
else
  B=""; D=""; R=""; ACC=""; GRN=""; YEL=""; RED=""
fi

LOG="${TMPDIR:-/tmp}/mac_restore.$$.log"
NEXT="$(mktemp "${TMPDIR:-/tmp}/mac_restore_next.XXXXXX")"
LAST_CONFLICT=""; HINT=""; VERIFY_FAILED=0; BREW_COUNT=0; BREW_TOTAL=0; STATE=""
WARNINGS=0; FAILURES=0; CONFLICTS=0; FILES=0; SAME=0; REPOS=0; TCC_HINT=0
trap 'rm -f "$NEXT"' EXIT

log()   { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; }
say()   { printf '%s\n' "$*"; }
step()  { printf '\n%s%s%s %s%s\n' "$B" "$ACC" "▸" "$*" "$R"; log "== $*"; }
ok()    { printf '  %s✓%s %s\n' "$GRN" "$R" "$*"; log "ok   $*"; }
info()  { printf '  %s%s%s\n' "$D" "$*" "$R"; log "info $*"; }
warn()  { printf '  %s!%s %s\n' "$YEL" "$R" "$*"; log "warn $*"; WARNINGS=$((WARNINGS + 1)); }
fail()  { printf '  %s✗%s %s\n' "$RED" "$R" "$*" >&2; log "FAIL $*"; FAILURES=$((FAILURES + 1)); }
die()   { printf '\n%s✗ %s%s\n' "$RED" "$*" "$R" >&2; log "DIE  $*"; exit 1; }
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
# Apparent size (what the PC reported), not disk blocks. macOS du: -A; GNU du: --apparent-size.
apparent_kb() {
  { du -sAk "$1" 2>/dev/null || du -sk --apparent-size "$1" 2>/dev/null || du -sk "$1" 2>/dev/null; } | awk 'NR == 1 { print $1 + 0 }'
}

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

is_mac()  { [ "$(uname -s)" = "Darwin" ]; }
have()    { command -v "$1" >/dev/null 2>&1; }

# /usr/bin/git on a fresh Mac is a stub that pops up an installer, so check first.
have_git() {
  have git || return 1
  if is_mac && [ "$(command -v git)" = "/usr/bin/git" ]; then
    xcode-select -p >/dev/null 2>&1 || return 1
  fi
  return 0
}

sha_check() {
  if have shasum; then shasum -a 256 -c "$@"; else sha256sum -c "$@"; fi
}

# ─────────────────────────── file placement ─────────────────────────────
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
  cand="$dir/$base (from Windows)$ext"
  while [ -e "$cand" ]; do
    n=$((n + 1)); cand="$dir/$base (from Windows $n)$ext"
  done
  printf '%s' "$cand"
}

tcc_check() {
  # macOS asks before Terminal may write into Desktop, Documents and Downloads.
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
      log "conflict: kept $(pretty "$dst"); Windows version saved as $(basename "$alt")"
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
strip_cr() {
  [ "$DRY" = 1 ] && return 0
  is_text "$1" || return 0
  LC_ALL=C grep -q $'\r' "$1" 2>/dev/null || return 0
  local t; t="$(mktemp)"; LC_ALL=C tr -d '\r' < "$1" > "$t" && cat "$t" > "$1"; rm -f "$t"
}
sed_inplace() {  # sed_inplace FILE sed-args...   (portable: BSD and GNU sed differ on -i)
  local f="$1" t; shift
  [ "$DRY" = 1 ] && return 0
  t="$(mktemp)"
  if LC_ALL=C sed -E "$@" "$f" > "$t"; then cat "$t" > "$f"; fi
  rm -f "$t"
}

# Comment out config lines that point at Windows paths or .exe files.
WINPATH='([A-Za-z]:[\\/]|\\\\\.\\pipe|\.exe([[:space:]"]|$))'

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
  have_git || { later "Install Xcode Command Line Tools (xcode-select --install), then run this script again to tidy up git repos."; return 0; }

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

  n="$(git -C "$d" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${n:-0}" -gt 0 ]; then
    info "$(basename "$d"): $n uncommitted changes (carried over from Windows)"
  fi
}

restore_gitconfig() {
  local f="$1"
  strip_cr "$f"
  sed_inplace "$f" \
    -e 's/^([[:space:]]*helper[[:space:]]*=[[:space:]]*).*(manager|wincred).*$/\1osxkeychain/' \
    -e 's/^([[:space:]]*autocrlf[[:space:]]*=[[:space:]]*)[Tt]rue[[:space:]]*$/\1input/' \
    -e "\#^[[:space:]]*[A-Za-z][A-Za-z0-9.-]*[[:space:]]*=.*$WINPATH#s/^/# disabled by migration (Windows path): /"
  if [ "$DRY" = 0 ] && grep -q '^# disabled by migration.*excludes[Ff]ile' "$f" \
     && { [ -f "$HOME/.gitignore_global" ] || [ -f "$(dirname "$f")/.gitignore_global" ]; }; then
    printf '\n[core]\n\texcludesfile = ~/.gitignore_global\n' >> "$f"
  fi
  grep -q 'osxkeychain' "$f" 2>/dev/null && later "Git now stores passwords in the macOS keychain. The first push asks once."
  place "$f" "$HOME/.gitconfig"
  if [ -n "${LAST_CONFLICT:-}" ]; then
    later "You already had a ~/.gitconfig. The Windows one is $(pretty "$LAST_CONFLICT"): copy over the parts you want."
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
      .bashrc|.bash_profile|.bash_aliases|.profile)
        place "$f" "$HOME/$name"
        later "macOS uses zsh. Your Git Bash files ($name) are in ~; copy what you need into ~/.zshrc." ;;
      .netrc|.git-credentials|.pypirc|.npmrc)
        # Secrets: lock down both the restored file and any "(from Windows)" copy.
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
        sed_inplace "$f" \
          -e 's#^([[:space:]]*[Ii]dentity[Ff]ile[[:space:]]+)"[A-Za-z]:[\\/][Uu]sers[\\/][^\\/]+[\\/]\.ssh[\\/]([^"]*)"#\1~/.ssh/\2#' \
          -e 's#^([[:space:]]*[Ii]dentity[Ff]ile[[:space:]]+)[A-Za-z]:[\\/][Uu]sers[\\/][^\\/]+[\\/]\.ssh[\\/]#\1~/.ssh/#' \
          -e '/^[[:space:]]*[Ii]dentity[Ff]ile/s#\\#/#g' \
          -e "\#^[[:space:]]*[A-Za-z]+[[:space:]]+.*$WINPATH#s/^/# disabled by migration (Windows path): /"
        place "$f" "$dst/config"
        [ -n "${LAST_CONFLICT:-}" ] && later "Your Mac already had ~/.ssh/config. The Windows one is $(pretty "$LAST_CONFLICT")."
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
  fi
  if [ -n "$keys" ]; then
    later "Save your SSH key passphrases in the macOS keychain:  ssh-add --apple-use-keychain$keys"
  fi
}

restore_gnupg() {
  local src="$1" dst="$HOME/.gnupg" f
  for f in "$src"/*.conf; do
    [ -f "$f" ] && { strip_cr "$f"; sed_inplace "$f" -e "\#$WINPATH#s/^/# disabled by migration (Windows path): /"; }
  done
  if [ -d "$dst" ] && [ -n "$(ls -A "$dst" 2>/dev/null)" ] && ! state_has "$dst"; then
    dst="$HOME/.gnupg-from-windows"
    later "You already had a GnuPG keyring. Import the Windows keys with:  gpg --homedir ~/.gnupg-from-windows --export-secret-keys --armor | gpg --import"
  fi
  place "$src" "$dst" && state_add "$dst"
  [ "$DRY" = 0 ] && chmod -R go-rwx "$dst" 2>/dev/null
  have gpg || later "Install GnuPG to use your keys:  brew install gnupg pinentry-mac"
}

restore_cloud_cli() {
  local src="$1" leaf dst
  leaf="$(basename "$src")"
  case "$leaf" in
    aws)    dst="$HOME/.aws" ;;
    kube)   dst="$HOME/.kube" ;;
    azure)  dst="$HOME/.azure" ;;
    gh)     dst="$HOME/.config/gh" ;;
    docker)
      dst="$HOME/.docker"
      [ -f "$src/config.json" ] && sed_inplace "$src/config.json" -e 's/"credsStore"[[:space:]]*:[[:space:]]*"(wincred|desktop\.exe|desktop)"/"credsStore": "osxkeychain"/' ;;
    *)      dst="$EXTRAS/Settings/$leaf" ;;
  esac
  place "$src" "$dst"
  [ "$DRY" = 0 ] && chmod -R go-rwx "$dst" 2>/dev/null
  if [ "$DRY" = 0 ] && grep -rqE '[A-Za-z]:\\' "$dst" 2>/dev/null; then
    warn "$(pretty "$dst") still mentions Windows paths (C:\\…). Edit those entries."
  fi
}

app_name() { case "$1" in Code) echo "VS Code" ;; "Code - Insiders") echo "VS Code Insiders" ;; *) echo "$1" ;; esac; }
plural() { if [ "$1" = 1 ]; then printf '%s %s' "$1" "$2"; else printf '%s %s' "$1" "${3:-${2}s}"; fi; }

restore_editor() {   # SRC  AppSupportName  cli-name  app-bundle-cli  manifest-name
  local src="$1" app="$2" cli="$3" bundle="$4" manifest="$5" dst ext list n=0 bin=""
  dst="$APPSUP/$app/User"
  place "$src" "$dst"
  [ -n "${LAST_CONFLICT:-}" ] && later "$app: your Mac already had settings; Windows copies were saved with “(from Windows)” in the name."
  list="$DIR/Configs/manifests/$manifest"
  [ -s "$list" ] || return 0
  if have "$cli"; then bin="$(command -v "$cli")"; elif [ -x "$bundle" ]; then bin="$bundle"; fi
  if [ -z "$bin" ]; then
    later "Install $(app_name "$app"), then run this script with --only ${HINT} to add your $(wc -l < "$list" | tr -d ' ') extensions."
    return 0
  fi
  [ "$DRY" = 1 ] && { info "would install $(wc -l < "$list" | tr -d ' ') $app extensions"; return 0; }
  if ask "Install your $(wc -l < "$list" | tr -d ' ') $(app_name "$app") extensions?" y; then
    while IFS= read -r ext; do
      ext="$(printf '%s' "$ext" | tr -d '\r' | sed 's/@.*$//')"
      [ -n "$ext" ] || continue
      if "$bin" --install-extension "$ext" --force </dev/null >/dev/null 2>&1; then n=$((n + 1)); else warn "Extension not installed: $ext"; fi
    done < "$list"
    ok "$n $(app_name "$app") extensions installed"
  fi
}

restore_fonts() {
  local src="$1" f n=0 skipped=0
  while IFS= read -r -d '' f; do
    case "$(printf '%s' "$f" | tr '[:upper:]' '[:lower:]')" in
      *.ttf|*.otf|*.ttc|*.otc) place "$f" "$HOME/Library/Fonts/$(basename "$f")" && n=$((n + 1)) ;;
      *) skipped=$((skipped + 1)) ;;
    esac
  done < <(find "$src" -type f -print0 2>/dev/null)
  [ "$skipped" -gt 0 ] && info "$skipped Windows-only font files (.fon/.fnt) left out"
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
  local src="$1" hint="$2" label="$3" app proc base ini name rel path pdir newbase dest n tries=0 added=0
  case "$hint" in
    firefox)     app="Firefox";     proc="firefox" ;;
    zen)         app="zen";         proc="zen" ;;
    thunderbird) app="Thunderbird"; proc="thunderbird" ;;
  esac
  base="$APPSUP/$app"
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

  [ "$DRY" = 0 ] && mkdir -p "$base/Profiles"
  if [ "$DRY" = 0 ] && [ ! -f "$base/profiles.ini" ]; then
    printf '[General]\nStartWithLastProfile=1\nVersion=2\n' > "$base/profiles.ini"
  fi

  while IFS=$'\t' read -r name rel path; do
    path="$(printf '%s' "$path" | tr '\\' '/')"
    if [ "$rel" != "1" ]; then warn "$label profile “$name” lived outside the app folder ($path) and wasn't backed up"; continue; fi
    pdir="$src/$path"
    [ -d "$pdir" ] || continue
    newbase="$(basename "$pdir")-windows"
    dest="$base/Profiles/$newbase"
    if [ -e "$dest" ] && ! state_has "$dest"; then
      n=2; while [ -e "$base/Profiles/$newbase-$n" ]; do n=$((n + 1)); done
      newbase="$newbase-$n"; dest="$base/Profiles/$newbase"
    fi
    place "$pdir" "$dest" || continue
    state_add "$dest"
    [ "$DRY" = 1 ] && continue
    rm -rf "$dest/compatibility.ini" "$dest/parent.lock" "$dest/lock" "$dest/startupCache" 2>/dev/null
    if ! grep -qxF "Path=Profiles/$newbase" "$base/profiles.ini"; then
      n=0; while grep -q "^\[Profile$n\]" "$base/profiles.ini"; do n=$((n + 1)); done
      if grep -q '^\[Profile' "$base/profiles.ini"; then
        printf '\n[Profile%d]\nName=%s (Windows)\nIsRelative=1\nPath=Profiles/%s\n' "$n" "${name:-Windows}" "$newbase" >> "$base/profiles.ini"
      else
        printf '\n[Profile%d]\nName=%s (Windows)\nIsRelative=1\nPath=Profiles/%s\nDefault=1\n' "$n" "${name:-Windows}" "$newbase" >> "$base/profiles.ini"
      fi
    fi
    added=$((added + 1))
  done < <(mozilla_profiles "$ini")

  if [ "$added" -gt 0 ]; then
    ok "$label: $(plural "$added" profile) registered"
    if [ "$hint" = thunderbird ]; then
      later "Thunderbird: open Help › Troubleshooting Information › about:profiles and make the “(Windows)” profile the default. Your mail, accounts and filters are in it."
    else
      later "$label: open about:profiles in the address bar and click “Set as default profile” on the “(Windows)” one. Bookmarks, history, passwords and extensions come with it."
    fi
  fi
}

export_bookmarks() {   # USERDATA OUTDIR LABEL → prints number of files written
  local ud="$1" out="$2" label="$3" js
  mkdir -p "$out"
  if have osascript; then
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
    var pname = String(names[d] || d).replace(/[\/:]/g, '-');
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
    pname = re.sub(r"[/:]", "-", names.get(d, d))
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
    later "Import bookmarks: Safari › File › Import From › Bookmarks HTML File (Chrome: Bookmarks › Import), and pick a file in $(pretty "$EXTRAS/Bookmarks")."
  fi
  later "$label: sign in on the Mac to bring back passwords and extensions. Windows encrypts them to that PC, so they can't be copied as files."
  kb="$(size_kb "$src")"
  if ask "Keep the raw $label profile ($(human_kb "$kb")) in Windows PC Extras? You'd only need it for manual recovery." n; then
    place "$src" "$EXTRAS/Browser profiles/$label"
  else
    info "Raw $label profile left inside the backup folder"
  fi
}

restore_minecraft() {
  local src="$1" base="$APPSUP/minecraft" e name w dst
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
    sed_inplace "$f" -e "\#^JavaPath=.*$WINPATH#d" -e 's/^OverrideJavaLocation=true/OverrideJavaLocation=false/'
  done < <(find "$src" -name '*.cfg' -type f -print0 2>/dev/null)
  place "$src" "$APPSUP/PrismLauncher"
}

restore_steam() {
  local src="$1"
  if [ -d "$APPSUP/Steam" ]; then
    place "$src" "$APPSUP/Steam/userdata"
  else
    place "$src" "$EXTRAS/Game saves/Steam userdata"
    later "Steam: install it and sign in. Steam Cloud restores most saves; anything else is in $(pretty "$EXTRAS/Game saves/Steam userdata")."
  fi
}

restore_dolphin() {
  local src="$1" d
  for d in GC Wii StateSaves ScreenShots; do
    [ -d "$src/$d" ] && place "$src/$d" "$APPSUP/Dolphin/$d"
  done
  return 0
}

restore_archive() {   # SRC rel
  local src="$1" rel="$2" cat
  case "${rel%%/*}" in
    Configs)          cat="Settings" ;;
    Game_Saves)       cat="Game saves" ;;
    Browser_Profiles) cat="Browser profiles" ;;
    Media_Docs)       cat="Files" ;;
    Projects)         cat="Projects" ;;
    *)                cat="Other" ;;
  esac
  local dst; dst="$(fresh_dest "$EXTRAS/$cat/$(basename "$src")")"
  place "$src" "$dst" && state_add "$dst"
}

restore_entry() {   # hint rel label original
  local hint="$1" rel="$2" label="$3" src="$DIR/$2"
  HINT="$hint"
  local fails_before="$FAILURES" scratch="" saved_mode="$MODE"
  if [ -f "$STATE" ] && grep -qxF "done	$rel" "$STATE" && [ -z "$ONLY" ]; then
    return 0
  fi
  if [ ! -e "$src" ]; then
    warn "$label: not in this backup folder"; return 0
  fi
  printf '  %s›%s %s\n' "$D" "$R" "$label"
  # These handlers fix files (line endings, Windows paths) before placing them.
  # In copy mode, work on a scratch copy so the backup itself stays untouched.
  if [ "$MODE" = copy ] && [ "$DRY" = 0 ]; then
    case "$hint" in
      dotfiles|ssh|gnupg|cloud-cli|prism)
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
    vscode)          restore_editor "$src" "Code" code "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" vscode-extensions.txt ;;
    vscode-insiders) restore_editor "$src" "Code - Insiders" code-insiders "/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/bin/code" code-insiders-extensions.txt ;;
    cursor)          restore_editor "$src" "Cursor" cursor "/Applications/Cursor.app/Contents/Resources/app/bin/cursor" cursor-extensions.txt ;;
    vscodium)        restore_editor "$src" "VSCodium" codium "/Applications/VSCodium.app/Contents/Resources/app/bin/codium" vscodium-extensions.txt ;;
    sublime)         place "$src" "$APPSUP/Sublime Text/Packages/User" ;;
    fonts)           restore_fonts "$src" ;;
    firefox|zen|thunderbird) restore_mozilla "$src" "$hint" "$label" ;;
    chromium)        restore_chromium "$src" "$label" ;;
    minecraft-java)  restore_minecraft "$src" ;;
    prism)           restore_prism "$src" ;;
    steam-userdata)  restore_steam "$src" ;;
    ryujinx)         place "$src" "$APPSUP/Ryujinx/bis/user/save" ;;
    dolphin)         restore_dolphin "$src" ;;
    media-desktop)   place "$src" "$HOME/Desktop/From Windows PC" ;;
    media-documents) place "$src" "$HOME/Documents/From Windows PC" ;;
    media-pictures)  place "$src" "$HOME/Pictures/From Windows PC" ;;
    media-music)     place "$src" "$HOME/Music/From Windows PC" ;;
    media-videos)    place "$src" "$HOME/Movies/From Windows PC" ;;
    media-downloads) place "$src" "$HOME/Downloads/From Windows PC" ;;
    *)               restore_archive "$src" "$rel" ;;
  esac
  MODE="$saved_mode"
  [ -n "$scratch" ] && rm -rf "$scratch"
  if [ "$DRY" = 0 ] && [ "$FAILURES" = "$fails_before" ] && ! grep -qxF "done	$rel" "$STATE" 2>/dev/null; then
    printf 'done\t%s\n' "$rel" >> "$STATE"
  fi
  return 0
}

# ──────────────────────────── Homebrew list ─────────────────────────────

APPMAP='Google.Chrome|cask|google-chrome
Mozilla.Firefox|cask|firefox
Brave.Brave|cask|brave-browser
Microsoft.Edge|cask|microsoft-edge
VivaldiTechnologies.Vivaldi|cask|vivaldi
Opera.Opera|cask|opera
Opera.OperaGX|cask|opera-gx
TheBrowserCompany.Arc|cask|arc
Zen-Team.Zen-Browser|cask|zen
Mozilla.Thunderbird|cask|thunderbird
Microsoft.VisualStudioCode|cask|visual-studio-code
Microsoft.VisualStudioCode.Insiders|cask|visual-studio-code@insiders
Anysphere.Cursor|cask|cursor
VSCodium.VSCodium|cask|vscodium
SublimeHQ.SublimeText.*|cask|sublime-text
Git.Git|brew|git
GitHub.cli|brew|gh
GitHub.GitHubDesktop|cask|github
GitExtensionsTeam.GitExtensions|cask|fork
Axosoft.GitKraken|cask|gitkraken
Microsoft.PowerShell|cask|powershell
OpenJS.NodeJS*|brew|node
CoreyButler.NVMforWindows|brew|nvm
Schniz.fnm|brew|fnm
pnpm.pnpm|brew|pnpm
Yarn.Yarn|brew|yarn
Oven-sh.Bun|brew|oven-sh/bun/bun
DenoLand.Deno|brew|deno
Python.Python.3*|brew|python
astral-sh.uv|brew|uv
Anaconda.Miniconda3|cask|miniconda
Anaconda.Anaconda3|cask|anaconda
Rustlang.Rustup|brew|rustup
GoLang.Go|brew|go
EclipseAdoptium.Temurin.*|cask|temurin
Oracle.JDK.*|cask|temurin
Microsoft.OpenJDK.*|cask|temurin
Microsoft.DotNet.SDK.*|cask|dotnet-sdk
Docker.DockerDesktop|cask|docker
RedHat.Podman-Desktop|cask|podman-desktop
Hashicorp.Terraform|brew|hashicorp/tap/terraform
Kubernetes.kubectl|brew|kubectl
Helm.Helm|brew|helm
Amazon.AWSCLI|brew|awscli
Microsoft.AzureCLI|brew|azure-cli
Google.CloudSDK|cask|gcloud-cli
JetBrains.Toolbox|cask|jetbrains-toolbox
JetBrains.IntelliJIDEA.Community*|cask|intellij-idea-ce
JetBrains.IntelliJIDEA.Ultimate*|cask|intellij-idea
JetBrains.PyCharm.Community*|cask|pycharm-ce
JetBrains.PyCharm.Professional*|cask|pycharm
JetBrains.WebStorm*|cask|webstorm
JetBrains.Rider*|cask|rider
JetBrains.CLion*|cask|clion
JetBrains.GoLand*|cask|goland
JetBrains.DataGrip*|cask|datagrip
Google.AndroidStudio|cask|android-studio
Postman.Postman|cask|postman
Insomnia.Insomnia|cask|insomnia
Bruno.Bruno|cask|bruno
dbeaver.dbeaver|cask|dbeaver-community
Wireshark.Wireshark|cask|wireshark-app
WiresharkFoundation.Wireshark|cask|wireshark-app
Insecure.Nmap|brew|nmap
PuTTY.PuTTY|skip|built into macOS: ssh in Terminal
WinSCP.WinSCP|cask|cyberduck
TimKosse.FileZilla.Client|cask|filezilla
Notepad++.Notepad++|cask|coteditor
Obsidian.Obsidian|cask|obsidian
Notion.Notion|cask|notion
Discord.Discord|cask|discord
SlackTechnologies.Slack|cask|slack
Zoom.Zoom|cask|zoom
Microsoft.Teams|cask|microsoft-teams
Telegram.TelegramDesktop|cask|telegram
OpenWhisperSystems.Signal|cask|signal
Spotify.Spotify|cask|spotify
Valve.Steam|cask|steam
EpicGames.EpicGamesLauncher|cask|epic-games
GOG.Galaxy|cask|gog-galaxy
ElectronicArts.EADesktop|cask|ea
Ubisoft.Connect|cask|ubisoft-connect
Mojang.MinecraftLauncher|cask|minecraft
PrismLauncher.PrismLauncher|cask|prismlauncher
DolphinEmulator.Dolphin|cask|dolphin
Libretro.RetroArch|cask|retroarch
PCSX2Team.PCSX2|cask|pcsx2
Betaflight.BetaflightConfigurator|cask|betaflight-configurator
OBSProject.OBSStudio|cask|obs
VideoLAN.VLC|cask|vlc
HandBrake.HandBrake|cask|handbrake-app
Audacity.Audacity|cask|audacity
BlenderFoundation.Blender|cask|blender
GIMP.GIMP*|cask|gimp
Inkscape.Inkscape|cask|inkscape
KDE.Krita|cask|krita
Figma.Figma|cask|figma
7zip.7zip|cask|keka
RARLab.WinRAR|cask|keka
Bitwarden.Bitwarden|cask|bitwarden
AgileBits.1Password|cask|1password
KeePassXCTeam.KeePassXC|cask|keepassxc
DominikReichl.KeePass|cask|keepassxc
Dropbox.Dropbox|cask|dropbox
Google.GoogleDrive|cask|google-drive
Microsoft.OneDrive|cask|onedrive
Microsoft.Office|cask|microsoft-office
Adobe.Acrobat.Reader.*|cask|adobe-acrobat-reader
qBittorrent.qBittorrent|cask|qbittorrent
Logitech.GHUB|cask|logitech-g-hub
Logitech.OptionsPlus|cask|logi-options+
TeamViewer.TeamViewer|cask|teamviewer
AnyDesk.AnyDesk|cask|anydesk
Parsec.Parsec|cask|parsec
Malwarebytes.Malwarebytes|cask|malwarebytes
NordSecurity.NordVPN|cask|nordvpn
Proton.ProtonVPN|cask|protonvpn
Tailscale.Tailscale|cask|tailscale-app
Microsoft.PowerToys|cask|raycast
voidtools.Everything|skip|Spotlight (Cmd-Space) does this
ShareX.ShareX|cask|shottr
Microsoft.WindowsTerminal|cask|ghostty
Microsoft.WSL|skip|not needed: macOS is already Unix'

build_brewfile() {
  local winget="$DIR/Configs/manifests/winget.json" out="$DIR/Brewfile" ids id line pat kind name mapped total=0 n=0 unmatched=""
  [ -f "$winget" ] || return 0
  ids="$(LC_ALL=C tr -d '\r' < "$winget" | grep -o '"PackageIdentifier"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/' | sort -u)"
  [ -n "$ids" ] || return 0
  {
    echo "# Apps that were installed on your Windows PC, matched to their Mac versions."
    echo "# Install them all:  brew bundle --file=\"$DIR/Brewfile\""
    echo "# Delete any line you don't want first."
    echo
  } > "$out.tmp"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    total=$((total + 1)); mapped=""
    while IFS='|' read -r pat kind name; do
      # shellcheck disable=SC2254
      case "$id" in $pat) mapped="$kind|$name"; break ;; esac
    done <<EOF
$APPMAP
EOF
    if [ -z "$mapped" ]; then unmatched="$unmatched$id
"; continue; fi
    kind="${mapped%%|*}"; name="${mapped#*|}"
    case "$kind" in
      brew) line="brew \"$name\"" ;;
      cask) line="cask \"$name\"" ;;
      skip) printf '# %-40s %s\n' "$id" "$name" >> "$out.tmp.skip"; continue ;;
    esac
    grep -qxF "$line" "$out.tmp" || { printf '%s\n' "$line" >> "$out.tmp"; n=$((n + 1)); }
  done <<EOF
$ids
EOF
  if [ -f "$out.tmp.skip" ]; then { echo; echo "# Not needed on a Mac:"; cat "$out.tmp.skip"; } >> "$out.tmp"; rm -f "$out.tmp.skip"; fi
  if [ -n "$unmatched" ]; then
    { echo; echo "# No automatic match. Search with: brew search <name>"; printf '%s' "$unmatched" | sed '/^$/d; s/^/#   /'; } >> "$out.tmp"
  fi
  mv "$out.tmp" "$out"
  BREW_COUNT="$n"; BREW_TOTAL="$total"
}

# ─────────────────────────────── pull ───────────────────────────────────

pull_backup() {
  local remote parent leaf winpath size avail rc dest pid cur pct
  [ -n "$PULL_REMOTE" ] || die "--pull needs --remote \"C:/Users/you/mac_migration_backup\""
  remote="$(printf '%s' "$PULL_REMOTE" | tr '\\' '/')"; remote="${remote%/}"
  parent="${remote%/*}"; leaf="${remote##*/}"
  winpath="$(printf '%s' "$remote" | tr '/' '\\')"
  SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=/tmp/mm-%C" -o ControlPersist=300 -o ServerAliveInterval=30 -o ConnectTimeout=15)

  step "Connecting to $PULL_TARGET"
  info "Sign in with your Windows password (for a Microsoft account, that's the account password)."
  size="$(ssh "${SSH_OPTS[@]}" "$PULL_TARGET" "type \"$winpath\\transfer-size.txt\"" 2>>"$LOG" | tr -dc '0-9')"
  [ -n "$size" ] || die "Couldn't read the backup on the PC. Check the address, that SSH is on, and that the backup finished."
  ok "Backup found: $(human_kb $((size / 1024)))"

  mkdir -p "$PULL_PARENT" || die "Can't create $PULL_PARENT"
  avail="$(df -Pk "$PULL_PARENT" | awk 'NR == 2 { print $4 }')"
  if [ -n "$avail" ] && [ "$((size / 1024))" -gt "$avail" ]; then
    die "Not enough space: need $(human_kb $((size / 1024))), $(human_kb "$avail") free on this Mac."
  fi

  dest="$PULL_PARENT/$leaf"
  if [ -e "$dest" ] && ! ask "$(pretty "$dest") already exists. Update it in place?" y; then
    die "Stopped. Move the old folder or use --into to pick another place."
  fi

  step "Copying $(human_kb $((size / 1024))) from the PC"
  if have pv; then
    ssh "${SSH_OPTS[@]}" "$PULL_TARGET" "tar -cf - -C \"$parent\" \"$leaf\"" | pv -s "$size" | tar -xf - -C "$PULL_PARENT"
    rc=$?
  else
    ( set -o pipefail; ssh "${SSH_OPTS[@]}" "$PULL_TARGET" "tar -cf - -C \"$parent\" \"$leaf\"" 2>>"$LOG" | tar -xf - -C "$PULL_PARENT" 2>>"$LOG" ) &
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
  ( cd "$DIR" && sha_check "MANIFEST.sha256" 2>/dev/null ) | {
    i=0
    while IFS= read -r line; do
      i=$((i + 1))
      case "$line" in *": OK") ;; *) printf '%s\n' "$line" >> "$fails" ;; esac
      [ $((i % 250)) -eq 0 ] && [ -t 1 ] && printf '\r  %d of %d' "$i" "$total"
    done
    [ -t 1 ] && printf '\r%40s\r' ""
  }
  if [ -s "$fails" ]; then
    VERIFY_FAILED="$(wc -l < "$fails" | tr -d ' ')"
    fail "$VERIFY_FAILED files don't match what was on the PC:"
    head -n 15 "$fails" | sed 's/^/      /'
    [ "$VERIFY_FAILED" -gt 15 ] && info "…and $((VERIFY_FAILED - 15)) more (see $(pretty "$LOG"))"
    cat "$fails" >> "$LOG"
    rm -f "$fails"
    if [ "$MODE" = move ] && [ "$DRY" = 0 ]; then
      info "Restoring will continue in copy mode so the backup folder stays intact for a second attempt."
      MODE=copy
    fi
    ask "Restore anyway? (Damaged files are restored as they are.)" n || die "Stopped. Copy the backup again and re-run."
  else
    ok "All $total files match"
  fi
  rm -f "$fails" 2>/dev/null
}

# ──────────────────────────────── main ──────────────────────────────────

printf '\n%s%sMac Migration Assistant%s %s· restore %s%s\n' "$B" "$ACC" "$R" "$D" "$VERSION" "$R"
is_mac || info "Not running on macOS. Mac folders will be created under $HOME/Library anyway (test mode)."
[ "$DRY" = 1 ] && info "Dry run: nothing will be changed."

[ -n "$PULL_TARGET" ] && pull_backup

if [ -z "$DIR" ]; then
  if   [ -f "$SCRIPT_DIR/restore-map.tsv" ];              then DIR="$SCRIPT_DIR"
  elif [ -f "$HOME/mac_migration_backup/restore-map.tsv" ]; then DIR="$HOME/mac_migration_backup"
  else die "Can't find a backup. Use --dir PATH, or --pull to download one."
  fi
fi
DIR="$(cd "$DIR" 2>/dev/null && pwd)" || die "Backup folder not found."
[ -f "$DIR/restore-map.tsv" ] || die "$DIR doesn't look like a Mac Migration Assistant backup (no restore-map.tsv)."

if [ "$DRY" = 0 ] && [ -w "$DIR" ]; then
  cat "$LOG" >> "$DIR/restore.log" 2>/dev/null; rm -f "$LOG"; LOG="$DIR/restore.log"
fi
STATE="$DIR/.restore-state"
log "mac_restore.sh $VERSION on $(uname -sr), backup $DIR"

if [ -z "$MODE" ]; then
  case "$DIR" in
    /Volumes/*) MODE=copy ;;     # external drive: leave it untouched
    *)          MODE=move ;;     # same disk: moving is instant and needs no extra space
  esac
fi

step "Backup"
info "$(pretty "$DIR") · $(human_kb "$(size_kb "$DIR")")"
[ "$MODE" = move ] && info "Files are moved out of the backup folder into place (instant, no extra space). Use --copy to keep it intact."

[ "$VERIFY" = 1 ] && verify_backup
[ "$VERIFY_ONLY" = 1 ] && { say ""; exit 0; }

# What's in the map, grouped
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
fi

wanted() {   # hint rel
  case "$WANT" in *",all,"*) return 0 ;; esac
  case "$WANT" in *",$1,"*|*",${2%%/*},"*) return 0 ;; esac
  return 1
}

step "Putting things in place"
[ "$DRY" = 0 ] && touch "$STATE"
# Settings first (so git/ssh are ready before projects), then everything else in backup order.
for pass in 1 2; do
  while IFS=$'\t' read -r hint rel label orig <&3; do
    [ -n "$hint" ] || continue
    case "$rel" in Configs/*) [ "$pass" = 1 ] || continue ;; *) [ "$pass" = 2 ] || continue ;; esac
    wanted "$hint" "$rel" || continue
    restore_entry "$hint" "$rel" "$label" "$orig"
  done 3< "$DIR/restore-map.tsv"
done

# Apps
BREW_COUNT=0; BREW_TOTAL=0
if [ "$DRY" = 0 ] && { wanted apps "Configs/"; }; then
  build_brewfile
  if [ "${BREW_TOTAL:-0}" -gt 0 ]; then
    step "Apps"
    ok "Matched $BREW_COUNT of $BREW_TOTAL Windows apps to Mac versions: $(pretty "$DIR/Brewfile")"
    if have brew; then
      if ask "Install those $BREW_COUNT apps with Homebrew now? (Review the list first if you're unsure.)" n; then
        brew bundle --file="$DIR/Brewfile" </dev/null || warn "Some apps didn't install; brew printed which."
      else
        later "Install your apps when ready:  brew bundle --file=\"$(pretty "$DIR")/Brewfile\""
      fi
    else
      later "Install Homebrew (brew.sh), then:  brew bundle --file=\"$(pretty "$DIR")/Brewfile\""
    fi
  fi
fi

# Tidy up empty folders left behind by moves
if [ "$DRY" = 0 ] && [ "$MODE" = move ]; then
  for c in $cats; do [ -d "$DIR/$c" ] && find "$DIR/$c" -depth -type d -empty -exec rmdir {} \; 2>/dev/null; done
fi

# ─────────────────────────────── summary ────────────────────────────────

step "Done"
if [ "$DRY" = 1 ]; then
  info "Dry run finished. Run again without --dry-run to do it."
else
  ok "$(plural "$FILES" "file") restored$( [ "$SAME" -gt 0 ] && printf ', %s already identical' "$SAME")"
  [ "$REPOS" -gt 0 ]     && ok "$(plural "$REPOS" "git repository" "git repositories") in $(pretty "$PROJECTS_DIR")"
  [ "$CONFLICTS" -gt 0 ] && warn "$(plural "$CONFLICTS" file) already existed with different contents; the Windows versions were saved as “… (from Windows)”"
  [ "$FAILURES" -gt 0 ]  && fail "$(plural "$FAILURES" item) couldn't be written. Details in $(pretty "$LOG")"
  [ -d "$EXTRAS" ]       && info "Windows-only bits (and anything without a Mac home) are in $(pretty "$EXTRAS")"
fi

if [ -s "$NEXT" ]; then
  printf '\n%sStill to do%s\n' "$B" "$R"
  i=0
  while IFS= read -r line; do i=$((i + 1)); printf '  %s%d.%s %s\n' "$ACC" "$i" "$R" "$line"; done < "$NEXT"
fi
if [ "$DRY" = 0 ]; then
  printf '\n  %sThe full report from the PC is %s/MIGRATION_REPORT.md. Log: %s%s\n' "$D" "$(pretty "$DIR")" "$(pretty "$LOG")" "$R"
  [ "$MODE" = move ] && printf '  %sOnce you have checked everything, you can delete %s.%s\n' "$D" "$(pretty "$DIR")" "$R"
fi
printf '\n'
[ "$FAILURES" -eq 0 ]

#!/usr/bin/env bash
# shellcheck disable=SC2086  # $SHA is a command plus its flags, split on purpose
#
#  End-to-end tests for migrate.sh. Builds fake homes for Windows, macOS and
#  Linux, backs them up, restores them as another OS into a throwaway home, and
#  checks where everything landed. MIGRATE_OS makes one Linux or macOS machine
#  play every role. Needs git.
#
#    bash tests/test_migrate.sh

set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/migrate.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/migrate-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
export NO_COLOR=1 GIT_CONFIG_NOSYSTEM=1
unset XDG_CONFIG_HOME XDG_DATA_HOME
# Playing Linux on a Mac: give the script a package manager to find. The stub
# is never run (nothing is installed without asking), only looked up.
if ! command -v apt-get >/dev/null && ! command -v dnf >/dev/null && ! command -v pacman >/dev/null && ! command -v zypper >/dev/null; then
  mkdir -p "$WORK/bin"; printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/apt-get"; chmod +x "$WORK/bin/apt-get"; PATH="$WORK/bin:$PATH"
fi
# A case-insensitive disk (the macOS default) can't hold File and file side by side.
mkdir -p "$WORK/case"; : > "$WORK/case/a"
CASE_SENSITIVE=1; [ -e "$WORK/case/A" ] && CASE_SENSITIVE=0
command -v timeout >/dev/null && TIMEOUT="timeout 120"
if command -v shasum >/dev/null; then SHA="shasum -a 256"; else SHA="sha256sum"; fi

PASS=0; FAILED=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
skip() { printf '  skip %s (%s)\n' "$1" "$2"; }
flunk() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d="$1"; shift; if "$@"; then pass "$d"; else flunk "$d"; return 1; fi; }
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }   # GNU first: GNU stat -f means "filesystem"
has() { grep -q -- "$2" "$1" 2>/dev/null; }
hasnt() { ! grep -q -- "$2" "$1" 2>/dev/null; }

# run OS HOME args... → runs migrate.sh as that OS with an isolated home; output in $OUT, status in $RC
run() {
  local os="$1" h="$2"; shift 2
  mkdir -p "$h"
  OUT="$(MIGRATE_OS="$os" HOME="$h" TMPDIR="$WORK" ${TIMEOUT:-} bash "$SCRIPT" "$@" </dev/null 2>&1)"; RC=$?
}

git_repo() {   # git_repo DIR → a repo with an executable script and a node_modules folder
  mkdir -p "$1/node_modules/left-pad"
  printf 'x\n' > "$1/node_modules/left-pad/index.js"
  printf '#!/bin/sh\necho hi\n' > "$1/run.sh"; chmod +x "$1/run.sh"
  git -C "$1" init -q
  git -C "$1" add run.sh
  git -C "$1" -c user.name=t -c user.email=t@t commit -qm init
}

# A backup shaped like the Windows app writes it.
make_windows_backup() {
  local b="$1" g
  mkdir -p "$b/Configs/dotfiles" "$b/Configs/ssh" "$b/Configs/manifests" "$b/Projects/myapp" \
           "$b/Media_Docs/Documents/Taxes" "$b/Game_Saves/SomeGame"
  printf '[user]\r\n\tname = Jane Doe\r\n[credential]\r\n\thelper = manager\r\n[core]\r\n\tautocrlf = true\r\n\teditor = "C:\\\\Program Files\\\\Notepad++\\\\notepad++.exe"\r\n' \
    > "$b/Configs/dotfiles/.gitconfig"
  printf 'machine example.com login me password windows\n' > "$b/Configs/dotfiles/.netrc"
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfake\n-----END OPENSSH PRIVATE KEY-----\n' > "$b/Configs/ssh/id_ed25519"
  printf 'ssh-ed25519 AAAA test\n' > "$b/Configs/ssh/id_ed25519.pub"
  printf 'Host gh\r\n  HostName github.com\r\n  IdentityFile C:\\Users\\jane\\.ssh\\id_ed25519\r\n' > "$b/Configs/ssh/config"
  printf 'github.com ssh-ed25519 AAAAhost\n' > "$b/Configs/ssh/known_hosts"
  printf 'return 1040\n' > "$b/Media_Docs/Documents/Taxes/2025.txt"
  printf 'slot1\n' > "$b/Game_Saves/SomeGame/save.dat"
  printf '{"Sources":[{"Packages":[{"PackageIdentifier":"Mozilla.Firefox"},{"PackageIdentifier":"Microsoft.VisualStudioCode"},{"PackageIdentifier":"Git.Git"},{"PackageIdentifier":"Python.Python.3.12"},{"PackageIdentifier":"Some.Unknown"}]}]}\r\n' \
    > "$b/Configs/manifests/winget.json"

  # A repo as git for Windows leaves it: exec bit lost, filemode/autocrlf set.
  g="$b/Projects/myapp"
  git_repo "$g"; rm -rf "$g/node_modules"
  chmod -x "$g/run.sh"
  git -C "$g" config core.filemode false
  git -C "$g" config core.autocrlf true

  {
    printf 'dotfiles\tConfigs/dotfiles\tDotfiles\t%%USERPROFILE%%\r\n'
    printf 'ssh\tConfigs/ssh\tSSH keys\t%%USERPROFILE%%\\.ssh\r\n'
    printf 'projects\tProjects/myapp\tmyapp\tC:\\code\\myapp\r\n'
    printf 'media-documents\tMedia_Docs/Documents\tDocuments\tDocuments\r\n'
    printf 'something-new\tGame_Saves/SomeGame\tSomeGame\t%%APPDATA%%\r\n'
  } > "$b/restore-map.tsv"
  ( cd "$b" && find Configs Projects Media_Docs Game_Saves -type f ! -path '*/.git/*' -print0 |
      xargs -0 $SHA > MANIFEST.sha256 )
  cp "$ROOT/apps.tsv" "$b/"
}

# A Linux home with one of everything.
make_linux_home() {
  local h="$1"
  mkdir -p "$h/.ssh" "$h/.config/Code/User" "$h/.config/nvim" "$h/.mozilla/firefox/abc.default/cache2" \
           "$h/.config/google-chrome/Default" "$h/Documents/notes" "$h/.minecraft/saves/World1" "$h/.minecraft/versions"
  printf '[user]\n\tname = Jane\n[credential]\n\thelper = libsecret\n[core]\n\texcludesfile = %s/.gitignore_global\n' "$h" > "$h/.gitconfig"
  printf '*.log\n' > "$h/.gitignore_global"
  printf 'export PATH="$HOME/bin:$PATH"\n' > "$h/.bashrc"
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfake\n-----END OPENSSH PRIVATE KEY-----\n' > "$h/.ssh/id_ed25519"; chmod 600 "$h/.ssh/id_ed25519"
  printf 'Host box\n  IdentityFile %s/.ssh/id_ed25519\n' "$h" > "$h/.ssh/config"
  printf '{"editor.fontSize": 14}\n' > "$h/.config/Code/User/settings.json"
  printf 'vim.o.number = true\n' > "$h/.config/nvim/init.lua"
  printf '[General]\nStartWithLastProfile=1\n\n[Profile0]\nName=default\nIsRelative=1\nPath=abc.default\nDefault=1\n' > "$h/.mozilla/firefox/profiles.ini"
  printf 'user_pref("a", 1);\n' > "$h/.mozilla/firefox/abc.default/prefs.js"
  printf 'cached\n' > "$h/.mozilla/firefox/abc.default/cache2/entry"
  printf '{"profile":{"info_cache":{"Default":{"name":"Jane"}}}}\n' > "$h/.config/google-chrome/Local State"
  printf '{"roots":{"bookmark_bar":{"name":"Bar","children":[{"type":"url","name":"Example","url":"https://example.com/"}]}}}\n' \
    > "$h/.config/google-chrome/Default/Bookmarks"
  printf 'v\n' > "$h/.config/google-chrome/Default/Login Data"
  printf 'hello\n' > "$h/Documents/notes/a.txt"
  printf 'win\n' > "$h/Documents/notes/what?.txt"
  printf 'one\n' > "$h/Documents/notes/Readme"; printf 'two\n' > "$h/Documents/notes/README"
  printf 'lvl\n' > "$h/.minecraft/saves/World1/level.dat"
  printf 'jar\n' > "$h/.minecraft/versions/big.jar"
  git_repo "$h/Projects/app"
}

# A Mac home.
make_mac_home() {
  local h="$1" as="$1/Library/Application Support"
  mkdir -p "$h/.ssh" "$as/Code/User" "$as/Firefox/Profiles/xyz.default-release" "$h/Movies"
  printf '[credential]\n\thelper = osxkeychain\n' > "$h/.gitconfig"
  printf 'eval "$(/opt/homebrew/bin/brew shellenv)"\n' > "$h/.zshrc"
  printf 'Host *\n  UseKeychain yes\n  AddKeysToAgent yes\n  IdentityFile ~/.ssh/id_ed25519\n' > "$h/.ssh/config"
  printf '{"editor.fontSize": 16}\n' > "$as/Code/User/settings.json"
  printf '[Profile0]\nName=default-release\nIsRelative=1\nPath=Profiles/xyz.default-release\nDefault=1\n' > "$as/Firefox/profiles.ini"
  printf 'user_pref("b", 2);\n' > "$as/Firefox/Profiles/xyz.default-release/prefs.js"
  printf 'frames\n' > "$h/Movies/clip.mp4"
}

echo "migrate.sh tests"

check "bash -n" bash -n "$SCRIPT"
if command -v shellcheck >/dev/null; then
  check "shellcheck" shellcheck -x "$SCRIPT"
fi

echo; echo "Windows → Mac (backup from the Windows app)"
B="$WORK/w-clean"; make_windows_backup "$B"
run mac "$WORK/h0" restore --dir "$B" --verify-only
check "verify-only passes on a good backup" [ "$RC" = 0 ]
check "verify-only reports all files match" grep -q "files match" <<<"$OUT"

B="$WORK/w-damaged"; make_windows_backup "$B"
printf 'tampered\n' >> "$B/Media_Docs/Documents/Taxes/2025.txt"
run mac "$WORK/h1" restore --dir "$B" --yes
check "damaged backup exits non-zero" [ "$RC" != 0 ]
check "damaged file is named" grep -q "2025.txt" <<<"$OUT"
check "nothing restored from a damaged backup" [ ! -e "$WORK/h1/.gitconfig" ]
run mac "$WORK/h1" restore --dir "$B" --verify-only
check "verify-only on a damaged backup exits non-zero" [ "$RC" != 0 ]

B="$WORK/w-dry"; make_windows_backup "$B"
before="$(cd "$B" && find . | sort | $SHA)"
run mac "$WORK/h2" restore --dir "$B" --yes --dry-run
after="$(cd "$B" && find . | sort | $SHA)"
check "dry run exits 0" [ "$RC" = 0 ]
check "dry run leaves home empty" [ -z "$(ls -A "$WORK/h2")" ]
check "dry run leaves backup untouched" [ "$before" = "$after" ]

B="$WORK/w-copy"; make_windows_backup "$B"
H="$WORK/h3"; mkdir -p "$H"
printf 'machine other.com login mac password mac\n' > "$H/.netrc"; chmod 644 "$H/.netrc"
run mac "$H" restore --dir "$B" --yes --copy --projects-dir "$H/Projects"
check "copy restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "gitconfig: credential helper → osxkeychain" has "$H/.gitconfig" 'helper = osxkeychain'
check "gitconfig: autocrlf true → input" has "$H/.gitconfig" 'autocrlf = input'
check "gitconfig: Windows editor path commented out" has "$H/.gitconfig" '^# disabled by migration.*editor'
check "gitconfig: CRLF stripped" hasnt "$H/.gitconfig" "$(printf '\r')"
check "ssh config: IdentityFile rewritten" has "$H/.ssh/config" 'IdentityFile ~/.ssh/id_ed25519$'
check "ssh: ~/.ssh is 700" [ "$(mode_of "$H/.ssh")" = 700 ]
check "ssh: private key is 600" [ "$(mode_of "$H/.ssh/id_ed25519")" = 600 ]
check "ssh: public key is 644" [ "$(mode_of "$H/.ssh/id_ed25519.pub")" = 644 ]
check "ssh: keychain hint given" grep -q 'ssh-add --apple-use-keychain ~/.ssh/id_ed25519' <<<"$OUT"
check "existing .netrc kept" has "$H/.netrc" other.com
check "Windows .netrc saved beside it" [ -f "$H/.netrc (from Windows)" ]
check "conflicting .netrc copy is 600" [ "$(mode_of "$H/.netrc (from Windows)")" = 600 ]
check "project: exec bit restored from git index" [ -x "$H/Projects/myapp/run.sh" ]
check "project: core.filemode=false removed" sh -c "! git -C '$H/Projects/myapp' config --local core.filemode"
check "project: autocrlf → input" [ "$(git -C "$H/Projects/myapp" config --local core.autocrlf)" = input ]
check "documents land in ~/Documents/From Windows PC" [ -f "$H/Documents/From Windows PC/Taxes/2025.txt" ]
check "unknown item lands in Extras" [ -f "$H/Documents/Windows PC Extras/Game saves/SomeGame/save.dat" ]
check "Brewfile written from the winget list" has "$B/Brewfile" 'cask "firefox"'
check "Brewfile maps VS Code" has "$B/Brewfile" 'cask "visual-studio-code"'
check "Brewfile maps a wildcard winget ID (Python.Python.3.12)" has "$B/Brewfile" 'brew "python"'
check "Brewfile lists what has no match" has "$B/Brewfile" 'no match: Some.Unknown'
check "copy mode keeps the backup verifiable" sh -c "cd '$B' && $SHA -c MANIFEST.sha256 >/dev/null"

run mac "$H" restore --dir "$B" --yes --copy --projects-dir "$H/Projects"
check "second run exits 0" [ "$RC" = 0 ]
check "second run adds no duplicate project" [ ! -e "$H/Projects/myapp (from Windows)" ]
check "second run adds no second .netrc copy" [ ! -e "$H/.netrc (from Windows 2)" ]

B="$WORK/w-only"; make_windows_backup "$B"
H="$WORK/h4"
run mac "$H" restore --dir "$B" --yes --copy --only ssh
check "--only ssh restores keys" [ -f "$H/.ssh/id_ed25519" ]
check "--only ssh skips dotfiles" [ ! -e "$H/.gitconfig" ]

B="$WORK/w-move"; make_windows_backup "$B"
H="$WORK/h5"
run mac "$H" restore --dir "$B" --yes --projects-dir "$H/Projects"
check "move restore exits 0" [ "$RC" = 0 ]
check "move: source gone from backup" [ ! -e "$B/Media_Docs/Documents/Taxes/2025.txt" ]
check "move: restore log written into the backup" [ -s "$B/restore.log" ]

echo; echo "Windows → Linux"
B="$WORK/w-linux"; make_windows_backup "$B"
H="$WORK/h6"
run linux "$H" restore --dir "$B" --yes --copy --projects-dir "$H/Projects"
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "gitconfig: manager → cache helper" has "$H/.gitconfig" 'helper = cache --timeout=28800'
check "documents land in ~/Documents/From Windows PC" [ -f "$H/Documents/From Windows PC/Taxes/2025.txt" ]
check "exec bit restored" [ -x "$H/Projects/myapp/run.sh" ]
check "install-apps.sh written" [ -f "$B/install-apps.sh" ]
check "install-apps.sh: Firefox from Flathub" has "$B/install-apps.sh" 'flathub org.mozilla.firefox'
check "install-apps.sh: git from the package manager" grep -qE '^ok .*(install|-S).* git ' "$B/install-apps.sh"
check "install-apps.sh is valid bash" bash -n "$B/install-apps.sh"

echo; echo "Linux → Mac (backup made by migrate.sh)"
S="$WORK/linux-home"; make_linux_home "$S"
run linux "$S" backup --out "$WORK/lbak" --dry-run --yes
check "backup dry run exits 0" [ "$RC" = 0 ]
check "backup dry run writes nothing" [ ! -e "$WORK/lbak" ]
run linux "$S" backup --out "$WORK/lbak" --yes
check "backup exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
L="$WORK/lbak"
check "backup records the source OS" [ "$(cat "$L/source-os.txt")" = linux ]
check "backup is private (700)" [ "$(mode_of "$L")" = 700 ]
check "backup leaves node_modules out" [ ! -e "$L/Projects/app/node_modules" ]
check "backup leaves Firefox cache out" [ ! -e "$L/Browser_Profiles/Firefox/abc.default/cache2" ]
check "backup leaves Minecraft game files out" [ ! -e "$L/Game_Saves/Minecraft/versions" ]
check "backup keeps only Chrome bookmarks" sh -c "[ -f '$L/Browser_Profiles/Chrome/Default/Bookmarks' ] && [ ! -e '$L/Browser_Profiles/Chrome/Default/Login Data' ]"
check "backup keeps the exec bit" [ -x "$L/Projects/app/run.sh" ]
check "backup flags a Windows-illegal name" grep -q 'windows-name.*what?.txt' "$L/portability.tsv"
if [ "$CASE_SENSITIVE" = 0 ]; then skip "backup flags a case collision" "case-insensitive disk"; else
check "backup flags a case collision" grep -q 'case-collision' "$L/portability.tsv"; fi
check "backup checksums verify" sh -c "cd '$L' && $SHA -c MANIFEST.sha256 >/dev/null"
check "backup carries the restore tools" sh -c "[ -f '$L/migrate.sh' ] && [ -f '$L/apps.tsv' ]"
check "backup has a report" has "$L/MIGRATION_REPORT.md" 'Keep it private'
run linux "$S" backup --out "$S/Documents" --yes
check "backup refuses to overwrite a folder that isn't a backup" [ "$RC" != 0 ]

cp -pR "$L" "$WORK/lbak2"   # for Linux → Linux below
H="$WORK/h7"
run mac "$H" restore --dir "$L" --yes --copy
AS="$H/Library/Application Support"
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "VS Code settings in Application Support" [ -f "$AS/Code/User/settings.json" ]
check "Firefox profile under Profiles/" [ -f "$AS/Firefox/Profiles/abc.default-linux/prefs.js" ]
check "Firefox profile registered" has "$AS/Firefox/profiles.ini" 'Path=Profiles/abc.default-linux'
check "Chrome bookmarks exported" grep -rq 'https://example.com/' "$H/Documents/Linux PC Extras/Bookmarks"
check "gitconfig: libsecret → osxkeychain" has "$H/.gitconfig" 'helper = osxkeychain'
check "gitconfig: old home path rewritten" has "$H/.gitconfig" "excludesfile = $H/.gitignore_global"
check "ssh config: old home path rewritten" has "$H/.ssh/config" "IdentityFile $H/.ssh/id_ed25519"
check "nvim config in ~/.config" [ -f "$H/.config/nvim/init.lua" ]
check "Minecraft world in Application Support" [ -f "$AS/minecraft/saves/World1/level.dat" ]
check "documents land in ~/Documents/From Linux PC" [ -f "$H/Documents/From Linux PC/notes/a.txt" ]
check "project exec bit survives" [ -x "$H/Projects/app/run.sh" ]
if [ "$CASE_SENSITIVE" = 0 ]; then skip "case collision reported" "case-insensitive disk"; else
check "case collision reported" grep -q 'upper/lower case' <<<"$OUT"; fi

echo; echo "Linux → Linux"
H="$WORK/h8"
run linux "$H" restore --dir "$WORK/lbak2" --yes --copy
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "gitconfig keeps libsecret on the same OS" has "$H/.gitconfig" 'helper = libsecret'
check "Firefox profile in ~/.mozilla/firefox" [ -f "$H/.mozilla/firefox/abc.default-linux/prefs.js" ]
check "Firefox profile registered without Profiles/" has "$H/.mozilla/firefox/profiles.ini" 'Path=abc.default-linux$'
check "VS Code settings in ~/.config/Code" [ -f "$H/.config/Code/User/settings.json" ]

echo; echo "Mac → Linux"
S="$WORK/mac-home"; make_mac_home "$S"
run mac "$S" backup --out "$WORK/mbak" --yes
check "backup exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
printf 'brew git\nbrew node\ncask firefox\ncask raycast\n' > "$WORK/mbak/Configs/manifests/brew.txt"
H="$WORK/h9"
run linux "$H" restore --dir "$WORK/mbak" --yes --skip-verify
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "ssh config: UseKeychain disabled" has "$H/.ssh/config" '^# disabled by migration (macOS only):.*UseKeychain'
check "ssh config: other lines kept" has "$H/.ssh/config" '^  AddKeysToAgent yes'
check "Firefox profile moved out of Profiles/" [ -f "$H/.mozilla/firefox/xyz.default-release-mac/prefs.js" ]
check "VS Code settings in ~/.config/Code" [ -f "$H/.config/Code/User/settings.json" ]
check "videos land in ~/Videos/From Mac" [ -f "$H/Videos/From Mac/clip.mp4" ]
check ".zshrc Homebrew lines flagged" grep -q '.zshrc came from a Mac' <<<"$OUT"
check "install-apps.sh maps a cask to Flathub" has "$WORK/mbak/install-apps.sh" 'flathub org.mozilla.firefox'
check "install-apps.sh maps a formula to the package manager" grep -qE '^ok .* git ' "$WORK/mbak/install-apps.sh"
check "install-apps.sh lists a Mac-only app as no match" has "$WORK/mbak/install-apps.sh" 'no match: raycast'

echo; echo "Mac → Mac"
run mac "$S" backup --out "$WORK/mbak2" --yes
printf 'brew git\ncask raycast\n' > "$WORK/mbak2/Configs/manifests/brew.txt"
H="$WORK/h10"
run mac "$H" restore --dir "$WORK/mbak2" --yes --skip-verify
check "restore exits 0" [ "$RC" = 0 ]
check "Brewfile reinstalls the exact list" sh -c "grep -q 'cask \"raycast\"' '$WORK/mbak2/Brewfile' && grep -q 'brew \"git\"' '$WORK/mbak2/Brewfile'"
check "ssh config keeps UseKeychain" has "$H/.ssh/config" '^  UseKeychain yes'

echo; echo "Desktop app mode (MIGRATE_UI=1)"
ui() { local os="$1" h="$2"; shift 2; OUT="$(MIGRATE_UI=1 MIGRATE_OS="$os" HOME="$h" TMPDIR="$WORK" bash "$SCRIPT" "$@" </dev/null 2>&1)"; RC=$?; }
ui linux "$S" backup --out "$WORK/uibak" --dry-run --yes
check "scan lists items as events" grep -q "^@mma	item	ssh	Configs	SSH keys and config	[0-9]" <<<"$OUT"
dot="$(awk -F'\t' '$2 == "item" && $3 == "dotfiles" { print $6 }' <<<"$OUT")"
check "dotfiles are sized by their own files, not the whole home" [ -n "$dot" ] && [ "$dot" -lt 1048576 ]
check "scan prints no decorated lines" hasnt /dev/stdin '✓' <<<"$OUT"
ui linux "$S" backup --out "$WORK/uibak" --yes
check "backup reports progress" grep -q "^@mma	progress	1	[0-9]" <<<"$OUT"
check "backup reports where it went" grep -qx "@mma	result	backup	$WORK/uibak" <<<"$OUT"
ui linux "$S" backup --out "$WORK/uibak" --yes
check "an old backup isn't replaced without --replace" [ "$RC" != 0 ] && grep -q "^@mma	die	" <<<"$OUT"
ui linux "$S" backup --out "$WORK/uibak" --yes --replace
check "--replace replaces it" [ "$RC" = 0 ] && [ -f "$WORK/uibak/restore-map.tsv" ]
ui mac "$WORK/h12" restore --dir "$WORK/uibak" --yes --copy --projects-dir "$WORK/h12/Projects"
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT" | tail -5
check "restore reports progress" grep -q "^@mma	progress	[0-9]*	[0-9]" <<<"$OUT"
check "restore reports its log" grep -q "^@mma	result	log	" <<<"$OUT"
check "restore reports the app list" grep -q "^@mma	result	apps	.*Brewfile" <<<"$OUT"
ui mac "$WORK/h13" restore --dir "$WORK/uibak" --yes --copy --only Configs
check "--only Configs makes no app list" hasnt /dev/stdin "result	apps" <<<"$OUT"
ui mac "$WORK/h14" restore --dir "$WORK/uibak" --yes --copy --only Configs,apps
check "--only Configs,apps makes one" grep -q "^@mma	result	apps	" <<<"$OUT"
ui linux "$WORK/h12" restore --dir "$WORK"
check "a refusal is a die event" grep -q "^@mma	die	" <<<"$OUT"

echo; echo "Bad input"
run linux "$WORK/h11" --bogus
check "unknown flag exits 2" [ "$RC" = 2 ]
run linux "$WORK/h11" restore --dir "$WORK"
check "folder without restore-map.tsv is refused" [ "$RC" != 0 ]
run linux "$WORK/h11" restore --pull
check "--pull without a value is refused" [ "$RC" = 2 ]
run linux "$WORK/h11" backup restore
check "backup and restore together are refused" [ "$RC" = 2 ]

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" = 0 ]

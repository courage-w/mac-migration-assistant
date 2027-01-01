#!/usr/bin/env bash
#
#  Cross-OS tests: the directions that involve Windows. Runs migrate.ps1 under
#  PowerShell 7 (pwsh) playing a Windows PC, against backups made by migrate.sh,
#  and the other way round. The real-Windows checks (robocopy, icacls, known
#  folders) are in tests/test_migrate.ps1, which CI runs on Windows.
#
#    bash tests/test_cross.sh

set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/migrate-cross.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
unset XDG_CONFIG_HOME XDG_DATA_HOME
export NO_COLOR=1 GIT_CONFIG_NOSYSTEM=1
command -v pwsh >/dev/null || { echo "pwsh (PowerShell 7) is needed for these tests"; exit 1; }

PASS=0; FAILED=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
flunk() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d="$1"; shift; if "$@"; then pass "$d"; else flunk "$d"; return 1; fi; }
has() { grep -q -- "$2" "$1" 2>/dev/null; }

# win PROFILE args... → migrate.ps1 as a Windows PC whose user folder is PROFILE
win() {
  local p="$1"; shift
  mkdir -p "$p/AppData/Roaming" "$p/AppData/Local"
  OUT="$(MIGRATE_OS=windows USERPROFILE="$p" APPDATA="$p/AppData/Roaming" LOCALAPPDATA="$p/AppData/Local" \
         TMPDIR="$WORK" pwsh -NoProfile -NonInteractive -File "$ROOT/migrate.ps1" "$@" </dev/null 2>&1)"; RC=$?
}
# unix OS HOME args... → migrate.sh as that OS
unix() {
  local os="$1" h="$2"; shift 2
  mkdir -p "$h"
  OUT="$(MIGRATE_OS="$os" HOME="$h" TMPDIR="$WORK" bash "$ROOT/migrate.sh" "$@" </dev/null 2>&1)"; RC=$?
}

echo "cross-OS tests (pwsh $(pwsh -NoProfile -c '$PSVersionTable.PSVersion.ToString()'))"

# ── a Windows profile
W="$WORK/winsrc"
mkdir -p "$W/.ssh" "$W/AppData/Roaming/Code/User" "$W/AppData/Roaming/Mozilla/Firefox/Profiles/q1.default-release/cache2" \
         "$W/AppData/Local/Google/Chrome/User Data/Default" "$W/Documents" "$W/source/repos/webapp/node_modules/x" "$W/AppData/Roaming/.minecraft/saves/Island"
printf '[credential]\r\n\thelper = manager\r\n[core]\r\n\tautocrlf = true\r\n' > "$W/.gitconfig"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\r\nfake\r\n-----END OPENSSH PRIVATE KEY-----\r\n' > "$W/.ssh/id_ed25519"
printf 'Host gh\r\n  IdentityFile C:\\Users\\jane\\.ssh\\id_ed25519\r\n' > "$W/.ssh/config"
printf '{"editor.fontSize": 13}\r\n' > "$W/AppData/Roaming/Code/User/settings.json"
printf '[Profile0]\r\nName=default-release\r\nIsRelative=1\r\nPath=Profiles/q1.default-release\r\nDefault=1\r\n' > "$W/AppData/Roaming/Mozilla/Firefox/profiles.ini"
printf 'user_pref("w", 1);\r\n' > "$W/AppData/Roaming/Mozilla/Firefox/Profiles/q1.default-release/prefs.js"
printf 'c\n' > "$W/AppData/Roaming/Mozilla/Firefox/Profiles/q1.default-release/cache2/e"
printf '{"profile":{"info_cache":{"Default":{"name":"Jane"}}}}' > "$W/AppData/Local/Google/Chrome/User Data/Local State"
printf '{"roots":{"bookmark_bar":{"name":"Bar","children":[{"type":"url","name":"W","url":"https://windows.example/"}]}}}' > "$W/AppData/Local/Google/Chrome/User Data/Default/Bookmarks"
printf 'report\r\n' > "$W/Documents/report.txt"
printf 'lvl\n' > "$W/AppData/Roaming/.minecraft/saves/Island/level.dat"
printf 'module.exports = 1\n' > "$W/source/repos/webapp/node_modules/x/i.js"
printf 'console.log(1)\n' > "$W/source/repos/webapp/index.js"
git -C "$W/source/repos/webapp" init -q && git -C "$W/source/repos/webapp" add index.js && git -C "$W/source/repos/webapp" -c user.name=t -c user.email=t@t commit -qm i

echo; echo "Windows backup (migrate.ps1)"
win "$W" backup -Out "$WORK/wbak" -Yes
B="$WORK/wbak"
check "backup exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "source-os is windows" has "$B/source-os.txt" '^windows$'
check "restore-map lists ssh" has "$B/restore-map.tsv" '^ssh	Configs/ssh	'
check "restore-map lists the project" has "$B/restore-map.tsv" 'Projects/webapp'
check "node_modules left out" [ ! -e "$B/Projects/webapp/node_modules" ]
check "Firefox cache left out" [ ! -e "$B/Browser_Profiles/Firefox/Profiles/q1.default-release/cache2" ]
check "manifest verifies with sha256sum" sh -c "cd '$B' && sha256sum -c MANIFEST.sha256 >/dev/null"
check "manifest has Unix line endings" sh -c "! grep -q \"\$(printf '\\r')\" '$B/MANIFEST.sha256'"
check "restore tools copied in" sh -c "[ -f '$B/migrate.sh' ] && [ -f '$B/migrate.ps1' ] && [ -f '$B/apps.tsv' ]"
cp -R "$B" "$WORK/wbak-linux"; cp -R "$B" "$WORK/wbak-win"

echo; echo "Windows → Mac (backup from migrate.ps1, restore by migrate.sh)"
H="$WORK/mac1"
unix mac "$H" restore --dir "$B" --yes
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "gitconfig helper → osxkeychain" has "$H/.gitconfig" 'helper = osxkeychain'
check "ssh IdentityFile rewritten" has "$H/.ssh/config" 'IdentityFile ~/.ssh/id_ed25519'
check "ssh key has no CRLF" sh -c "! grep -q \"\$(printf '\\r')\" '$H/.ssh/id_ed25519'"
check "VS Code settings in Application Support" [ -f "$H/Library/Application Support/Code/User/settings.json" ]
check "Firefox profile registered" has "$H/Library/Application Support/Firefox/profiles.ini" 'Path=Profiles/q1.default-release-windows'
check "Chrome bookmarks exported" grep -rq 'windows.example' "$H/Documents/Windows PC Extras/Bookmarks"
check "Minecraft world placed" [ -f "$H/Library/Application Support/minecraft/saves/Island/level.dat" ]
check "project placed" [ -f "$H/Projects/webapp/index.js" ]
check "documents placed" [ -f "$H/Documents/From Windows PC/report.txt" ]

echo; echo "Windows → Linux"
H="$WORK/lin1"
unix linux "$H" restore --dir "$WORK/wbak-linux" --yes
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "Firefox profile in ~/.mozilla" [ -f "$H/.mozilla/firefox/q1.default-release-windows/prefs.js" ]
check "VS Code settings in ~/.config/Code" [ -f "$H/.config/Code/User/settings.json" ]

echo; echo "Windows → Windows"
P="$WORK/win2"
win "$P" restore -Dir "$WORK/wbak-win" -Yes
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "gitconfig keeps manager" has "$P/.gitconfig" 'helper = manager'
check "VS Code settings in AppData" [ -f "$P/AppData/Roaming/Code/User/settings.json" ]
check "Firefox profile registered" has "$P/AppData/Roaming/Mozilla/Firefox/profiles.ini" 'Path=Profiles/q1.default-release-windows'
check "project placed" [ -f "$P/Projects/webapp/index.js" ]

# ── a Linux home, backed up by migrate.sh
L="$WORK/linsrc"
mkdir -p "$L/.ssh" "$L/.config/Code/User" "$L/.config/nvim" "$L/.mozilla/firefox/k9.default" "$L/Documents" "$L/code/tool" "$L/.local/share/fonts"
printf '[credential]\n\thelper = libsecret\n[core]\n\texcludesfile = %s/.gitignore_global\n\tpager = /usr/bin/less\n' "$L" > "$L/.gitconfig"
printf 'Host *\n  ControlMaster auto\n  ControlPath /tmp/ssh-%%r\n  IdentityFile %s/.ssh/id_ed25519\n' "$L" > "$L/.ssh/config"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfake\n-----END OPENSSH PRIVATE KEY-----\n' > "$L/.ssh/id_ed25519"
printf 'github.com ssh-ed25519 AAAA\n' > "$L/.ssh/known_hosts"
printf '{"editor.fontSize": 15}\n' > "$L/.config/Code/User/settings.json"
printf 'vim.o.number = true\n' > "$L/.config/nvim/init.lua"
printf '[Profile0]\nName=default\nIsRelative=1\nPath=k9.default\nDefault=1\n' > "$L/.mozilla/firefox/profiles.ini"
printf 'user_pref("l", 1);\n' > "$L/.mozilla/firefox/k9.default/prefs.js"
printf 'notes\n' > "$L/Documents/notes.txt"
printf 'bad\n' > "$L/Documents/ratio 3:4.txt"
printf 'font\n' > "$L/.local/share/fonts/Inter.ttf"
printf '#!/bin/sh\n' > "$L/code/tool/run.sh"; chmod +x "$L/code/tool/run.sh"
ln -s run.sh "$L/code/tool/link.sh"
git -C "$L/code/tool" init -q && git -C "$L/code/tool" add . && git -C "$L/code/tool" -c user.name=t -c user.email=t@t commit -qm i
unix linux "$L" backup --out "$WORK/lbak" --yes
check "linux backup exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
printf 'flatpak\n' > /dev/null
printf 'org.mozilla.firefox\ncom.visualstudio.code\norg.unknown.App\n' > "$WORK/lbak/Configs/manifests/flatpak.txt"
printf '# pm=apt\ngit\nnodejs\nlibfoo-dev\n' > "$WORK/lbak/Configs/manifests/linux-packages.txt"

echo; echo "Linux → Windows (backup from migrate.sh, restore by migrate.ps1)"
P="$WORK/win3"
win "$P" restore -Dir "$WORK/lbak" -Yes -SkipVerify
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "gitconfig: libsecret → manager" has "$P/.gitconfig" 'helper = manager'
check "gitconfig: old home rewritten" has "$P/.gitconfig" "excludesfile = $P/.gitignore_global"
check "gitconfig: Unix-only path disabled" has "$P/.gitconfig" '^# disabled by migration (Linux path):.*pager = /usr/bin/less'
check "ssh config: ControlMaster disabled" has "$P/.ssh/config" '^# disabled by migration (not supported on Windows):.*ControlMaster'
check "ssh config: IdentityFile rewritten" has "$P/.ssh/config" "IdentityFile $P/.ssh/id_ed25519"
check "ssh key placed" [ -f "$P/.ssh/id_ed25519" ]
check "known_hosts placed" [ -f "$P/.ssh/known_hosts" ]
check "nvim config in LOCALAPPDATA" [ -f "$P/AppData/Local/nvim/init.lua" ]
check "VS Code settings in AppData" [ -f "$P/AppData/Roaming/Code/User/settings.json" ]
check "Firefox profile under Profiles/" [ -f "$P/AppData/Roaming/Mozilla/Firefox/Profiles/k9.default-linux/prefs.js" ]
check "Firefox profile registered" has "$P/AppData/Roaming/Mozilla/Firefox/profiles.ini" 'Path=Profiles/k9.default-linux'
check "font placed" [ -f "$P/AppData/Local/Microsoft/Windows/Fonts/Inter.ttf" ]
check "project placed" [ -f "$P/Projects/tool/run.sh" ]
check "project: filemode off for Windows" [ "$(git -C "$P/Projects/tool" config core.filemode)" = false ]
check "documents placed" [ -f "$P/Documents/From Linux PC/notes.txt" ]
check "Windows-illegal name reported" grep -q "couldn't come across as named" <<<"$OUT"
check "install-apps.ps1: Firefox" has "$WORK/lbak/install-apps.ps1" "ok 'Mozilla.Firefox'"
check "install-apps.ps1: git from apt list" has "$WORK/lbak/install-apps.ps1" "ok 'Git.Git'"
check "install-apps.ps1: unknown flatpak listed" has "$WORK/lbak/install-apps.ps1" 'no match: org.unknown.App'
check "install-apps.ps1 parses" pwsh -NoProfile -c "\$e=\$null; [void][Management.Automation.Language.Parser]::ParseFile('$WORK/lbak/install-apps.ps1',[ref]\$null,[ref]\$e); if (\$e) { exit 1 }"

echo; echo "Mac → Windows"
M="$WORK/macsrc"
mkdir -p "$M/.ssh" "$M/Library/Application Support/Code/User" "$M/Movies"
printf 'Host *\n  UseKeychain yes\n  IdentityFile ~/.ssh/id_ed25519\n' > "$M/.ssh/config"
printf '[credential]\n\thelper = osxkeychain\n' > "$M/.gitconfig"
printf 'eval "$(/opt/homebrew/bin/brew shellenv)"\n' > "$M/.zshrc"
printf '{"editor.fontSize": 16}\n' > "$M/Library/Application Support/Code/User/settings.json"
printf 'frames\n' > "$M/Movies/clip.mov"
unix mac "$M" backup --out "$WORK/mbak" --yes
check "mac backup exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
printf 'brew git\ncask firefox\ncask raycast\n' > "$WORK/mbak/Configs/manifests/brew.txt"
P="$WORK/win4"
win "$P" restore -Dir "$WORK/mbak" -Yes -SkipVerify
check "restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "ssh config: UseKeychain disabled" has "$P/.ssh/config" '^# disabled by migration (not supported on Windows):.*UseKeychain'
check "gitconfig: osxkeychain → manager" has "$P/.gitconfig" 'helper = manager'
check ".zshrc kept in Extras" [ -f "$P/Documents/Mac Extras/Settings/Dotfiles/.zshrc" ]
check "VS Code settings in AppData" [ -f "$P/AppData/Roaming/Code/User/settings.json" ]
check "videos land in Videos/From Mac" [ -f "$P/Videos/From Mac/clip.mov" ]
check "install-apps.ps1 maps a cask" has "$WORK/mbak/install-apps.ps1" "ok 'Mozilla.Firefox'"
check "install-apps.ps1 maps Raycast to PowerToys" has "$WORK/mbak/install-apps.ps1" "ok 'Microsoft.PowerToys'"

echo; echo "Windows: verify, dry run, re-run"
cp -R "$WORK/wbak" "$WORK/wbak-v" 2>/dev/null || true
win "$W" backup -Out "$WORK/wbak2" -Yes
win "$WORK/win6" restore -Dir "$WORK/wbak2" -VerifyOnly
check "verify-only passes" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
printf 'x' >> "$WORK/wbak2/Media_Docs/Documents/report.txt" 2>/dev/null || printf 'x' >> "$(find "$WORK/wbak2/Configs" -type f | head -n 1)"
win "$WORK/win6" restore -Dir "$WORK/wbak2" -VerifyOnly
check "verify-only fails on a damaged file" [ "$RC" != 0 ]
win "$WORK/win7" restore -Dir "$WORK/lbak" -Yes -DryRun -SkipVerify
check "dry run exits 0" [ "$RC" = 0 ]
check "dry run writes nothing into the profile" [ -z "$(find "$WORK/win7" -type f)" ]
win "$WORK/win3" restore -Dir "$WORK/lbak" -Yes -SkipVerify
check "re-run exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "re-run adds no duplicate project" [ ! -e "$WORK/win3/Projects/tool (from Linux)" ]

echo; echo "Windows: desktop app mode (MIGRATE_UI=1)"
MIGRATE_UI=1 win "$W" backup -Out "$WORK/wuibak" -Yes -DryRun
check "scan lists items as events" grep -q "^@mma	item	ssh	Configs	SSH keys and config	[0-9]" <<<"$OUT" || printf '%s\n' "$OUT" | head -5
dot="$(awk -F'\t' '$2 == "item" && $3 == "dotfiles" { print $6 }' <<<"$OUT")"
check "dotfiles are sized by their own files" [ -n "$dot" ] && [ "$dot" -lt 1048576 ]
MIGRATE_UI=1 win "$W" backup -Out "$WORK/wuibak" -Yes
check "backup reports where it went" grep -q "^@mma	result	backup	.*wuibak" <<<"$OUT"
check "backup reports progress" grep -q "^@mma	progress	1	[0-9]" <<<"$OUT"
MIGRATE_UI=1 win "$W" backup -Out "$WORK/wuibak" -Yes
check "an old backup isn't replaced without -Replace" [ "$RC" != 0 ]
MIGRATE_UI=1 win "$W" backup -Out "$WORK/wuibak" -Yes -Replace
check "-Replace replaces it" [ "$RC" = 0 ]
MIGRATE_UI=1 win "$WORK/win8" restore -Dir "$WORK/lbak" -Yes -Copy -SkipVerify
check "restore from Linux exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT" | tail -5
check "restore reports the app list" grep -q "^@mma	result	apps	.*install-apps.ps1" <<<"$OUT"
check "restore reports what's left to do" grep -q "^@mma	next	" <<<"$OUT"
MIGRATE_UI=1 win "$WORK/win9" restore -Dir "$WORK/lbak" -Yes -Copy -SkipVerify -Only Configs
check "-Only Configs makes no app list" sh -c '! grep -q "result	apps" "$1"' _ /dev/stdin <<<"$OUT"

echo; echo "Windows: folders it can't open"
# Another program (or another user) can leave a folder this account isn't allowed to open.
# That must never crash a backup: a locked destination gets a plain reason and a way out,
# a locked source folder is skipped and named.
LK="$WORK/locked"
mkdir -p "$LK/migration_backup"; echo x > "$LK/migration_backup/stray"; chmod 000 "$LK/migration_backup"
if ls "$LK/migration_backup" >/dev/null 2>&1; then
  echo "  (running as root, which ignores permissions: skipped)"
else
  win "$W" backup -Out "$LK/migration_backup" -Yes
  check "a locked destination stops with exit 1" [ "$RC" = 1 ] || printf '%s\n' "$OUT" | tail -5
  check "it says why, and to choose another place" grep -q "won't let this account open .*migration_backup.*Choose another place with -Out, ideally a USB drive" <<<"$OUT" || printf '%s\n' "$OUT" | tail -5
  check "it doesn't crash" sh -c '! grep -q "Something went wrong" "$1"' _ /dev/stdin <<<"$OUT"
  MIGRATE_UI=1 win "$W" backup -Out "$LK/migration_backup" -Yes
  check "the app gets the reason as a die event" grep -q "^@mma.die.Windows won't let this account open" <<<"$OUT" || printf '%s\n' "$OUT" | tail -5

  W2="$WORK/winlocked"; cp -R "$W" "$W2"
  mkdir -p "$W2/Documents/private" "$W2/Pictures" "$W2/Projects/secret"
  echo s > "$W2/Documents/private/s.txt"; echo p > "$W2/Pictures/p.txt"
  chmod 000 "$W2/Documents/private" "$W2/Pictures" "$W2/Projects/secret"
  win "$W2" backup -Out "$WORK/wlbak" -Yes
  check "a backup with locked folders in it still exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT" | tail -8
  check "the rest of Documents came" [ -f "$WORK/wlbak/Media_Docs/Documents/report.txt" ]
  check "the locked folder in Documents is reported" grep -q "Documents: some files or folders couldn't be read" <<<"$OUT"
  check "a locked Pictures folder is skipped with a word" grep -q "Skipped Pictures: Windows won't let this account open" <<<"$OUT"
  check "a locked folder under Projects is skipped with a word" grep -q "Skipped .*secret while looking for projects" <<<"$OUT"
  check "the backup is still complete enough to verify" sh -c '[ -s "$1/MANIFEST.sha256" ]' _ "$WORK/wlbak"
  check "the same-drive warning shows" grep -q "same drive as your files" <<<"$OUT"
  chmod 700 "$W2/Documents/private" "$W2/Pictures" "$W2/Projects/secret"
fi
chmod 700 "$LK/migration_backup"

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" = 0 ]

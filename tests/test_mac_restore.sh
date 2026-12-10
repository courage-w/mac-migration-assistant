#!/usr/bin/env bash
# shellcheck disable=SC2086  # $SHA is a command plus its flags, split on purpose
#
#  End-to-end tests for mac_restore.sh. Builds a fake Windows backup, restores it
#  into a throwaway $HOME and checks where everything landed. Runs on macOS and
#  Linux (the script has a test mode off-Mac). Needs git.
#
#    bash tests/test_mac_restore.sh

set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/mac_restore.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mmr-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export NO_COLOR=1 GIT_CONFIG_NOSYSTEM=1
command -v timeout >/dev/null && TIMEOUT="timeout 120"

PASS=0; FAILED=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
flunk() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d="$1"; shift; if "$@"; then pass "$d"; else flunk "$d"; fi; }
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }   # GNU first: GNU stat -f means "filesystem"
if command -v shasum >/dev/null; then SHA="shasum -a 256"; else SHA="sha256sum"; fi

# make_backup DIR → a backup shaped like the Windows side writes it
make_backup() {
  local b="$1" g
  mkdir -p "$b/Configs/dotfiles" "$b/Configs/ssh" "$b/Projects/myapp" \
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

  # A repo as git for Windows leaves it: exec bit lost, filemode/autocrlf set.
  g="$b/Projects/myapp"
  git -C "$g" init -q
  printf '#!/bin/sh\necho hi\n' > "$g/run.sh"; chmod +x "$g/run.sh"
  git -C "$g" add run.sh
  git -C "$g" -c user.name=t -c user.email=t@t commit -qm init
  chmod -x "$g/run.sh"
  git -C "$g" config core.filemode false
  git -C "$g" config core.autocrlf true

  {
    printf 'dotfiles\tConfigs/dotfiles\tDotfiles\t%%USERPROFILE%%\n'
    printf 'ssh\tConfigs/ssh\tSSH keys\t%%USERPROFILE%%\\.ssh\n'
    printf 'projects\tProjects/myapp\tmyapp\tC:\\code\\myapp\n'
    printf 'media-documents\tMedia_Docs/Documents\tDocuments\tDocuments\n'
    printf 'something-new\tGame_Saves/SomeGame\tSomeGame\t%%APPDATA%%\n'
  } > "$b/restore-map.tsv"
  ( cd "$b" && find Configs Projects Media_Docs Game_Saves -type f ! -path '*/.git/*' -print0 |
      xargs -0 $SHA > MANIFEST.sha256 )
}

# run HOME-DIR args...  → runs the restore with an isolated home; output in $OUT, status in $RC
run() {
  local h="$1"; shift
  mkdir -p "$h"
  OUT="$(HOME="$h" TMPDIR="$WORK" ${TIMEOUT:-} bash "$SCRIPT" "$@" </dev/null 2>&1)"; RC=$?
}

echo "mac_restore.sh tests"

# ── syntax and lint
check "bash -n" bash -n "$SCRIPT"
if command -v shellcheck >/dev/null; then
  check "shellcheck" shellcheck -x "$SCRIPT"
fi

# ── verify-only on a clean backup
B="$WORK/clean"; make_backup "$B"
run "$WORK/h0" --dir "$B" --verify-only
check "verify-only passes on a good backup" [ "$RC" = 0 ]
check "verify-only reports all files match" grep -q "files match" <<<"$OUT"

# ── a damaged file stops the restore (default answer is no)
B="$WORK/damaged"; make_backup "$B"
printf 'tampered\n' >> "$B/Media_Docs/Documents/Taxes/2025.txt"
run "$WORK/h1" --dir "$B" --yes
check "damaged backup exits non-zero" [ "$RC" != 0 ]
check "damaged file is named" grep -q "2025.txt" <<<"$OUT"
check "nothing restored from a damaged backup" [ ! -e "$WORK/h1/.gitconfig" ]

# ── dry run changes nothing
B="$WORK/dry"; make_backup "$B"
before="$(cd "$B" && find . | sort | $SHA)"
run "$WORK/h2" --dir "$B" --yes --dry-run
after="$(cd "$B" && find . | sort | $SHA)"
check "dry run exits 0" [ "$RC" = 0 ]
check "dry run leaves home empty" [ -z "$(ls -A "$WORK/h2")" ]
check "dry run leaves backup untouched" [ "$before" = "$after" ]

# ── full restore, copy mode
B="$WORK/copy"; make_backup "$B"
H="$WORK/h3"; mkdir -p "$H"
printf 'machine other.com login mac password mac\n' > "$H/.netrc"; chmod 644 "$H/.netrc"
run "$H" --dir "$B" --yes --copy --projects-dir "$H/Projects"
check "copy restore exits 0" [ "$RC" = 0 ] || printf '%s\n' "$OUT"
check "gitconfig: credential helper → osxkeychain" grep -q 'helper = osxkeychain' "$H/.gitconfig"
check "gitconfig: autocrlf true → input" grep -q 'autocrlf = input' "$H/.gitconfig"
check "gitconfig: Windows editor path commented out" grep -q '^# disabled by migration.*editor' "$H/.gitconfig"
check "gitconfig: CRLF stripped" sh -c "! grep -q \"\$(printf '\\r')\" '$H/.gitconfig'"
check "ssh config: IdentityFile rewritten" grep -q 'IdentityFile ~/.ssh/id_ed25519$' "$H/.ssh/config"
check "ssh: ~/.ssh is 700" [ "$(mode_of "$H/.ssh")" = 700 ]
check "ssh: private key is 600" [ "$(mode_of "$H/.ssh/id_ed25519")" = 600 ]
check "ssh: public key is 644" [ "$(mode_of "$H/.ssh/id_ed25519.pub")" = 644 ]
check "ssh: keychain hint given" grep -q 'ssh-add --apple-use-keychain ~/.ssh/id_ed25519' <<<"$OUT"
check "existing .netrc kept" grep -q other.com "$H/.netrc"
check "Windows .netrc saved beside it" [ -f "$H/.netrc (from Windows)" ]
check "conflicting .netrc copy is 600" [ "$(mode_of "$H/.netrc (from Windows)")" = 600 ]
check "project restored" [ -f "$H/Projects/myapp/run.sh" ]
check "project: exec bit restored from git index" [ -x "$H/Projects/myapp/run.sh" ]
check "project: core.filemode=false removed" sh -c "! git -C '$H/Projects/myapp' config --local core.filemode"
check "project: autocrlf → input" [ "$(git -C "$H/Projects/myapp" config --local core.autocrlf)" = input ]
check "documents land in ~/Documents/From Windows PC" [ -f "$H/Documents/From Windows PC/Taxes/2025.txt" ]
check "unknown item lands in Extras" [ -f "$H/Documents/Windows PC Extras/Game saves/SomeGame/save.dat" ]
check "copy mode keeps the backup verifiable" sh -c "cd '$B' && $SHA -c MANIFEST.sha256 >/dev/null"

# ── re-running is idempotent
run "$H" --dir "$B" --yes --copy --projects-dir "$H/Projects"
check "second run exits 0" [ "$RC" = 0 ]
check "second run adds no duplicate project" [ ! -e "$H/Projects/myapp (from Windows)" ]
check "second run adds no second .netrc copy" [ ! -e "$H/.netrc (from Windows 2)" ]

# ── --only restores just that
B="$WORK/only"; make_backup "$B"
H="$WORK/h4"
run "$H" --dir "$B" --yes --copy --only ssh
check "--only ssh exits 0" [ "$RC" = 0 ]
check "--only ssh restores keys" [ -f "$H/.ssh/id_ed25519" ]
check "--only ssh skips dotfiles" [ ! -e "$H/.gitconfig" ]
check "--only ssh skips documents" [ ! -e "$H/Documents/From Windows PC" ]

# ── move mode empties the backup
B="$WORK/move"; make_backup "$B"
H="$WORK/h5"
run "$H" --dir "$B" --yes --projects-dir "$H/Projects"
check "move restore exits 0" [ "$RC" = 0 ]
check "move: documents moved into place" [ -f "$H/Documents/From Windows PC/Taxes/2025.txt" ]
check "move: source gone from backup" [ ! -e "$B/Media_Docs/Documents/Taxes/2025.txt" ]
check "move: restore log written into the backup" [ -s "$B/restore.log" ]

# ── bad input
run "$WORK/h6" --bogus
check "unknown flag exits 2" [ "$RC" = 2 ]
run "$WORK/h6" --dir "$WORK"
check "folder without restore-map.tsv is refused" [ "$RC" != 0 ]
run "$WORK/h6" --pull
check "--pull without a value is refused" [ "$RC" = 2 ]

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" = 0 ]

<#
  migrate.ps1  -  Migration Assistant for Windows

  Backs up this PC, or restores a backup made on Windows, macOS or Linux,
  putting each thing where Windows expects it: SSH keys in %USERPROFILE%\.ssh,
  editor settings in %APPDATA%, projects in %USERPROFILE%\Projects, Firefox
  profiles registered with Firefox, apps as a winget install list.
  The macOS/Linux half is migrate.sh; both read and write the same backup format.

  Double-click Migrate.cmd, or:
    powershell -ExecutionPolicy Bypass -File migrate.ps1 backup [-Out PATH]
    powershell -ExecutionPolicy Bypass -File migrate.ps1 restore [-Dir PATH | -Pull USER@HOST -Remote PATH]

  Nothing on this PC is ever overwritten. If a file already exists and is
  different, the incoming copy lands next to it as "name (from Mac).ext".

  Runs on the Windows PowerShell 5.1 built into Windows 10 and 11, and on
  PowerShell 7. Kept to plain ASCII: 5.1 misreads UTF-8 scripts without a BOM.
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)][ValidateSet('backup', 'restore', '')][string]$Command = '',
  [string]$Out, [string]$Projects,
  [string]$Dir, [string]$Pull, [string]$Remote, [string]$Into, [string]$ProjectsDir,
  [string]$Only,
  [switch]$Copy, [switch]$Move, [switch]$SkipVerify, [switch]$VerifyOnly,
  [switch]$DryRun, [switch]$Yes, [switch]$Replace, [switch]$Version, [switch]$Help
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$AppVersion = '2.1.2'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
# Started as \\?\C:\...: Windows PowerShell's Join-Path can't take a drive from that form.
if ("$ScriptDir".StartsWith('\\?\UNC\')) { $ScriptDir = '\\' + $ScriptDir.Substring(8) }
elseif ("$ScriptDir".StartsWith('\\?\')) { $ScriptDir = $ScriptDir.Substring(4) }

function Show-Usage {
  @'
migrate.ps1: move your files and settings between Windows, macOS and Linux

  migrate.ps1 backup  [options]   Back up this PC
  migrate.ps1 restore [options]   Restore a backup onto this PC

Backup
  -Out PATH            Where to write the backup (default: %USERPROFILE%\migration_backup)
  -Projects PATHS      Extra folders to search for git projects, comma separated
  -Replace             Replace an older backup already at -Out

Restore
  -Dir PATH            Restore this backup folder (default: the folder this script is in)
  -Pull USER@HOST      Download the backup from the old computer over SSH first
  -Remote PATH         Backup folder on the old computer, e.g. /Users/you/migration_backup
  -Into PATH           Where to download it (default: your user folder)
  -ProjectsDir PATH    Where code projects go (default: %USERPROFILE%\Projects)
  -Copy                Copy out of the backup instead of moving (needs twice the space)
  -Move                Move even from another drive
  -SkipVerify          Don't check checksums
  -VerifyOnly          Check checksums, then stop

Both
  -Only LIST           Only these, comma separated. Categories: Projects, Configs,
                       Browser_Profiles, Media_Docs, Game_Saves. Or item types:
                       ssh, gnupg, dotfiles, cloud-cli, vscode, firefox, chromium, apps ...
  -DryRun              Show what would happen; change nothing
  -Yes                 Accept the default answer to every question
  -Version, -Help
'@
}

if ($Help) { Show-Usage; exit 0 }
if ($Version) { "migrate.ps1 $AppVersion"; exit 0 }
if (-not $Command -and ($Pull -or $Dir -or $VerifyOnly)) { $Command = 'restore' }

# MIGRATE_OS lets the tests run the Windows logic under PowerShell 7 on Linux.
$OnWindows = ($env:OS -eq 'Windows_NT')
$TestMode = [bool]$env:MIGRATE_OS
if (-not $OnWindows -and -not $TestMode) {
  Write-Host 'migrate.ps1 is for Windows. On macOS and Linux, run: bash migrate.sh'
  exit 1
}

# --------------------------------------------------------------- output

try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$Glyph = @{ ok = [string][char]0x2713; fail = [string][char]0x2717; step = [string][char]0x25B8; arrow = [string][char]0x2192 }
$script:Log = Join-Path ([IO.Path]::GetTempPath()) "migrate.$PID.log"
$script:Next = New-Object System.Collections.Generic.List[string]
$script:AppFile = ''
$script:Warnings = 0; $script:Failures = 0; $script:Conflicts = 0; $script:Files = 0; $script:Same = 0; $script:Repos = 0
$script:LastConflict = $null
$script:Partial = $false   # set when a copy had to leave out files or folders it couldn't read

function Write-Log([string]$m) { try { [IO.File]::AppendAllText($script:Log, (Get-Date -Format 'HH:mm:ss') + " $m`n") } catch { } }
# MIGRATE_UI=1: the desktop app is reading. Every message becomes one line
# "@mma<TAB>kind<TAB>field..." on stdout, in UTF-8 and in order.
$UI = ($env:MIGRATE_UI -eq '1')
if ($UI) { try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { } }
function Ev { [Console]::Out.WriteLine('@mma' + "`t" + (($args | ForEach-Object { ([string]$_) -replace "[`t`r`n]", ' ' }) -join "`t")); [Console]::Out.Flush() }
function Step([string]$m) { if ($UI) { Ev step $m } else { Write-Host ''; Write-Host "$($Glyph.step) $m" -ForegroundColor Yellow }; Write-Log "== $m" }
function Ok([string]$m)   { if ($UI) { Ev ok $m } else { Write-Host "  $($Glyph.ok) " -ForegroundColor Green -NoNewline; Write-Host $m }; Write-Log "ok   $m" }
function Info([string]$m) { if ($UI) { Ev info $m } else { Write-Host "  $m" -ForegroundColor DarkGray }; Write-Log "info $m" }
function Warn([string]$m) { if ($UI) { Ev warn $m } else { Write-Host '  ! ' -ForegroundColor Yellow -NoNewline; Write-Host $m }; Write-Log "warn $m"; $script:Warnings++ }
function Fail([string]$m) { if ($UI) { Ev fail $m } else { Write-Host "  $($Glyph.fail) " -ForegroundColor Red -NoNewline; Write-Host $m }; Write-Log "FAIL $m"; $script:Failures++ }
function Die([string]$m)  { if ($UI) { Ev die $m } else { Write-Host ''; Write-Host "$($Glyph.fail) $m" -ForegroundColor Red }; Write-Log "DIE  $m"; exit 1 }
function Later([string]$m) { if (-not $script:Next.Contains($m)) { $script:Next.Add($m) } }

function Format-Size([double]$bytes) {
  $u = 'B', 'KB', 'MB', 'GB', 'TB'; $i = 0
  while ($bytes -ge 1024 -and $i -lt 4) { $bytes /= 1024; $i++ }
  if ($bytes -ge 100 -or $i -eq 0) { '{0:N0} {1}' -f $bytes, $u[$i] } else { '{0:N1} {1}' -f $bytes, $u[$i] }
}
function Format-Plural([int]$n, [string]$one, [string]$many) { if (-not $many) { $many = "${one}s" }; if ($n -eq 1) { "1 $one" } else { "$n $many" } }

function Test-Interactive {
  if ($Yes) { return $false }
  try { return -not [Console]::IsInputRedirected } catch { return $true }
}
function Ask([string]$q, [bool]$default = $true) {
  if (-not (Test-Interactive)) { return $default }
  $hint = if ($default) { '[Y/n]' } else { '[y/N]' }
  $a = Read-Host "  ? $q $hint"
  if ([string]::IsNullOrWhiteSpace($a)) { return $default }
  return $a.Trim().ToLower().StartsWith('y')
}

# ------------------------------------------------------- paths and files

$HomeDir = $env:USERPROFILE
if (-not $HomeDir) { $HomeDir = $HOME }
$AppData = $env:APPDATA
$LocalAppData = $env:LOCALAPPDATA

function J { $p = $args[0]; for ($i = 1; $i -lt $args.Count; $i++) { $p = Join-Path $p $args[$i] }; $p }

function Get-KnownFolder([string]$name) {
  # The tests can't redirect Windows known folders; real runs follow OneDrive redirection.
  if ($TestMode -or -not $OnWindows) { return (J $HomeDir $name) }
  switch ($name) {
    'Desktop'   { return [Environment]::GetFolderPath('Desktop') }
    'Documents' { return [Environment]::GetFolderPath('MyDocuments') }
    'Pictures'  { return [Environment]::GetFolderPath('MyPictures') }
    'Music'     { return [Environment]::GetFolderPath('MyMusic') }
    'Videos'    { return [Environment]::GetFolderPath('MyVideos') }
    'Downloads' {
      try {
        $v = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($v) { return [Environment]::ExpandEnvironmentVariables($v) }
      } catch { }
      return (J $HomeDir 'Downloads')
    }
  }
}

# Long paths: the \\?\ prefix lifts the 260-character limit for .NET file calls.
function LongPath([string]$p) {
  if ($OnWindows -and $p -match '^[A-Za-z]:\\' -and -not $p.StartsWith('\\?\')) { return '\\?\' + $p }
  return $p
}
function Get-FullPath([string]$p) { return [IO.Path]::GetFullPath($p) }
function Test-Dir([string]$p) { return [IO.Directory]::Exists((LongPath $p)) }
function Test-File([string]$p) { return [IO.File]::Exists((LongPath $p)) }
function Test-Any([string]$p) { return (Test-Dir $p) -or (Test-File $p) }
function New-Dir([string]$p) { [void][IO.Directory]::CreateDirectory((LongPath $p)) }
# A folder Windows won't let this account open (another program or another user made it
# with its own permissions, or it's a protected system folder) must never stop a run.
function Test-Readable([string]$p) {
  try { [void]([IO.Directory]::EnumerateFileSystemEntries((LongPath $p)) | Select-Object -First 1); return $true }
  catch { Write-Log "can't open ${p}: $($_.Exception.Message)"; return $false }
}
# One it can't open counts as not empty, so nothing treats it as safe to use or delete.
function Test-DirEmpty([string]$p) {
  try { return -not ([IO.Directory]::EnumerateFileSystemEntries((LongPath $p)) | Select-Object -First 1) }
  catch { Write-Log "can't open ${p}: $($_.Exception.Message)"; return $false }
}
# Full paths of every file under ROOT, not following junctions or links. Folders it can't
# open are left out, logged and flagged in $script:Partial instead of stopping the copy.
function Get-FilesSafe([string]$root) {
  $stack = New-Object System.Collections.Generic.Stack[string]
  $stack.Push($root)
  while ($stack.Count) {
    $d = $stack.Pop()
    try { $files = [IO.Directory]::GetFiles($d); $dirs = [IO.Directory]::GetDirectories($d) }
    catch { $script:Partial = $true; Write-Log "skipped ${d}: $($_.Exception.Message)"; continue }
    foreach ($f in $files) { $f }
    foreach ($s in $dirs) {
      $attr = [IO.FileAttributes]::Normal
      try { $attr = [IO.File]::GetAttributes($s) } catch { }
      if (-not ($attr -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($s) }
    }
  }
}
function Get-Files([string]$dir) {
  # Relative paths of every file under DIR.
  $root = (LongPath $dir).TrimEnd('\', '/')
  foreach ($f in [IO.Directory]::EnumerateFiles($root, '*', [IO.SearchOption]::AllDirectories)) { $f.Substring($root.Length + 1) }
}
function Get-SizeBytes([string]$p) {
  if (Test-File $p) { return (New-Object IO.FileInfo (LongPath $p)).Length }
  if (-not (Test-Dir $p)) { return 0 }
  $t = [long]0
  try { foreach ($f in [IO.Directory]::EnumerateFiles((LongPath $p), '*', [IO.SearchOption]::AllDirectories)) { $t += (New-Object IO.FileInfo $f).Length } } catch { }
  return $t
}
# Size of one scanned item. Dotfiles live in the user folder itself, so count only the files that go.
function Get-ItemBytes($it) {
  if ($it.Hint -ne 'dotfiles') { return (Get-SizeBytes $it.Src) }
  $sum = [long]0
  foreach ($f in $DotfileNames) { $p = J $it.Src $f; if (Test-File $p) { $sum += (New-Object IO.FileInfo (LongPath $p)).Length } }
  return $sum
}

$Utf8 = New-Object Text.UTF8Encoding $false
function Read-Text([string]$p) { return [IO.File]::ReadAllText((LongPath $p)) }
function Write-Text([string]$p, [string]$text) { [IO.File]::WriteAllText((LongPath $p), $text, $Utf8) }
function Test-Text([string]$p) {
  $fs = [IO.File]::OpenRead((LongPath $p))
  try { $buf = New-Object byte[] 8000; $n = $fs.Read($buf, 0, $buf.Length) } finally { $fs.Close() }
  if ($n -eq 0) { return $false }
  for ($i = 0; $i -lt $n; $i++) { if ($buf[$i] -eq 0) { return $false } }
  return $true
}
# Edit-Text FILE { param($t) ...; $t }: rewrite a text file in place (not in a dry run).
function Edit-Text([string]$p, [scriptblock]$fix) {
  if ($DryRun -or -not (Test-File $p) -or -not (Test-Text $p)) { return }
  $t = Read-Text $p
  $n = & $fix $t
  if ($n -ne $t) { Write-Text $p $n }
}

function Get-Sha256([string]$p) {
  $sha = [Security.Cryptography.SHA256]::Create()
  $fs = [IO.File]::OpenRead((LongPath $p))
  try { return (-join ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') })) } finally { $fs.Close(); $sha.Dispose() }
}
function Test-SameFile([string]$a, [string]$b) {
  if ((New-Object IO.FileInfo (LongPath $a)).Length -ne (New-Object IO.FileInfo (LongPath $b)).Length) { return $false }
  return (Get-Sha256 $a) -eq (Get-Sha256 $b)
}

# Restrict a file or folder to the current user. Windows OpenSSH refuses keys anyone else can read.
function Lock-Path([string]$p, [switch]$Tree) {
  if ($DryRun) { return }
  if ($OnWindows -and (Get-Command icacls.exe -ErrorAction SilentlyContinue)) {
    # Grant by SID, not by name: a renamed account, or a name that matches another
    # account, can resolve to someone else and lock this user out of their own backup.
    $who = "${env:USERNAME}"
    try { $who = '*' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { }
    $grant = if ($Tree) { "${who}:(OI)(CI)F" } else { "${who}:F" }
    & icacls.exe $p /inheritance:r /grant:r $grant /Q 2>&1 | Out-Null
  } elseif (-not $OnWindows) {
    if ($Tree) { & chmod -R go-rwx $p 2>$null } else { & chmod 600 $p 2>$null }
  }
}

function Find-Tool([string]$name, [string[]]$extra) {
  $c = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  foreach ($e in $extra) { if ($e -and (Test-File $e)) { return $e } }
  return $null
}

# ========================================================================
#                                  BACKUP
# ========================================================================

$ExclProject = 'node_modules', '.venv', 'venv', '__pycache__', '.pytest_cache', '.mypy_cache', '.tox', 'target', '.gradle', '.next', '.nuxt', '.terraform', 'obj', '.vs', 'Pods'
$ExclMozilla = 'cache2', 'startupCache', 'crashes', 'minidumps', 'datareporting', 'saved-telemetry-pings', 'Crash Reports', 'Pending Pings'
$ExclEditor = 'workspaceStorage', 'History', 'globalStorage'
$DotfileNames = '.gitconfig', '.gitignore_global', '.gitmessage', '.bashrc', '.bash_profile', '.bash_aliases', '.profile', '.zshrc', '.inputrc', '.vimrc', '_vimrc', '.editorconfig', '.npmrc', '.yarnrc', '.netrc', '_netrc', '.git-credentials', '.pypirc', '.wgetrc', '.curlrc', '.condarc', '.wslconfig', '.minttyrc'

# Copy-Tree SRC DST [dirs to skip] [files to skip]: robocopy on Windows (long paths,
# retries, skips junctions), a plain recursive copy elsewhere.
function Copy-Tree([string]$src, [string]$dst, [string[]]$xd = @(), [string[]]$xf = @()) {
  New-Dir $dst
  if ($OnWindows -and (Get-Command robocopy.exe -ErrorAction SilentlyContinue)) {
    $a = @($src, $dst, '/E', '/COPY:DAT', '/DCOPY:DAT', '/R:1', '/W:1', '/XJ', '/MT:8', '/NFL', '/NDL', '/NP', '/NJH', '/NJS')
    if ($xd.Count) { $a += '/XD'; $a += $xd }
    if ($xf.Count) { $a += '/XF'; $a += $xf }
    & robocopy.exe @a 2>&1 | ForEach-Object { Write-Log "robocopy: $_" }
    # robocopy: 0-7 mean success, 8-15 that some files couldn't be copied (the log names
    # them), 16 and up that nothing could be done.
    if ($LASTEXITCODE -ge 16) { return $false }
    if ($LASTEXITCODE -ge 8) { $script:Partial = $true }
    return $true
  }
  try {
    $root = (Get-FullPath $src).TrimEnd('\', '/')
    foreach ($f in (Get-FilesSafe $root)) {
      $rel = $f.Substring($root.Length + 1)
      $parts = $rel -split '[\\/]'
      $skip = $false
      for ($i = 0; $i -lt $parts.Count - 1; $i++) { foreach ($x in $xd) { if ($parts[$i] -like $x) { $skip = $true } } }
      foreach ($x in $xf) { if ($parts[-1] -like $x) { $skip = $true } }
      if ($skip) { continue }
      $t = J $dst $rel
      try { New-Dir (Split-Path -Parent $t); [IO.File]::Copy($f, $t, $true) }
      catch { $script:Partial = $true; Write-Log "skipped ${f}: $($_.Exception.Message)" }
    }
    return $true
  } catch { Write-Log "copy failed: $_"; return $false }
}

function Get-Attr([string]$p) { try { return [IO.File]::GetAttributes((LongPath $p)) } catch { return [IO.FileAttributes]::Normal } }

function Find-Items {
  $items = New-Object System.Collections.Generic.List[object]
  function Add([string]$hint, [string]$rel, [string]$label, [string]$src) {
    if ((Test-Dir $src) -and -not (Test-Readable $src)) { Warn "Skipped ${label}: Windows won't let this account open $src"; return }
    $items.Add([pscustomobject]@{ Hint = $hint; Rel = $rel; Label = $label; Src = $src })
  }
  foreach ($f in $DotfileNames) { if (Test-File (J $HomeDir $f)) { Add 'dotfiles' 'Configs/dotfiles' 'Dotfiles' $HomeDir; break } }
  if (Test-Dir (J $HomeDir '.ssh')) { Add 'ssh' 'Configs/ssh' 'SSH keys and config' (J $HomeDir '.ssh') }
  if ($AppData -and (Test-Dir (J $AppData 'gnupg'))) { Add 'gnupg' 'Configs/gnupg' 'GnuPG keyring' (J $AppData 'gnupg') }
  foreach ($d in 'aws', 'kube', 'azure', 'docker') {
    if (Test-Dir (J $HomeDir ".$d")) { Add 'cloud-cli' "Configs/cloud/$d" "$d CLI settings" (J $HomeDir ".$d") }
  }
  if ($AppData -and (Test-Dir (J $AppData 'GitHub CLI'))) { Add 'cloud-cli' 'Configs/cloud/gh' 'GitHub CLI settings' (J $AppData 'GitHub CLI') }
  if ($LocalAppData -and (Test-Dir (J $LocalAppData 'nvim'))) { Add 'xdg-config' 'Configs/xdg/nvim' 'nvim config' (J $LocalAppData 'nvim') }
  foreach ($n in 'alacritty', 'helix') { if ($AppData -and (Test-Dir (J $AppData $n))) { Add 'xdg-config' "Configs/xdg/$n" "$n config" (J $AppData $n) } }
  foreach ($n in 'starship.toml', 'wezterm', 'lazygit') { if (Test-Any (J $HomeDir '.config' $n)) { Add 'xdg-config' "Configs/xdg/$n" "$n config" (J $HomeDir '.config' $n) } }
  if ($AppData) {
    foreach ($e in @(@('vscode', 'Code', 'VS Code'), @('vscode-insiders', 'Code - Insiders', 'VS Code Insiders'), @('cursor', 'Cursor', 'Cursor'), @('vscodium', 'VSCodium', 'VSCodium'))) {
      $p = J $AppData $e[1] 'User'
      if (Test-Dir $p) { Add $e[0] "Configs/editors/$($e[0])" "$($e[2]) settings" $p }
    }
    $p = J $AppData 'Sublime Text' 'Packages' 'User'
    if (Test-Dir $p) { Add 'sublime' 'Configs/editors/sublime' 'Sublime Text settings' $p }
  }
  if ($LocalAppData) {
    $p = J $LocalAppData 'Microsoft' 'Windows' 'Fonts'
    if ((Test-Dir $p) -and -not (Test-DirEmpty $p)) { Add 'fonts' 'Configs/fonts' 'Fonts you installed' $p }
  }
  if ($AppData) {
    foreach ($e in @(@('firefox', 'Mozilla\Firefox', 'Firefox'), @('zen', 'zen', 'Zen'), @('thunderbird', 'Thunderbird', 'Thunderbird'))) {
      $p = J $AppData $e[1]
      if (Test-File (J $p 'profiles.ini')) { Add $e[0] "Browser_Profiles/$($e[2])" $e[2] $p }
    }
  }
  if ($LocalAppData) {
    foreach ($e in @(@('Chrome', 'Google\Chrome\User Data'), @('Edge', 'Microsoft\Edge\User Data'), @('Brave', 'BraveSoftware\Brave-Browser\User Data'), @('Vivaldi', 'Vivaldi\User Data'), @('Chromium', 'Chromium\User Data'))) {
      $p = J $LocalAppData $e[1]
      if (Test-File (J $p 'Local State')) { Add 'chromium' "Browser_Profiles/$($e[0])" $e[0] $p }
    }
  }
  if ($AppData) {
    if (Test-Dir (J $AppData '.minecraft' 'saves')) { Add 'minecraft-java' 'Game_Saves/Minecraft' 'Minecraft worlds and settings' (J $AppData '.minecraft') }
    if (Test-Dir (J $AppData 'PrismLauncher' 'instances')) { Add 'prism' 'Game_Saves/PrismLauncher' 'Prism Launcher instances' (J $AppData 'PrismLauncher') }
    if (Test-Dir (J $AppData 'Ryujinx' 'bis' 'user' 'save')) { Add 'ryujinx' 'Game_Saves/Ryujinx' 'Ryujinx saves' (J $AppData 'Ryujinx' 'bis' 'user' 'save') }
  }
  $p = J (Get-KnownFolder 'Documents') 'Dolphin Emulator'
  if (Test-Dir $p) { Add 'dolphin' 'Game_Saves/Dolphin' 'Dolphin saves' $p }
  $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
  if ($pf86 -and (Test-Dir (J $pf86 'Steam' 'userdata'))) { Add 'steam-userdata' 'Game_Saves/Steam' 'Steam userdata' (J $pf86 'Steam' 'userdata') }

  foreach ($n in 'Desktop', 'Documents', 'Pictures', 'Music', 'Videos', 'Downloads') {
    $p = Get-KnownFolder $n
    if ((Test-Dir $p) -and -not (Test-DirEmpty $p)) { Add "media-$($n.ToLower())" "Media_Docs/$n" $n $p }
  }

  # Git projects: folders holding .git under the usual places, up to 4 levels deep.
  $roots = @('Projects', 'source\repos', 'code', 'dev', 'src', 'repos', 'git', 'workspace') | ForEach-Object { J $HomeDir $_ }
  $roots += J (Get-KnownFolder 'Documents') 'GitHub'
  if ($Projects) { $roots += ($Projects -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
  $seen = @{}; $found = New-Object System.Collections.Generic.List[string]
  foreach ($r in $roots) {
    if (-not (Test-Dir $r)) { continue }
    $r = (Get-FullPath $r).TrimEnd('\', '/')
    if ($seen.ContainsKey($r.ToLower())) { continue }
    $seen[$r.ToLower()] = 1
    $queue = New-Object System.Collections.Generic.Queue[object]
    $queue.Enqueue(@($r, 0))
    while ($queue.Count) {
      $cur = $queue.Dequeue()
      try { $subs = [IO.Directory]::GetDirectories($cur[0]) }
      catch { Warn "Skipped $($cur[0]) while looking for projects: Windows won't let this account open it"; continue }
      foreach ($d in $subs) {
        $name = Split-Path -Leaf $d
        if ($name -eq '.git') { continue }
        if (Test-Any (J $d '.git')) {
          # A repo inside another repo travels with its parent.
          if (-not ($found | Where-Object { $d.StartsWith($_ + [IO.Path]::DirectorySeparatorChar) })) {
            $found.Add($d)
            $rel = $d.Substring($r.Length + 1).Replace('\', '/')
            if (-not ($items | Where-Object { $_.Rel -eq "Projects/$rel" })) { Add 'projects' "Projects/$rel" (Split-Path -Leaf $d) $d }
          }
        } elseif ($cur[1] -lt 3 -and $ExclProject -notcontains $name -and -not ((Get-Attr $d) -band [IO.FileAttributes]::ReparsePoint)) {
          $queue.Enqueue(@($d, $cur[1] + 1))
        }
      }
    }
  }
  return $items
}

function Backup-Item($it, [string]$out) {
  $dst = J $out ($it.Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
  switch -Regex ($it.Hint) {
    '^dotfiles$' {
      New-Dir $dst
      foreach ($f in $DotfileNames) { $p = J $HomeDir $f; if (Test-File $p) { [IO.File]::Copy((LongPath $p), (LongPath (J $dst $f)), $true) } }
      return $true
    }
    '^ssh$'        { return (Copy-Tree $it.Src $dst @() @('agent.*', '*.sock')) }
    '^gnupg$'      { return (Copy-Tree $it.Src $dst @() @('S.*', '*.lock', 'random_seed')) }
    '^cloud-cli$'  { return (Copy-Tree $it.Src $dst @('cache', 'http-cache', 'logs', 'commands', 'telemetry', 'buildx') @()) }
    '^xdg-config$' { if (Test-File $it.Src) { New-Dir (Split-Path -Parent $dst); [IO.File]::Copy((LongPath $it.Src), (LongPath $dst), $true); return $true }; return (Copy-Tree $it.Src $dst) }
    '^(vscode|vscode-insiders|cursor|vscodium|sublime)$' { return (Copy-Tree $it.Src $dst $ExclEditor @()) }
    '^(firefox|zen|thunderbird)$' { return (Copy-Tree $it.Src $dst $ExclMozilla @('parent.lock', 'lock', '.parentlock')) }
    '^chromium$' {
      # Only what moves between computers: bookmarks per profile, and profile names.
      # Passwords and cookies are encrypted to this PC (DPAPI).
      New-Dir $dst
      [IO.File]::Copy((LongPath (J $it.Src 'Local State')), (LongPath (J $dst 'Local State')), $true)
      foreach ($d in [IO.Directory]::GetDirectories((LongPath $it.Src))) {
        $b = J $d 'Bookmarks'
        if ([IO.File]::Exists($b)) { $t = J $dst (Split-Path -Leaf $d); New-Dir $t; [IO.File]::Copy($b, (LongPath (J $t 'Bookmarks')), $true) }
      }
      return $true
    }
    '^minecraft-java$' { return (Copy-Tree $it.Src $dst @('versions', 'libraries', 'assets', 'runtime', 'logs', 'crash-reports', 'webcache*') @('*.jar', '*.exe', '*.dll')) }
    '^prism$'      { return (Copy-Tree $it.Src $dst @('libraries', 'assets', 'meta', 'cache', 'logs', 'java') @()) }
    '^projects$'   { return (Copy-Tree $it.Src $dst $ExclProject @()) }
    default        { return (Copy-Tree $it.Src $dst @() @('desktop.ini', 'Thumbs.db')) }
  }
}

function Backup-Manifests([string]$out) {
  $m = J $out 'Configs' 'manifests'
  New-Dir $m
  $winget = Find-Tool 'winget.exe' @()
  if ($winget) {
    Info 'Listing installed apps (winget)...'
    & $winget export -o (J $m 'winget.json') --accept-source-agreements 2>&1 | ForEach-Object { Write-Log "winget: $_" }
  }
  $codeDirs = @(@('code', 'vscode', "$LocalAppData\Programs\Microsoft VS Code\bin\code.cmd"),
                @('code-insiders', 'code-insiders', "$LocalAppData\Programs\Microsoft VS Code Insiders\bin\code-insiders.cmd"),
                @('cursor', 'cursor', "$LocalAppData\Programs\cursor\resources\app\bin\cursor.cmd"),
                @('codium', 'vscodium', "$LocalAppData\Programs\VSCodium\bin\codium.cmd"))
  foreach ($c in $codeDirs) {
    $bin = Find-Tool $c[0] @($c[2])
    if ($bin) {
      $list = & $bin --list-extensions --show-versions 2>$null
      if ($list) { Write-Text (J $m "$($c[1])-extensions.txt") (($list -join "`n") + "`n") }
    }
  }
}

function Write-Manifest([string]$out) {
  $sb = New-Object Text.StringBuilder
  foreach ($c in 'Configs', 'Projects', 'Browser_Profiles', 'Media_Docs', 'Game_Saves') {
    $d = J $out $c
    if (-not (Test-Dir $d)) { continue }
    foreach ($rel in (Get-Files $d)) {
      $full = J $d $rel
      [void]$sb.Append((Get-Sha256 $full)).Append('  ').Append($c).Append('/').Append($rel.Replace('\', '/')).Append("`n")
    }
  }
  Write-Text (J $out 'MANIFEST.sha256') $sb.ToString()
}

# ------------------------------------------------------- where it goes

function Test-SameDrive([string]$o) {
  try { return [IO.Path]::GetPathRoot((Get-FullPath $o)) -ieq [IO.Path]::GetPathRoot((Get-FullPath $HomeDir)) } catch { return $false }
}
# Ask for another place. A drive letter alone, or a folder that isn't a backup, gets a
# migration_backup folder inside it, as the desktop app does.
function Read-Out {
  $a = Read-Host '  ? Where should the backup go instead? For a USB drive type its letter, like E:  (Enter to stop)'
  if ([string]::IsNullOrWhiteSpace($a)) { Die 'Stopped. Nothing was backed up.' }
  $a = $a.Trim().Trim('"')
  if ($a -match '^[A-Za-z]:$') { $a += '\' }
  $a = Get-FullPath $a
  if ((Split-Path -Leaf $a) -ine 'migration_backup' -and -not (Test-File (J $a 'restore-map.tsv'))) { $a = J $a 'migration_backup' }
  return $a
}
# Why OUT can't take the backup, or nothing if it can. Agreeing to replace an old backup
# there deletes it, last, once OUT is known to be writable.
function Get-OutProblem([string]$o) {
  $old = $false
  if (Test-Dir $o) {
    if (-not (Test-Readable $o)) { return "Windows won't let this account open $o. Another program, or another user on this PC, may have made it with its own permissions." }
    if (-not (Test-DirEmpty $o)) {
      if (-not (Test-File (J $o 'restore-map.tsv'))) { return "$o already has other files in it, and it isn't a backup." }
      if (-not $Replace -and -not (Ask "Replace the old backup in $o?" $false)) { return "There's already a backup in $o (add -Replace to replace it)." }
      $old = $true
    }
  }
  $probe = J $o ".mma-write-test-$PID"
  try { New-Dir $o; Write-Text $probe 'x'; [IO.File]::Delete((LongPath $probe)) }
  catch { Write-Log "can't write to ${o}: $($_.Exception.Message)"; return "Windows won't let this account save files in $o. Another program, or another user on this PC, may have made it with its own permissions." }
  if ($old) {
    try { Get-ChildItem -LiteralPath $o -Force | Remove-Item -Recurse -Force }
    catch { Write-Log "can't remove old backup in ${o}: $_"; return "Windows wouldn't let this account delete the old backup in $o, so part of it may still be there." }
  }
  return $null
}
# The place the backup goes: explain any problem and, when someone can answer, ask for
# another place instead of stopping. Returns the full path, ready and empty.
function Select-Out([string]$o) {
  $warnedDrive = $false
  while ($true) {
    if (-not $warnedDrive -and (Test-SameDrive $o)) {
      $warnedDrive = $true
      Warn "The backup will be on the same drive as your files ($([IO.Path]::GetPathRoot($o))). Copy it to a USB drive or another computer before you reset or format this PC, or it goes too."
      if (-not $UI -and (Test-Interactive) -and (Ask 'Save it straight to a USB drive or another drive instead?' $false)) { $o = Read-Out; continue }
    }
    $problem = Get-OutProblem $o
    if (-not $problem) { return $o }
    if ($UI) { Die "$problem Choose another place for the backup, ideally a USB drive." }
    if (-not (Test-Interactive)) { Die "$problem Choose another place with -Out, ideally a USB drive (for example -Out E:\migration_backup)." }
    Warn $problem
    $o = Read-Out
    $warnedDrive = $false
  }
}

function Invoke-Backup {
  if (-not $Out) { $Out = J $HomeDir 'migration_backup' }
  $Out = Get-FullPath $Out
  Write-Host ''; Write-Host "Migration Assistant  backup $AppVersion  Windows PC" -ForegroundColor Yellow
  if ($DryRun) { Info 'Dry run: nothing will be written.' }

  Step 'Looking for things to bring'
  $items = @(Find-Items | Where-Object { -not ($_.Src + '\').StartsWith($Out + '\', [StringComparison]::OrdinalIgnoreCase) })
  if (-not $items.Count) { Die 'Found nothing to back up.' }
  foreach ($it in $items) {
    if ($UI) { Ev item $it.Hint ($it.Rel -split '/')[0] $it.Label (Get-ItemBytes $it) $it.Src }
    else { Write-Host ('  {0,-34} {1}' -f $it.Label, (Format-Size (Get-ItemBytes $it))) }
  }

  if ($Only) {
    $w = ',' + ($Only -replace '\s', '') + ','
    $items = @($items | Where-Object { $w.Contains(",$($_.Hint),") -or $w.Contains(",$(($_.Rel -split '/')[0]),") })
  } elseif (-not (Ask 'Back up all of it?' $true)) {
    $items = @($items | Where-Object { Ask "Include $($_.Label) ($(Format-Size (Get-ItemBytes $_)))?" $true })
  }
  if (-not $items.Count) { Die 'Nothing selected.' }
  $total = [long]0; foreach ($it in $items) { $total += Get-ItemBytes $it }

  if ($DryRun) {
    Step 'Would write'
    foreach ($it in $items) { Info "$($it.Src) $($Glyph.arrow) $(J $Out $it.Rel)" }
    Write-Host ''; return
  }

  $Out = Select-Out $Out
  $items = @($items | Where-Object { -not ($_.Src + '\').StartsWith($Out + '\', [StringComparison]::OrdinalIgnoreCase) })
  if (-not $items.Count) { Die 'Nothing left to back up.' }
  Lock-Path $Out -Tree
  try {
    $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($Out))).AvailableFreeSpace
    if ($total -gt $free) { Die "Not enough space: about $(Format-Size $total) needed, $(Format-Size $free) free. Use -Out on a bigger drive." }
  } catch { }
  $script:Log = J $Out 'backup.log'; Write-Log "migrate.ps1 $AppVersion backup on $([Environment]::OSVersion.VersionString)"

  Step "Copying about $(Format-Size $total)"
  $map = New-Object Text.StringBuilder; $n = 0; $i = 0
  foreach ($it in $items) {
    $i++; if ($UI) { Ev progress $i $items.Count $it.Label }
    $okay = $false; $script:Partial = $false
    try { $okay = Backup-Item $it $Out } catch { Write-Log "$($it.Label): $_" }
    if ($okay) {
      [void]$map.Append("$($it.Hint)`t$($it.Rel)`t$($it.Label)`t$($it.Src)`n"); $n++
      if ($script:Partial) { Warn "$($it.Label): some files or folders couldn't be read, so they were left out (the log names them: $script:Log)" } else { Ok $it.Label }
    }
    else { Fail "$($it.Label) couldn't be copied (details in $script:Log)" }
  }
  Write-Text (J $Out 'restore-map.tsv') $map.ToString()

  Step 'Finishing'
  Backup-Manifests $Out
  Write-Text (J $Out 'source-os.txt') "windows`n"
  Write-Text (J $Out 'source-home.txt') "$HomeDir`n"
  Write-Manifest $Out
  Ok "Checksums for $(Format-Plural ((Read-Text (J $Out 'MANIFEST.sha256')).Split("`n").Count - 1) 'file')"
  $report = New-Object Text.StringBuilder
  [void]$report.Append("# Migration backup`n`nMade on $(Get-Date -Format 'yyyy-MM-dd HH:mm') by migrate.ps1 $AppVersion on a Windows PC.`n`n## What is in it`n`n| Item | From | Size |`n|---|---|---|`n")
  foreach ($it in $items) { [void]$report.Append("| $($it.Label) | ``$($it.Src)`` | $(Format-Size (Get-SizeBytes (J $Out $it.Rel))) |`n") }
  [void]$report.Append("`n## Left out on purpose`n`n- Caches and things a tool rebuilds: $($ExclProject -join ', ')`n- Browser passwords and cookies for Chrome, Edge, Brave and other Chromium browsers: Windows encrypts them to this PC. Only bookmarks are saved; sign in on the new computer to bring the rest back.`n- Programs themselves. ``Configs/manifests/winget.json`` lists what was installed; the restore matches it to the new OS.`n`n**This folder holds your SSH keys, tokens and passwords files. Keep it private and delete it once the new computer is set up.**`n")
  Write-Text (J $Out 'MIGRATION_REPORT.md') $report.ToString()
  foreach ($f in 'migrate.sh', 'migrate.ps1', 'Migrate.cmd', 'apps.tsv') {
    if (Test-File (J $ScriptDir $f)) { [IO.File]::Copy((LongPath (J $ScriptDir $f)), (LongPath (J $Out $f)), $true) }
  }
  if (-not (Test-File (J $Out 'migrate.sh'))) { Warn "migrate.sh isn't next to this script, so the backup can't restore onto a Mac or Linux PC by itself" }
  Write-Text (J $Out 'transfer-size.txt') "$(Get-SizeBytes $Out)`n"

  Step 'Done'
  Ok "$(Format-Plural $n 'item') backed up to $Out ($(Format-Size (Get-SizeBytes $Out)))"
  if ($script:Failures) { Fail "$(Format-Plural $script:Failures 'item') failed. Details in $script:Log" }
  if ($UI) { Ev result backup $Out; Ev result log $script:Log; return }
  Write-Host ''; Write-Host 'On the new computer' -ForegroundColor White
  Write-Host "  1. Copy $Out over (USB drive, network share), or pull it over SSH from there:"
  Write-Host "       bash migrate.sh restore --pull $env:USERNAME@$env:COMPUTERNAME.local --remote `"$($Out.Replace('\', '/'))`""
  Write-Host '     Pulling needs OpenSSH Server on this PC. In an admin PowerShell:'
  Write-Host '       Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; Start-Service sshd'
  Write-Host '  2. macOS or Linux: bash migrate.sh restore   (inside the folder)'
  Write-Host '     Windows: double-click Migrate.cmd inside the folder'
  Write-Host ''; Write-Host '  The backup holds keys and passwords. Delete it once you are done.' -ForegroundColor DarkGray; Write-Host ''
  if ($script:Failures) { exit 1 }
}

# ========================================================================
#                                  RESTORE
# ========================================================================

function Get-ConflictName([string]$p) {
  $dir = Split-Path -Parent $p; $base = Split-Path -Leaf $p; $ext = ''
  if ($base -match '^(.+)(\.[^.]+)$' -and $base -notmatch '^\.[^.]+$') { $base = $Matches[1]; $ext = $Matches[2] }
  $cand = J $dir "$base (from $script:SrcLabel)$ext"; $n = 1
  while (Test-Any $cand) { $n++; $cand = J $dir "$base (from $script:SrcLabel $n)$ext" }
  return $cand
}

function Move-Or-Copy([string]$src, [string]$dst) {
  New-Dir (Split-Path -Parent $dst)
  if (Test-Dir $src) {
    if ($script:Mode -eq 'move') {
      try { [IO.Directory]::Move((LongPath $src), (LongPath $dst)); return } catch { Write-Log "directory move fell back to per-file: $_" }
    }
    New-Dir $dst
    foreach ($rel in (Get-Files $src)) { Move-Or-Copy (J $src $rel) (J $dst $rel) }
    return
  }
  if ($script:Mode -eq 'move') { [IO.File]::Move((LongPath $src), (LongPath $dst)) } else { [IO.File]::Copy((LongPath $src), (LongPath $dst), $false) }
}

function Place-File([string]$src, [string]$dst) {
  try {
    if (Test-File $dst) {
      if (Test-SameFile $src $dst) {
        $script:Same++
        if ($script:Mode -eq 'move') { [IO.File]::Delete((LongPath $src)) }
        return $true
      }
      $alt = Get-ConflictName $dst
      Move-Or-Copy $src $alt
      $script:Conflicts++; $script:Files++; $script:LastConflict = $alt
      Write-Log "conflict: kept $dst; incoming version saved as $(Split-Path -Leaf $alt)"
    } else {
      Move-Or-Copy $src $dst; $script:Files++
    }
    return $true
  } catch { Fail "Couldn't write $dst"; Write-Log "$_"; return $false }
}

# place SRC DST: DST missing or empty -> SRC goes there whole; else folders merge
# file by file, identical files are skipped, different ones saved as "(from Mac)".
function Place([string]$src, [string]$dst) {
  $script:LastConflict = $null
  if (-not (Test-Any $src)) { Warn "Missing from the backup: $src"; return $false }
  if ($DryRun) { Info "would put $($src.Substring($script:Dir.Length + 1)) $($Glyph.arrow) $dst"; return $true }
  if (Test-Dir $src) {
    if (-not (Test-Any $dst) -or ((Test-Dir $dst) -and (Test-DirEmpty $dst))) {
      if (Test-Dir $dst) { [IO.Directory]::Delete((LongPath $dst)) }
      $n = @(Get-Files $src).Count
      try { Move-Or-Copy $src $dst; $script:Files += $n; return $true } catch { Fail "Couldn't write $dst"; Write-Log "$_"; return $false }
    }
    $all = $true
    foreach ($rel in @(Get-Files $src)) { if (-not (Place-File (J $src $rel) (J $dst $rel))) { $all = $false } }
    if ($script:Mode -eq 'move') { Remove-EmptyDirs $src }
    return $all
  }
  return (Place-File $src $dst)
}

function Remove-EmptyDirs([string]$d) {
  if (-not (Test-Dir $d)) { return }
  $subs = @(); try { $subs = [IO.Directory]::GetDirectories((LongPath $d)) } catch { Write-Log "can't open ${d}: $($_.Exception.Message)"; return }
  foreach ($s in $subs) { Remove-EmptyDirs $s }
  if (Test-DirEmpty $d) { try { [IO.Directory]::Delete((LongPath $d)) } catch { } }
}

function State-Has([string]$line) { return (Test-File $script:State) -and ((Get-Content -LiteralPath $script:State) -contains $line) }
function State-Add([string]$line) { if (-not $DryRun -and -not (State-Has $line)) { [IO.File]::AppendAllText($script:State, "$line`n") } }
function Fresh-Dest([string]$d) {
  if ((Test-Any $d) -and -not (Test-DirEmpty $d) -and -not (State-Has $d)) { return (Get-ConflictName $d) }
  return $d
}

# Paths under the old home folder -> this one, written with forward slashes (git and
# OpenSSH on Windows both accept C:/Users/you).
function Fix-Home([string]$t) {
  if ($script:SrcOs -eq 'windows' -or -not $script:SrcHome) { return $t }
  $new = $HomeDir.Replace('\', '/')
  return [regex]::Replace($t, [regex]::Escape($script:SrcHome) + '(?=[/"''\s]|$)', $new.Replace('$', '$$'), 'Multiline')
}
# Lines whose value still starts with a Unix path (/opt/homebrew/...) can't work here.
function Disable-UnixPaths([string]$t, [string]$pattern) {
  return [regex]::Replace($t, $pattern, "# disabled by migration ($script:SrcLabel path): `$0", 'Multiline')
}

function Restore-GitConfig([string]$f) {
  Edit-Text $f {
    param($t)
    $t = Fix-Home $t
    if ($script:SrcOs -ne 'windows') {
      $t = [regex]::Replace($t, '(?m)^(\s*helper\s*=\s*).*(osxkeychain|libsecret|gnome-keyring|cache).*$', '${1}manager')
      $t = Disable-UnixPaths $t '(?m)^\s*[A-Za-z][\w.-]*\s*=\s*"?/(?!/).*$'
    }
    $t
  }
  Place $f (J $HomeDir '.gitconfig') | Out-Null
  if ($script:LastConflict) { Later "You already had a .gitconfig. The incoming one is $($script:LastConflict): copy over the parts you want." }
  if ((Test-File (J $HomeDir '.gitconfig')) -and (Read-Text (J $HomeDir '.gitconfig')) -match 'helper\s*=\s*manager') {
    Later 'Git now stores passwords with Git Credential Manager (part of Git for Windows). The first push asks once.'
  }
}

function Restore-Dotfiles([string]$src) {
  foreach ($name in @(Get-Files $src)) {
    if ($name -match '[\\/]') { continue }
    $f = J $src $name
    switch -Regex ($name) {
      '^\.gitconfig$' { Restore-GitConfig $f }
      '^\.(zshrc|zprofile|zshenv)$' { Place $f (J $script:Extras 'Settings' 'Dotfiles' $name) | Out-Null; Later "Your zsh files ($name) are in $script:Extras\Settings\Dotfiles; PowerShell and Git Bash don't read them." }
      '^\.(bashrc|bash_profile|bash_aliases|profile)$' {
        Edit-Text $f { param($t) Fix-Home $t }
        Place $f (J $HomeDir $name) | Out-Null
        Later "$name is in your user folder, where Git Bash reads it. Lines for the $script:SrcLong (Homebrew, apt ...) may need editing."
      }
      '^(\.netrc|\.git-credentials|\.pypirc|\.npmrc)$' {
        Place $f (J $HomeDir $name) | Out-Null
        Lock-Path (J $HomeDir $name)
        if ($script:LastConflict) { Lock-Path $script:LastConflict }
      }
      default { Place $f (J $HomeDir $name) | Out-Null }
    }
  }
}

function Restore-Ssh([string]$src) {
  $dst = J $HomeDir '.ssh'
  if (-not $DryRun) { New-Dir $dst }
  foreach ($name in @(Get-Files $src)) {
    $f = J $src $name
    $leaf = Split-Path -Leaf $name
    if ($name -eq 'config') {
      Edit-Text $f {
        param($t)
        $t = Fix-Home $t
        # Options the Windows build of OpenSSH rejects or can't do.
        $t = [regex]::Replace($t, '(?mi)^\s*(UseKeychain|ControlMaster|ControlPath|ControlPersist)\b.*$', '# disabled by migration (not supported on Windows): $0')
        Disable-UnixPaths $t '(?m)^\s*[A-Za-z]+\s+"?/(?!/).*$'
      }
      Place $f (J $dst 'config') | Out-Null
      if ($script:LastConflict) { Later "You already had .ssh\config. The incoming one is $($script:LastConflict)." }
    } elseif ($name -eq 'known_hosts') {
      if ($DryRun) { Info 'would merge known_hosts'; continue }
      $kh = J $dst 'known_hosts'
      if (Test-File $kh) {
        $have = @{}; foreach ($l in (Get-Content -LiteralPath $kh)) { $have[$l] = 1 }
        $add = @(Get-Content -LiteralPath $f | Where-Object { $_ -and -not $have.ContainsKey($_) })
        if ($add.Count) { [IO.File]::AppendAllText($kh, (($add -join "`n") + "`n")) }
        if ($script:Mode -eq 'move') { [IO.File]::Delete((LongPath $f)) }
      } else { Place $f $kh | Out-Null }
    } elseif ($leaf -match '^(known_hosts\.old|.*\.log|agent\..*)$') {
      continue
    } else {
      Place $f (J $dst $name) | Out-Null
    }
  }
  if (-not $DryRun) {
    foreach ($rel in @(Get-Files $dst)) {
      if ($rel -notmatch '\.pub$|known_hosts|authorized_keys') { Lock-Path (J $dst $rel) }
    }
    $agent = if ($OnWindows) { Get-Service ssh-agent -ErrorAction SilentlyContinue } else { $null }
    if ($agent -and $agent.StartType -eq 'Disabled') {
      Later 'To load SSH keys once per login, enable the agent in an admin PowerShell:  Set-Service ssh-agent -StartupType Automatic; Start-Service ssh-agent; then ssh-add'
    }
  }
}

function Restore-Gnupg([string]$src) {
  foreach ($c in @(Get-Files $src | Where-Object { $_ -match '\.conf$' })) {
    Edit-Text (J $src $c) { param($t) $t = Fix-Home $t; [regex]::Replace($t, '(?m)^\s*pinentry-program\s.*$', '# disabled by migration: $0') }
  }
  $dst = J $AppData 'gnupg'
  if ((Test-Dir $dst) -and -not (Test-DirEmpty $dst) -and -not (State-Has $dst)) {
    $dst = J $AppData "gnupg-from-$script:SrcOs"
    Later "You already had a GnuPG keyring. Import the old keys with:  gpg --homedir `"$dst`" --export-secret-keys --armor | gpg --import"
  }
  if (Place $src $dst) { State-Add $dst; Lock-Path $dst -Tree }
  if (-not (Find-Tool 'gpg' @())) { Later 'Install GnuPG to use your keys:  winget install GnuPG.Gpg4win' }
}

function Restore-CloudCli([string]$src) {
  $leaf = Split-Path -Leaf $src
  switch ($leaf) {
    'aws'    { $dst = J $HomeDir '.aws' }
    'kube'   { $dst = J $HomeDir '.kube' }
    'azure'  { $dst = J $HomeDir '.azure' }
    'gh'     { $dst = J $AppData 'GitHub CLI' }
    'docker' {
      $dst = J $HomeDir '.docker'
      Edit-Text (J $src 'config.json') { param($t) [regex]::Replace($t, '"credsStore"\s*:\s*"[^"]*"', '"credsStore": "desktop"') }
    }
    default  { $dst = J $script:Extras 'Settings' $leaf }
  }
  foreach ($rel in @(Get-Files $src)) { if ((New-Object IO.FileInfo (LongPath (J $src $rel))).Length -lt 1MB) { Edit-Text (J $src $rel) { param($t) Fix-Home $t } } }
  if (Place $src $dst) { Lock-Path $dst -Tree }
}

function Restore-Xdg([string]$src) {
  $name = Split-Path -Leaf $src
  switch ($name) {
    'nvim'      { $dst = J $LocalAppData 'nvim' }
    'lazygit'   { $dst = J $LocalAppData 'lazygit' }
    'alacritty' { $dst = J $AppData 'alacritty' }
    'helix'     { $dst = J $AppData 'helix' }
    { $_ -in 'fish', 'kitty', 'ghostty', 'zed' } { $dst = J $script:Extras 'Settings' $name }
    default     { $dst = J $HomeDir '.config' $name }
  }
  Place $src $dst | Out-Null
}

$Editors = @{
  'vscode'          = @('Code', 'VS Code', 'code', "$LocalAppData\Programs\Microsoft VS Code\bin\code.cmd", 'vscode-extensions.txt')
  'vscode-insiders' = @('Code - Insiders', 'VS Code Insiders', 'code-insiders', "$LocalAppData\Programs\Microsoft VS Code Insiders\bin\code-insiders.cmd", 'code-insiders-extensions.txt')
  'cursor'          = @('Cursor', 'Cursor', 'cursor', "$LocalAppData\Programs\cursor\resources\app\bin\cursor.cmd", 'cursor-extensions.txt')
  'vscodium'        = @('VSCodium', 'VSCodium', 'codium', "$LocalAppData\Programs\VSCodium\bin\codium.cmd", 'vscodium-extensions.txt')
}
function Restore-Editor([string]$src, [string]$hint) {
  $e = $Editors[$hint]
  Place $src (J $AppData $e[0] 'User') | Out-Null
  if ($script:LastConflict) { Later "$($e[1]): you already had settings; incoming copies were saved with ""(from $script:SrcLabel)"" in the name." }
  $list = J $script:Dir 'Configs' 'manifests' $e[4]
  if (-not (Test-File $list)) { return }
  $exts = @(Get-Content -LiteralPath $list | ForEach-Object { ($_ -replace '@.*$', '').Trim() } | Where-Object { $_ })
  if (-not $exts.Count) { return }
  $bin = Find-Tool $e[2] @($e[3])
  if (-not $bin) { Later "Install $($e[1]), then run this again with -Only $hint to add your $($exts.Count) extensions."; return }
  if ($DryRun) { Info "would install $($exts.Count) $($e[1]) extensions"; return }
  if (Ask "Install your $($exts.Count) $($e[1]) extensions?" $true) {
    $n = 0
    foreach ($x in $exts) { & $bin --install-extension $x --force 2>&1 | Out-Null; if ($LASTEXITCODE -eq 0) { $n++ } else { Warn "Extension not installed: $x" } }
    Ok "$n $($e[1]) extensions installed"
  }
}

function Restore-Fonts([string]$src) {
  $dst = J $LocalAppData 'Microsoft' 'Windows' 'Fonts'
  $reg = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Fonts'
  $skipped = 0
  foreach ($rel in @(Get-Files $src)) {
    $leaf = Split-Path -Leaf $rel
    if ($leaf -notmatch '\.(ttf|otf|ttc|otc)$') { $skipped++; continue }
    $target = J $dst $leaf
    if ((Place (J $src $rel) $target) -and -not $DryRun -and $OnWindows -and -not $TestMode) {
      # Per-user fonts only load once registered.
      $kind = if ($leaf -match '\.otf$') { 'OpenType' } else { 'TrueType' }
      New-ItemProperty -Path $reg -Name "$([IO.Path]::GetFileNameWithoutExtension($leaf)) ($kind)" -Value $target -PropertyType String -Force | Out-Null
    }
  }
  if ($skipped) { Info "$skipped font files in formats Windows can't use (.dfont, .pcf ...) left out" }
}

function Get-MozillaProfiles([string]$ini) {
  $out = @(); $cur = $null
  foreach ($line in (Get-Content -LiteralPath $ini)) {
    $line = $line.TrimEnd("`r")
    if ($line -match '^\[Profile\d+\]') { if ($cur -and $cur.Path) { $out += $cur }; $cur = [pscustomobject]@{ Name = ''; Path = ''; Rel = '1' }; continue }
    if ($line -match '^\[') { if ($cur -and $cur.Path) { $out += $cur }; $cur = $null; continue }
    if ($cur -and $line -match '^(Name|Path|IsRelative)=(.*)$') {
      switch ($Matches[1]) { 'Name' { $cur.Name = $Matches[2] } 'Path' { $cur.Path = $Matches[2] } 'IsRelative' { $cur.Rel = $Matches[2] } }
    }
  }
  if ($cur -and $cur.Path) { $out += $cur }
  return $out
}

function Restore-Mozilla([string]$src, [string]$hint, [string]$label) {
  switch ($hint) {
    'firefox'     { $base = J $AppData 'Mozilla' 'Firefox'; $proc = 'firefox' }
    'zen'         { $base = J $AppData 'zen'; $proc = 'zen' }
    'thunderbird' { $base = J $AppData 'Thunderbird'; $proc = 'thunderbird' }
  }
  $ini = J $src 'profiles.ini'
  if (-not (Test-File $ini)) { Warn "${label}: no profiles.ini in the backup; keeping it in Extras"; Place $src (J $script:Extras 'Browser profiles' $label) | Out-Null; return }
  $tries = 0
  while (-not $DryRun -and $OnWindows -and (Get-Process $proc -ErrorAction SilentlyContinue)) {
    $tries++
    if ($tries -gt 3 -or -not (Ask "$label is open. Quit it, then continue?" $true)) { Warn "$label skipped because it is running. Run again with -Only $hint."; return }
    Start-Sleep -Seconds 1
  }
  if (-not $DryRun) {
    New-Dir (J $base 'Profiles')
    if (-not (Test-File (J $base 'profiles.ini'))) { Write-Text (J $base 'profiles.ini') "[General]`r`nStartWithLastProfile=1`r`nVersion=2`r`n" }
  }
  $added = 0
  foreach ($p in (Get-MozillaProfiles $ini)) {
    $path = $p.Path.Replace('\', '/')
    if ($p.Rel -ne '1') { Warn "$label profile ""$($p.Name)"" lived outside the app folder ($path) and wasn't backed up"; continue }
    $pdir = J $src ($path -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Dir $pdir)) { continue }
    $newbase = "$(Split-Path -Leaf $pdir)-$script:SrcOs"
    $dest = J $base 'Profiles' $newbase
    if ((Test-Any $dest) -and -not (State-Has $dest)) {
      $n = 2; while (Test-Any (J $base 'Profiles' "$newbase-$n")) { $n++ }
      $newbase = "$newbase-$n"; $dest = J $base 'Profiles' $newbase
    }
    if (-not (Place $pdir $dest)) { continue }
    State-Add $dest
    if ($DryRun) { continue }
    foreach ($junk in 'compatibility.ini', 'parent.lock', '.parentlock', 'lock') { $j = J $dest $junk; if (Test-File $j) { [IO.File]::Delete((LongPath $j)) } }
    $iniText = Read-Text (J $base 'profiles.ini')
    if ($iniText -notmatch [regex]::Escape("Path=Profiles/$newbase") + '\r?\n') {
      $n = 0; while ($iniText -match "\[Profile$n\]") { $n++ }
      $def = if ($iniText -match '\[Profile') { '' } else { "Default=1`r`n" }
      [IO.File]::AppendAllText((J $base 'profiles.ini'), "`r`n[Profile$n]`r`nName=$(if ($p.Name) { $p.Name } else { 'default' }) ($script:SrcLabel)`r`nIsRelative=1`r`nPath=Profiles/$newbase`r`n$def")
    }
    $added++
  }
  if ($added) {
    Ok "${label}: $(Format-Plural $added 'profile') registered"
    Later "${label}: open about:profiles in the address bar and click ""Set as default profile"" on the ""($script:SrcLabel)"" one. Bookmarks, history, passwords and extensions come with it."
  }
}

function Export-Bookmarks([string]$ud, [string]$out, [string]$label) {
  New-Dir $out
  $names = @{}
  try { $ls = Read-Text (J $ud 'Local State') | ConvertFrom-Json; foreach ($k in $ls.profile.info_cache.PSObject.Properties) { $names[$k.Name] = $k.Value.name } } catch { }
  $count = 0
  foreach ($d in [IO.Directory]::GetDirectories((LongPath $ud))) {
    $bm = J $d 'Bookmarks'
    if (-not [IO.File]::Exists($bm)) { continue }
    try { $j = [IO.File]::ReadAllText($bm) | ConvertFrom-Json } catch { continue }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("<!DOCTYPE NETSCAPE-Bookmark-file-1>`n<META HTTP-EQUIV=""Content-Type"" CONTENT=""text/html; charset=UTF-8"">`n<TITLE>Bookmarks</TITLE>`n<H1>Bookmarks</H1>`n<DL><p>`n")
    # Strict mode: read optional JSON fields without failing on ones a node lacks.
    $get = { param($o, $n) if ($o.PSObject.Properties.Name -contains $n) { $o.$n } else { '' } }
    $walk = {
      param($node, $depth)
      $pad = '    ' * $depth
      $name = [Net.WebUtility]::HtmlEncode((& $get $node 'name'))
      if ((& $get $node 'type') -eq 'url') { [void]$sb.Append("$pad<DT><A HREF=""$([Net.WebUtility]::HtmlEncode((& $get $node 'url')))"">$name</A>`n"); return }
      if (-not ($node.PSObject.Properties.Name -contains 'children')) { return }
      [void]$sb.Append("$pad<DT><H3>$name</H3>`n$pad<DL><p>`n")
      foreach ($c in $node.children) { & $walk $c ($depth + 1) }
      [void]$sb.Append("$pad</DL><p>`n")
    }
    $roots = & $get $j 'roots'
    if ($roots) { foreach ($r in 'bookmark_bar', 'other', 'synced') { if ($roots.PSObject.Properties.Name -contains $r) { & $walk $roots.$r 1 } } }
    [void]$sb.Append("</DL><p>`n")
    $leaf = Split-Path -Leaf $d
    $pname = if ($names.ContainsKey($leaf)) { $names[$leaf] } else { $leaf }
    $pname = $pname -replace '[\\/:*?"<>|]', '-'
    Write-Text (J $out "$label - $pname.html") $sb.ToString()
    $count++
  }
  return $count
}

function Restore-Chromium([string]$src, [string]$label) {
  $out = J $script:Extras 'Bookmarks'
  if ($DryRun) { Info "would export $label bookmarks to $out"; return }
  $n = Export-Bookmarks $src $out $label
  if ($n) {
    Ok "${label}: bookmarks from $(Format-Plural $n 'profile') saved as HTML in $out"
    Later "Import bookmarks: in your browser choose Settings > Import bookmarks > Bookmarks HTML file, and pick a file in $out."
  }
  Later "${label}: sign in on this PC to bring back passwords and extensions. They're encrypted to the old computer, so they can't be copied as files."
}

function Restore-Minecraft([string]$src) {
  $base = J $AppData '.minecraft'
  foreach ($e in [IO.Directory]::GetFileSystemEntries((LongPath $src))) {
    $name = Split-Path -Leaf $e
    if ($name -match '^(launcher_.*|.*\.(exe|dll|jar)|versions|libraries|assets|runtime|logs|crash-reports|webcache.*)$') { continue }
    $e = J $src $name
    if ($name -eq 'saves') {
      foreach ($w in [IO.Directory]::GetDirectories((LongPath $e))) {
        $dst = Fresh-Dest (J $base 'saves' (Split-Path -Leaf $w))
        if (Place (J $e (Split-Path -Leaf $w)) $dst) { State-Add $dst }
      }
    } else { Place $e (J $base $name) | Out-Null }
  }
  Later 'Minecraft: install the launcher (winget install Mojang.MinecraftLauncher); your worlds, resource packs and settings are already in place.'
}

function Restore-Projects([string]$src, [string]$rel) {
  $dst = Fresh-Dest (J $script:ProjectsDir ($rel.Substring('Projects/'.Length) -replace '/', [IO.Path]::DirectorySeparatorChar))
  if (-not (Place $src $dst)) { return }
  State-Add $dst
  if ($DryRun -or -not (Test-Any (J $dst '.git'))) { return }
  $script:Repos++
  $git = Find-Tool 'git' @()
  if (-not $git) { Later 'Install Git (winget install Git.Git), then run this again to tidy up git repos.'; return }
  if ($script:SrcOs -ne 'windows') {
    # Windows has no executable bit; without this every script shows as changed.
    & $git -C $dst config core.filemode false 2>$null
    # Symlinks need Developer Mode on Windows. Check them out as small text files instead,
    # the way git for Windows does by default, so the working tree isn't "dirty".
    $links = @(& $git -C $dst -c core.quotePath=false ls-files -s 2>$null | Where-Object { $_ -match '^120000 ' } | ForEach-Object { ($_ -split "`t", 2)[1] })
    $missing = @($links | Where-Object { -not (Test-Any (J $dst $_)) })
    if ($missing.Count) {
      & $git -C $dst config core.symlinks false 2>$null
      & $git -C $dst checkout -- @missing 2>$null
    }
  }
  $changed = @(& $git -C $dst status --porcelain 2>$null).Count
  if ($changed) { Info "$(Split-Path -Leaf $dst): $changed uncommitted changes (carried over from the $script:SrcLong)" }
}

function Restore-Entry([string]$hint, [string]$rel, [string]$label) {
  $src = J $script:Dir ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
  if (-not $Only -and (State-Has "done`t$rel")) { return }
  if (-not (Test-Any $src)) { Warn "${label}: not in this backup folder"; return }
  Write-Host "  > $label" -ForegroundColor DarkGray
  $before = $script:Failures; $scratch = $null; $savedMode = $script:Mode
  # These handlers fix files before placing them. In copy mode, work on a scratch
  # copy so the backup itself stays untouched.
  if ($script:Mode -eq 'copy' -and -not $DryRun -and $hint -in 'dotfiles', 'ssh', 'gnupg', 'cloud-cli', 'xdg-config', 'prism') {
    $scratch = J ([IO.Path]::GetTempPath()) "mmr.$([guid]::NewGuid().ToString('n'))"
    if (Copy-Tree $src (J $scratch 'x')) { $src = J $scratch 'x'; $script:Mode = 'move' }
    else { Fail "${label}: couldn't make a working copy (disk full?); skipped"; return }
    if ($hint -eq 'cloud-cli' -or $hint -eq 'xdg-config') {
      # Their handlers go by the folder's name.
      $named = J $scratch (Split-Path -Leaf $rel); [IO.Directory]::Move((LongPath $src), (LongPath $named)); $src = $named
    }
  }
  try {
    switch -Regex ($hint) {
      '^projects$'    { Restore-Projects $src $rel }
      '^dotfiles$'    { Restore-Dotfiles $src }
      '^ssh$'         { Restore-Ssh $src }
      '^gnupg$'       { Restore-Gnupg $src }
      '^cloud-cli$'   { Restore-CloudCli $src }
      '^xdg-config$'  { Restore-Xdg $src }
      '^(vscode|vscode-insiders|cursor|vscodium)$' { Restore-Editor $src $hint }
      '^sublime$'     { Place $src (J $AppData 'Sublime Text' 'Packages' 'User') | Out-Null }
      '^fonts$'       { Restore-Fonts $src }
      '^(firefox|zen|thunderbird)$' { Restore-Mozilla $src $hint $label }
      '^chromium$'    { Restore-Chromium $src $label }
      '^minecraft-java$' { Restore-Minecraft $src }
      '^prism$' {
        if ($script:SrcOs -ne 'windows') { foreach ($c in @(Get-Files $src | Where-Object { $_ -match '\.cfg$' })) { Edit-Text (J $src $c) { param($t) $t = [regex]::Replace($t, '(?m)^JavaPath=.*\r?\n', ''); $t -replace '(?m)^OverrideJavaLocation=true', 'OverrideJavaLocation=false' } } }
        Place $src (J $AppData 'PrismLauncher') | Out-Null
      }
      '^steam-userdata$' {
        $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
        if ($pf86 -and (Test-Dir (J $pf86 'Steam'))) { Place $src (J $pf86 'Steam' 'userdata') | Out-Null }
        else { Place $src (J $script:Extras 'Game saves' 'Steam userdata') | Out-Null; Later "Steam: install it (winget install Valve.Steam) and sign in. Steam Cloud restores most saves; the rest are in $script:Extras\Game saves." }
      }
      '^ryujinx$'     { Place $src (J $AppData 'Ryujinx' 'bis' 'user' 'save') | Out-Null }
      '^dolphin$'     { foreach ($d in 'GC', 'Wii', 'StateSaves', 'ScreenShots') { if (Test-Dir (J $src $d)) { Place (J $src $d) (J (Get-KnownFolder 'Documents') 'Dolphin Emulator' $d) | Out-Null } } }
      '^media-(.+)$'  {
        $folder = (Get-Culture).TextInfo.ToTitleCase($Matches[1])
        Place $src (J (Get-KnownFolder $folder) "From $script:SrcLong") | Out-Null
      }
      default {
        $cat = switch (($rel -split '/')[0]) { 'Configs' { 'Settings' } 'Game_Saves' { 'Game saves' } 'Browser_Profiles' { 'Browser profiles' } 'Media_Docs' { 'Files' } 'Projects' { 'Projects' } default { 'Other' } }
        $dst = Fresh-Dest (J $script:Extras $cat (Split-Path -Leaf $src))
        if (Place $src $dst) { State-Add $dst }
      }
    }
  } catch { Fail "${label}: $_"; Write-Log $_.ScriptStackTrace }
  finally {
    $script:Mode = $savedMode
    if ($scratch -and (Test-Dir $scratch)) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
  }
  if (-not $DryRun -and $script:Failures -eq $before) { State-Add "done`t$rel" }
}

# ---------------------------------------------------------------- apps

function Get-AppTable {
  foreach ($t in (J $script:Dir 'apps.tsv'), (J $ScriptDir 'apps.tsv')) {
    if (Test-File $t) { return @(Get-Content -LiteralPath $t | Where-Object { $_ -and $_ -notmatch '^#' } | ConvertFrom-Csv -Delimiter "`t") }
  }
  return $null
}

function Build-AppList {
  $m = J $script:Dir 'Configs' 'manifests'
  $out = J $script:Dir 'install-apps.ps1'
  $sb = New-Object Text.StringBuilder
  [void]$sb.Append("# Apps from your $script:SrcLong, for this Windows PC. Delete any line you don't want,`r`n# then right-click this file > Run with PowerShell.`r`n`r`n")
  [void]$sb.Append("function ok([string]`$id) { winget install --id `$id -e --accept-package-agreements --accept-source-agreements; if (`$LASTEXITCODE -ne 0) { Write-Host `"  not installed: `$id`" } }`r`n`r`n")
  $count = 0
  if ($script:SrcOs -eq 'windows') {
    if (-not (Test-File (J $m 'winget.json'))) { return $null }
    [void]$sb.Append("winget import -i `"$(J $m 'winget.json')`" --accept-package-agreements --accept-source-agreements --ignore-unavailable`r`n")
    $count = ([regex]::Matches((Read-Text (J $m 'winget.json')), '"PackageIdentifier"')).Count
  } else {
    $ids = @()
    if (Test-File (J $m 'brew.txt')) { foreach ($l in Get-Content -LiteralPath (J $m 'brew.txt')) { if ($l -match '^(brew|cask) (\S+)') { $ids += , @($Matches[1], $Matches[2]) } } }
    if (Test-File (J $m 'flatpak.txt')) { foreach ($l in Get-Content -LiteralPath (J $m 'flatpak.txt')) { if ($l.Trim()) { $ids += , @('flatpak', $l.Trim()) } } }
    if (Test-File (J $m 'linux-packages.txt')) { foreach ($l in Get-Content -LiteralPath (J $m 'linux-packages.txt')) { if ($l.Trim() -and $l -notmatch '^#') { $ids += , @('native', $l.Trim()) } } }
    if (-not $ids.Count) { return $null }
    $table = Get-AppTable
    if (-not $table) { Warn 'apps.tsv is missing, so apps can not be matched'; return $null }
    $done = @{}
    foreach ($id in $ids) {
      $kind = $id[0]; $v = $id[1]; $row = $null
      foreach ($r in $table) {
        $hit = switch ($kind) {
          'brew'    { $r.brew -eq $v }
          'cask'    { $r.brew -eq "cask:$v" }
          'flatpak' { $r.flatpak -eq $v }
          'native'  { $r.linux -ne '-' -and (@($r.linux -split ' ' | ForEach-Object { $_ -replace '^[a-z]+=', '' }) -contains $v) }
        }
        if ($hit) { $row = $r; break }
      }
      if (-not $row) { if ($kind -ne 'native') { [void]$sb.Append("# no match: $v`r`n") }; continue }
      if ($done.ContainsKey($row.key)) { continue }
      $done[$row.key] = 1
      $wid = @($row.winget -split '\|' | Where-Object { $_ -ne '-' -and $_ -notmatch '\*' }) | Select-Object -First 1
      if ($wid) { [void]$sb.Append(('ok {0,-40} # {1}' -f "'$wid'", $row.label) + "`r`n"); $count++ }
      else { [void]$sb.Append("# no match: $v`r`n") }
    }
  }
  Write-Text $out $sb.ToString()
  return @($out, $count)
}

function Offer-Apps {
  $r = Build-AppList
  if (-not $r -or -not $r[1]) { return }
  $script:AppFile = $r[0]
  Step 'Apps'
  Ok "Matched $($r[1]) apps from the $($script:SrcLong): $($r[0])"
  if (-not (Find-Tool 'winget.exe' @())) { Later "Install App Installer from the Microsoft Store (it provides winget), then run $($r[0])."; return }
  if (Ask "Install those $($r[1]) apps with winget now? (Review the list first if you're unsure.)" $false) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $r[0]
  } else { Later "Install your apps when ready: right-click $($r[0]) > Run with PowerShell." }
}

# ---------------------------------------------------------------- pull

function Invoke-Pull {
  if (-not $Remote) { Die '-Pull needs -Remote, the backup folder on the old computer' }
  $r = $Remote.Replace('\', '/').TrimEnd('/')
  $parent = $r.Substring(0, $r.LastIndexOf('/')); $leaf = $r.Substring($r.LastIndexOf('/') + 1)
  if ($r -match '^[A-Za-z]:/') {
    $sizeCmd = "type `"$($r.Replace('/', '\'))\transfer-size.txt`""
    $tarCmd = "tar -cf - -C `"$parent`" `"$leaf`""
  } else {
    $q = { param($s) "'" + $s.Replace("'", "'\''") + "'" }
    $sizeCmd = "cat $(& $q "$r/transfer-size.txt")"
    $tarCmd = "tar -cf - -C $(& $q $parent) $(& $q $leaf)"
  }
  if (-not (Find-Tool 'ssh.exe' @("$env:SystemRoot\System32\OpenSSH\ssh.exe"))) { Die 'The OpenSSH client is missing: Settings > System > Optional features > OpenSSH Client.' }
  $into = if ($Into) { Get-FullPath $Into } else { $HomeDir }
  Step "Connecting to $Pull"
  Info "Sign in with the old computer's password."
  $size = (& ssh.exe -o ConnectTimeout=15 $Pull $sizeCmd 2>$null) -join '' -replace '\D', ''
  if (-not $size) { Die "Couldn't read the backup there. Check the address, that SSH is on, and that the backup finished." }
  Ok "Backup found: $(Format-Size ([double]$size))"
  $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($into))).AvailableFreeSpace
  if ([double]$size -gt $free) { Die "Not enough space: need $(Format-Size ([double]$size)), $(Format-Size $free) free here." }
  $dest = J $into $leaf
  if ((Test-Any $dest) -and -not (Ask "$dest already exists. Update it in place?" $true)) { Die 'Stopped. Move the old folder or use -Into to pick another place.' }
  Step "Copying $(Format-Size ([double]$size))"
  # Windows PowerShell 5.1 mangles binary data piped between programs, so cmd.exe does the piping.
  $cmd = J ([IO.Path]::GetTempPath()) "migrate-pull-$PID.cmd"
  [IO.File]::WriteAllText($cmd, "@ssh.exe -o ServerAliveInterval=30 $Pull `"$($tarCmd.Replace('"', '\"').Replace('%', '%%'))`" | tar.exe -xf - -C `"$into`"`r`n", [Text.Encoding]::Default)
  & cmd.exe /c $cmd
  $rc = $LASTEXITCODE
  Remove-Item -LiteralPath $cmd -Force -ErrorAction SilentlyContinue
  if ($rc -ne 0) {
    if (Test-File (J $dest 'portability.tsv')) { Warn 'Some files have names Windows does not allow and were skipped (listed below).' }
    else { Die "The copy stopped early (code $rc). Run the same command again to start the download over." }
  }
  Ok "Downloaded to $dest"
  return $dest
}

# ---------------------------------------------------------------- verify

function Get-Portability {
  $p = J $script:Dir 'portability.tsv'
  $list = @()
  if (Test-File $p) { foreach ($l in Get-Content -LiteralPath $p) { $a = $l -split "`t", 2; if ($a.Count -eq 2) { $list += [pscustomobject]@{ Reason = $a[0]; Path = $a[1] } } } }
  return $list
}

function Invoke-Verify {
  $man = J $script:Dir 'MANIFEST.sha256'
  if (-not (Test-File $man)) { Warn 'This backup has no checksums. Skipping the check.'; return $true }
  $lines = @(Get-Content -LiteralPath $man | Where-Object { $_ })
  Step "Checking $($lines.Count) files against their checksums"
  # Files Windows couldn't create (illegal names, symlinks) are reported, not failed.
  $unplaceable = @{}
  foreach ($e in (Get-Portability)) { if ($e.Reason -in 'windows-name', 'symlink') { $unplaceable[$e.Path] = 1 } }
  $bad = New-Object System.Collections.Generic.List[string]; $i = 0; $skipped = 0
  foreach ($l in $lines) {
    $i++
    if ($l -notmatch '^([0-9a-fA-F]{64}) [ *](.+)$') { continue }
    $hash = $Matches[1].ToLower(); $rel = $Matches[2].TrimEnd("`r")
    $f = J $script:Dir ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if ($unplaceable.ContainsKey($rel)) { $skipped++; continue }
    if (-not (Test-File $f)) { $bad.Add("${rel}: missing"); continue }
    if ((Get-Sha256 $f) -ne $hash) { $bad.Add("${rel}: FAILED") }
    if ($i % 250 -eq 0) { if ($UI) { Ev progress $i $lines.Count 'Checking files' } else { Write-Progress -Activity 'Checking files' -PercentComplete ($i * 100 / $lines.Count) } }
  }
  if (-not $UI) { Write-Progress -Activity 'Checking files' -Completed }
  if ($skipped) { Warn "$(Format-Plural $skipped 'file') can't exist on Windows as named (see the end of this run)" }
  if ($bad.Count) {
    Fail "$($bad.Count) files don't match what was on the old computer:"
    $bad | Select-Object -First 15 | ForEach-Object { Write-Host "      $_" }
    if ($bad.Count -gt 15) { Info "...and $($bad.Count - 15) more (see $script:Log)" }
    $bad | ForEach-Object { Write-Log $_ }
    if ($VerifyOnly) { return $false }
    if ($script:Mode -eq 'move' -and -not $DryRun) { Info 'Restoring will continue in copy mode so the backup folder stays intact for a second attempt.'; $script:Mode = 'copy' }
    if (-not (Ask 'Restore anyway? (Damaged files are restored as they are.)' $false)) { Die 'Stopped. Copy the backup again and re-run.' }
    return $true
  }
  Ok "All $($lines.Count - $skipped) files match"
  return $true
}

# ---------------------------------------------------------------- main

function Invoke-Restore {
  Write-Host ''; Write-Host "Migration Assistant  restore $AppVersion  Windows PC" -ForegroundColor Yellow
  if ($DryRun) { Info 'Dry run: nothing will be changed.' }
  $d = $Dir
  if ($Pull) { $d = Invoke-Pull }
  if (-not $d) {
    foreach ($c in $ScriptDir, (J $HomeDir 'migration_backup'), (J $HomeDir 'mac_migration_backup')) { if (Test-File (J $c 'restore-map.tsv')) { $d = $c; break } }
    if (-not $d) { Die "Can't find a backup. Use -Dir PATH, or -Pull to download one." }
  }
  if (-not (Test-Dir $d)) { Die 'Backup folder not found.' }
  $script:Dir = (Get-FullPath $d).TrimEnd('\', '/')
  if (-not (Test-File (J $script:Dir 'restore-map.tsv'))) { Die "$($script:Dir) doesn't look like a Migration Assistant backup (no restore-map.tsv)." }

  $script:SrcOs = 'windows'
  if (Test-File (J $script:Dir 'source-os.txt')) { $s = (Read-Text (J $script:Dir 'source-os.txt')).Trim(); if ($s -in 'mac', 'linux', 'windows') { $script:SrcOs = $s } }
  $script:SrcHome = $null
  if (Test-File (J $script:Dir 'source-home.txt')) { $script:SrcHome = (Read-Text (J $script:Dir 'source-home.txt')).Trim() }
  $script:SrcLong = switch ($script:SrcOs) { 'mac' { 'Mac' } 'linux' { 'Linux PC' } default { 'Windows PC' } }
  $script:SrcLabel = switch ($script:SrcOs) { 'mac' { 'Mac' } 'linux' { 'Linux' } default { 'Windows' } }
  $script:Extras = J (Get-KnownFolder 'Documents') "$($script:SrcLong) Extras"
  $script:ProjectsDir = if ($ProjectsDir) { Get-FullPath $ProjectsDir } else { J $HomeDir 'Projects' }
  $script:State = J $script:Dir '.restore-state'
  if (-not $DryRun) { $old = $script:Log; $script:Log = J $script:Dir 'restore.log'; if (Test-File $old) { [IO.File]::AppendAllText($script:Log, (Read-Text $old)); Remove-Item -LiteralPath $old -ErrorAction SilentlyContinue } }
  Write-Log "migrate.ps1 $AppVersion restore, backup $($script:Dir) from $($script:SrcOs)"

  if ($Copy) { $script:Mode = 'copy' } elseif ($Move) { $script:Mode = 'move' }
  else {
    # Another drive (USB, network): leave it untouched. Same drive: moving is instant.
    $same = [IO.Path]::GetPathRoot($script:Dir) -eq [IO.Path]::GetPathRoot($HomeDir)
    $script:Mode = if ($same) { 'move' } else { 'copy' }
  }

  Step "Backup from a $($script:SrcLong)"
  Info "$($script:Dir)  $(Format-Size (Get-SizeBytes $script:Dir))"
  if ($script:Mode -eq 'move') { Info 'Files are moved out of the backup folder into place (instant, no extra space). Use -Copy to keep it intact.' }

  if ($VerifyOnly) { $okv = Invoke-Verify; Write-Host ''; if ($okv) { exit 0 } else { exit 1 } }
  if (-not $SkipVerify) { [void](Invoke-Verify) }

  $map = @(Get-Content -LiteralPath (J $script:Dir 'restore-map.tsv') | Where-Object { $_.Trim() } | ForEach-Object {
      $a = $_.TrimEnd("`r") -split "`t"; [pscustomobject]@{ Hint = $a[0]; Rel = $a[1]; Label = $a[2] } })
  Step "What's in it"
  foreach ($c in @(@('Configs', 'Settings & keys'), @('Projects', 'Code projects'), @('Browser_Profiles', 'Browsers'), @('Media_Docs', 'Files & media'), @('Game_Saves', 'Game saves'))) {
    $n = @($map | Where-Object { $_.Rel.StartsWith("$($c[0])/") }).Count
    if ($n) { Write-Host ('  {0,-18} {1,3} {2}   {3}' -f $c[1], $n, $(if ($n -eq 1) { 'item ' } else { 'items' }), (Format-Size (Get-SizeBytes (J $script:Dir $c[0])))) }
  }

  if ($Only) { $want = ',' + ($Only -replace '\s', '') + ',' }
  elseif (Ask 'Restore everything?' $true) { $want = ',all,' }
  else {
    $want = ','
    foreach ($c in @(@('Configs', 'settings, keys and dotfiles'), @('Projects', "code projects (into $($script:ProjectsDir))"), @('Browser_Profiles', 'browser profiles'), @('Media_Docs', 'documents, photos, music and videos'), @('Game_Saves', 'game saves'))) {
      if (@($map | Where-Object { $_.Rel.StartsWith("$($c[0])/") }).Count -and (Ask "Restore $($c[1])?" $true)) { $want += "$($c[0])," }
    }
    if (Ask 'Make a list of your apps to install here?' $true) { $want += 'apps,' }
  }
  $wanted = { param($e) $want.Contains(',all,') -or $want.Contains(",$($e.Hint),") -or $want.Contains(",$(($e.Rel -split '/')[0]),") }

  Step 'Putting things in place'
  if (-not $DryRun -and -not (Test-File $script:State)) { Write-Text $script:State '' }
  # Settings first (so git and ssh are ready before projects), then the rest in backup order.
  $ordered = @($map | Where-Object { $_.Rel.StartsWith('Configs/') }) + @($map | Where-Object { -not $_.Rel.StartsWith('Configs/') })
  $i = 0
  foreach ($e in $ordered) {
    $i++; if ($UI) { Ev progress $i $ordered.Count $e.Label }
    if (& $wanted $e) { Restore-Entry $e.Hint $e.Rel $e.Label }
  }
  if (-not $DryRun -and ($want.Contains(',all,') -or $want.Contains(',apps,'))) { Offer-Apps }
  if (-not $DryRun -and $script:Mode -eq 'move') { foreach ($c in 'Configs', 'Projects', 'Browser_Profiles', 'Media_Docs', 'Game_Saves') { Remove-EmptyDirs (J $script:Dir $c) } }

  Step 'Done'
  if ($DryRun) { Info 'Dry run finished. Run again without -DryRun to do it.' }
  else {
    $msg = "$(Format-Plural $script:Files 'file') restored"; if ($script:Same) { $msg += ", $($script:Same) already identical" }; Ok $msg
    if ($script:Repos) { Ok "$(Format-Plural $script:Repos 'git repository' 'git repositories') in $($script:ProjectsDir)" }
    if ($script:Conflicts) { Warn "$(Format-Plural $script:Conflicts 'file') already existed with different contents; the incoming versions were saved as ""... (from $($script:SrcLabel))""" }
    if ($script:Failures) { Fail "$(Format-Plural $script:Failures 'item') couldn't be written. Details in $($script:Log)" }
    if (Test-Dir $script:Extras) { Info "Things without a home on Windows are in $($script:Extras)" }
  }
  $port = @(Get-Portability | Where-Object { $_.Reason -in 'windows-name', 'symlink', 'case-collision' })
  if ($port.Count) {
    Later "$(Format-Plural $port.Count 'file') couldn't come across as named: Windows doesn't allow characters like : ? * in names, treats File and file as the same, and needs Developer Mode for symlinks. Rename them on the old computer and copy them by hand. The list is in $(J $script:Dir 'portability.tsv')."
  }
  if ($UI) {
    foreach ($l in $script:Next) { Ev next $l }
    if ($script:AppFile -and (Test-File $script:AppFile)) { Ev result apps $script:AppFile }
    if (Test-Dir $script:Extras) { Ev result extras $script:Extras }
    if (-not $DryRun) { Ev result log $script:Log }
    if ($script:Failures) { exit 1 }
    return
  }
  if ($script:Next.Count) {
    Write-Host ''; Write-Host 'Still to do' -ForegroundColor White
    $i = 0; foreach ($l in $script:Next) { $i++; Write-Host "  $i. $l" }
  }
  if (-not $DryRun) {
    Write-Host ''
    if (Test-File (J $script:Dir 'MIGRATION_REPORT.md')) { Info "The report from the old computer is $(J $script:Dir 'MIGRATION_REPORT.md')." }
    Info "Log: $($script:Log)"
    if ($script:Mode -eq 'move') { Info "Once you have checked everything, delete $($script:Dir): it holds your keys." }
  }
  Write-Host ''
  if ($script:Failures) { exit 1 }
}

if (-not $Command) {
  if (Test-File (J $ScriptDir 'restore-map.tsv')) { $Command = 'restore' }   # run from inside a backup folder
  elseif (Test-Interactive) {
    Write-Host ''; Write-Host "Migration Assistant $AppVersion" -ForegroundColor Yellow; Write-Host ''
    Write-Host '  1  Back up this PC to move it somewhere else'
    Write-Host '  2  Restore a backup onto this PC'; Write-Host ''
    switch (Read-Host '  Choose 1 or 2') { '1' { $Command = 'backup' } '2' { $Command = 'restore' } default { Write-Host 'Nothing chosen.'; exit 2 } }
  } else { Show-Usage; exit 2 }
}

try {
  if ($Command -eq 'backup') { Invoke-Backup } else { Invoke-Restore }
} catch {
  # Anything unexpected: say what and where, instead of a console window that just vanishes.
  $msg = $_.Exception.Message
  $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
  if ($e -is [UnauthorizedAccessException]) { $msg = "Windows wouldn't let this account open a file or folder it needed. $($e.Message)" }
  Write-Log "CRASH $_ $($_.ScriptStackTrace)"
  if ($UI) { Ev die "Something went wrong: $msg (details in $script:Log)"; exit 1 }
  Write-Host ''
  Write-Host "$($Glyph.fail) Something went wrong: $msg" -ForegroundColor Red
  Write-Host "  at $($_.InvocationInfo.PositionMessage)" -ForegroundColor DarkGray
  Write-Host "  Log: $script:Log" -ForegroundColor DarkGray
  exit 1
}

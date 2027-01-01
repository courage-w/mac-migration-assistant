# Tests for migrate.ps1 on a real Windows PC (CI runs them under Windows PowerShell 5.1).
# Covers what pwsh on Linux can't: robocopy, icacls, long paths, CRLF handling.
#   powershell -ExecutionPolicy Bypass -File tests\test_migrate.ps1

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Script = Join-Path $Root 'migrate.ps1'
$Work = Join-Path ([IO.Path]::GetTempPath()) ("migrate-test-" + [guid]::NewGuid().ToString('n').Substring(0, 8))
$script:Pass = 0; $script:Failed = 0

function Check([string]$what, [scriptblock]$test) {
  $r = $false; try { $r = [bool](& $test) } catch { }
  if ($r) { $script:Pass++; Write-Host "  ok   $what" } else { $script:Failed++; Write-Host "  FAIL $what" -ForegroundColor Red }
}
function Put([string]$path, [string]$text) {
  $d = Split-Path -Parent $path; if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
  [IO.File]::WriteAllText($path, $text)
}
# Run migrate.ps1 as a user whose profile is $profile, in a child process.
function Run([string]$profile, [string[]]$arguments) {
  $env:MIGRATE_OS = 'windows'; $env:USERPROFILE = $profile
  $env:APPDATA = Join-Path $profile 'AppData\Roaming'; $env:LOCALAPPDATA = Join-Path $profile 'AppData\Local'
  [void](New-Item -ItemType Directory -Force -Path $env:APPDATA, $env:LOCALAPPDATA)
  $script:Out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script @arguments 2>&1 | Out-String
  $script:Rc = $LASTEXITCODE
}
function Can-Others-Read([string]$p) { (& icacls.exe $p) -match '(Everyone|BUILTIN\\Users|Authenticated Users):' }

$savedEnv = @{ USERPROFILE = $env:USERPROFILE; APPDATA = $env:APPDATA; LOCALAPPDATA = $env:LOCALAPPDATA }
try {
  Write-Host "migrate.ps1 tests ($($PSVersionTable.PSVersion))"
  $errors = $null
  [void][Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$errors)
  Check 'parses' { -not $errors }
  # An alias beats a function of the same name, and 5.1 has aliases pwsh 7 dropped (lp is Out-Printer).
  $fns = [Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null).FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name }
  Check 'no function is hidden by a built-in alias' { -not ($fns | Where-Object { Get-Alias -Name $_ -ErrorAction SilentlyContinue }) }
  Check 'is plain ASCII (Windows PowerShell 5.1 misreads UTF-8 without a BOM)' { -not ([IO.File]::ReadAllBytes($Script) | Where-Object { $_ -gt 127 } | Select-Object -First 1) }

  # A Windows profile
  $src = Join-Path $Work 'src'
  Put "$src\.gitconfig" "[credential]`r`n`thelper = manager`r`n"
  Put "$src\.ssh\id_ed25519" "-----BEGIN OPENSSH PRIVATE KEY-----`r`nfake`r`n-----END OPENSSH PRIVATE KEY-----`r`n"
  Put "$src\.ssh\config" "Host gh`r`n  IdentityFile ~/.ssh/id_ed25519`r`n"
  Put "$src\AppData\Roaming\Code\User\settings.json" '{"editor.fontSize": 13}'
  Put "$src\AppData\Roaming\Code\User\workspaceStorage\x\state.vscdb" 'big'
  Put "$src\Documents\report.txt" "report`r`n"
  # Deeper than the old 260-character limit.
  $deep = "$src\Documents\" + ((1..12 | ForEach-Object { 'a-rather-long-folder-name' }) -join '\') + '\deep.txt'
  [void][IO.Directory]::CreateDirectory('\\?\' + (Split-Path -Parent $deep))
  [IO.File]::WriteAllText('\\?\' + $deep, 'deep')
  Put "$src\source\repos\app\index.js" 'console.log(1)'
  Put "$src\source\repos\app\node_modules\x\i.js" 'x'
  & git -C "$src\source\repos\app" init -q; & git -C "$src\source\repos\app" add index.js; & git -C "$src\source\repos\app" -c user.name=t -c user.email=t@t commit -qm i

  Write-Host ''; Write-Host 'Backup'
  $bak = Join-Path $Work 'bak'
  Run $src @('backup', '-Out', $bak, '-Yes')
  Check 'backup exits 0' { $script:Rc -eq 0 }
  if ($script:Rc -ne 0) { Write-Host $script:Out }
  Check 'restore-map written with LF only' { -not ([IO.File]::ReadAllText("$bak\restore-map.tsv").Contains("`r")) }
  Check 'source-os is windows' { (Get-Content "$bak\source-os.txt") -eq 'windows' }
  Check 'VS Code workspaceStorage left out' { -not (Test-Path "$bak\Configs\editors\vscode\workspaceStorage") }
  Check 'node_modules left out' { -not (Test-Path "$bak\Projects\app\node_modules") }
  Check 'long path backed up' { [IO.File]::Exists('\\?\' + $bak + '\Media_Docs\Documents\' + ((1..12 | ForEach-Object { 'a-rather-long-folder-name' }) -join '\') + '\deep.txt') }
  Check 'backup folder is private' { -not (Can-Others-Read $bak) }
  Check 'restore tools copied in' { (Test-Path "$bak\migrate.sh") -and (Test-Path "$bak\apps.tsv") }

  Run (Join-Path $Work 'v') @('restore', '-Dir', $bak, '-VerifyOnly')
  Check 'verify-only passes' { $script:Rc -eq 0 }

  # The desktop app starts the script from a \\?\C:\... resource path.
  $plain = $Script; $Script = '\\?\' + $plain
  Run $src @('backup', '-Out', (Join-Path $Work 'bak-long'), '-Yes')
  $Script = $plain
  Check 'started from a \\?\ path, backup exits 0' { $script:Rc -eq 0 }
  if ($script:Rc -ne 0) { Write-Host $script:Out }
  Check 'started from a \\?\ path, restore tools copied in' { Test-Path "$Work\bak-long\migrate.sh" }

  # Another program left a backup folder this account isn't allowed to open (it crashed 2.1.1).
  Write-Host ''; Write-Host 'A backup folder this account cannot open'
  $locked = Join-Path $Work 'locked\migration_backup'
  Put "$locked\stray.txt" 'x'
  # Deny listing to this account. (Removing inheritance isn't enough: the temp folder's grants are explicit.)
  & icacls.exe $locked /deny "${env:USERNAME}:(RD)" /Q | Out-Null
  Run $src @('backup', '-Out', $locked, '-Yes')
  Check 'stops with exit 1 instead of crashing' { $script:Rc -eq 1 -and $script:Out -notmatch 'Something went wrong' }
  if ($script:Rc -ne 1) { Write-Host $script:Out }
  # Depending on what Windows lets it see, the folder reads as one it can't open or can't write to.
  Check 'says why and to choose another place' { $script:Out -match "won't let this account (open|save files in)" -and $script:Out -match 'USB drive' }
  if (-not ($script:Out -match "won't let this account (open|save files in)")) { Write-Host $script:Out; & icacls.exe $locked }
  & icacls.exe $locked /remove:d "${env:USERNAME}" /Q | Out-Null

  Write-Host ''; Write-Host 'Windows -> Windows'
  $dst = Join-Path $Work 'dst'
  Copy-Item -Recurse $bak "$Work\bak-copy"
  Run $dst @('restore', '-Dir', "$Work\bak-copy", '-Yes')
  Check 'restore exits 0' { $script:Rc -eq 0 }
  if ($script:Rc -ne 0) { Write-Host $script:Out }
  Check 'gitconfig placed' { (Get-Content "$dst\.gitconfig" -Raw) -match 'helper = manager' }
  Check 'private key only readable by this user' { (Test-Path "$dst\.ssh\id_ed25519") -and -not (Can-Others-Read "$dst\.ssh\id_ed25519") }
  Check 'VS Code settings placed' { Test-Path "$dst\AppData\Roaming\Code\User\settings.json" }
  Check 'documents placed' { Test-Path "$dst\Documents\From Windows PC\report.txt" }
  Check 'long path restored' { [IO.File]::Exists('\\?\' + $dst + '\Documents\From Windows PC\' + ((1..12 | ForEach-Object { 'a-rather-long-folder-name' }) -join '\') + '\deep.txt') }
  Check 'project placed' { Test-Path "$dst\Projects\app\index.js" }

  Write-Host ''; Write-Host 'Linux -> Windows (a backup as migrate.sh writes it)'
  $lb = Join-Path $Work 'lbak'
  $lh = '/home/jane'
  Put "$lb\Configs\dotfiles\.gitconfig" "[credential]`n`thelper = libsecret`n[core]`n`texcludesfile = $lh/.gitignore_global`n"
  Put "$lb\Configs\ssh\id_ed25519" "-----BEGIN OPENSSH PRIVATE KEY-----`nfake`n-----END OPENSSH PRIVATE KEY-----`n"
  Put "$lb\Configs\ssh\config" "Host *`n  ControlMaster auto`n  IdentityFile $lh/.ssh/id_ed25519`n"
  Put "$lb\Media_Docs\Documents\notes.txt" "notes`n"
  Put "$lb\restore-map.tsv" "dotfiles`tConfigs/dotfiles`tDotfiles`t$lh`nssh`tConfigs/ssh`tSSH keys`t$lh/.ssh`nmedia-documents`tMedia_Docs/Documents`tDocuments`t$lh/Documents`n"
  Put "$lb\source-os.txt" "linux`n"
  Put "$lb\source-home.txt" "$lh`n"
  $ld = Join-Path $Work 'ldst'
  Run $ld @('restore', '-Dir', $lb, '-Yes', '-Copy')
  Check 'restore exits 0' { $script:Rc -eq 0 }
  if ($script:Rc -ne 0) { Write-Host $script:Out }
  Check 'gitconfig: libsecret -> manager' { (Get-Content "$ld\.gitconfig" -Raw) -match 'helper = manager' }
  Check 'gitconfig: home rewritten' { (Get-Content "$ld\.gitconfig" -Raw).Contains("excludesfile = $($ld.Replace('\', '/'))/.gitignore_global") }
  Check 'ssh config: ControlMaster disabled' { (Get-Content "$ld\.ssh\config" -Raw) -match '# disabled by migration .*ControlMaster' }
  Check 'private key only readable by this user' { -not (Can-Others-Read "$ld\.ssh\id_ed25519") }
  Check 'documents placed' { Test-Path "$ld\Documents\From Linux PC\notes.txt" }
  Check 'copy mode left the backup intact' { Test-Path "$lb\Configs\ssh\config" }
  Check 'backup config untouched in copy mode' { (Get-Content "$lb\Configs\ssh\config" -Raw) -notmatch 'disabled by migration' }
} finally {
  foreach ($k in $savedEnv.Keys) { Set-Item "env:$k" $savedEnv[$k] }
  Remove-Item Env:MIGRATE_OS -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''; Write-Host "$($script:Pass) passed, $($script:Failed) failed"
if ($script:Failed) { exit 1 }

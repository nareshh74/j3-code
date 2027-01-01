<#
.SYNOPSIS
  Guarded preflight and silent install for J3 Code Windows builds.

.DESCRIPTION
  Prevents the two failures that bricked the shared T3 home:
    1. Installing a build whose migration head is older than the database's
       effect_sql_migrations head (IncompatibleDatabaseError, exit code 76).
    2. Silently overwriting the J3 build with the official T3 Code installer
       (winget/NSIS/electron-updater share the com.t3tools.t3code slot).

  The script never kills running processes, never opens the live database
  read-write, and never installs when a hard check fails. Use -CheckOnly to
  run every preflight without changing the system.

  Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$InstallerPath,

  [string]$ExpectedVersion,

  [string]$ExpectedSha256,

  [Parameter(Mandatory = $true)]
  [ValidateRange(0, 100000)]
  [int]$BuildMigrationHead,

  # The userdata directory that contains statev2.sqlite (NOT the T3 home above it).
  [string]$BaseDir = (Join-Path $env:USERPROFILE '.t3\userdata'),

  [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\t3code'),

  [switch]$CheckOnly,

  [switch]$SkipWingetPinCheck
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:Failures = New-Object 'System.Collections.Generic.List[string]'

function Write-Section {
  param([string]$Message)
  Write-Host ''
  Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Ok {
  param([string]$Message)
  Write-Host "  [OK]   $Message" -ForegroundColor Green
}

function Write-WarnLine {
  param([string]$Message)
  Write-Host "  [WARN] $Message" -ForegroundColor Yellow
}

function Add-Failure {
  param([string]$Message)
  $script:Failures.Add($Message) | Out-Null
  Write-Host "  [FAIL] $Message" -ForegroundColor Red
}

# Node reader is written as a temp .cjs so PowerShell 5.1 native-argument quoting
# cannot corrupt the embedded JavaScript. It only ever opens the DB read-only.
$HeadReaderJs = @'
const { DatabaseSync } = require("node:sqlite");
const path = process.env.J3_GUARD_DB;
if (!path) { console.error("J3_GUARD_DB is not set"); process.exit(3); }
let db;
try {
  db = new DatabaseSync(path, { readOnly: true });
} catch (e) {
  console.error("open-readonly-failed: " + (e && e.message ? e.message : String(e)));
  process.exit(2);
}
try {
  const row = db
    .prepare("SELECT max(migration_id) AS head FROM effect_sql_migrations")
    .get();
  const head = row && row.head != null ? Number(row.head) : 0;
  if (!Number.isInteger(head)) process.exit(4);
  process.stdout.write(String(head));
} catch (e) {
  console.error("query-failed: " + (e && e.message ? e.message : String(e)));
  process.exit(5);
} finally {
  try { db.close(); } catch (_) { /* already closed */ }
}
'@

function Read-MigrationHead {
  param([string]$DbPath)

  if (-not (Test-Path -LiteralPath $DbPath)) {
    return @{ Ok = $false; Head = -1; Error = "Database file not found: $DbPath" }
  }

  $nodeCmd = Get-Command node.exe -ErrorAction SilentlyContinue
  if (-not $nodeCmd) {
    return @{ Ok = $false; Head = -1; Error = 'node.exe was not found on PATH; it is required to read the SQLite migration head.' }
  }

  $readerPath = Join-Path $env:TEMP ('j3-guard-read-head-' + $PID + '.cjs')
  Set-Content -LiteralPath $readerPath -Value $HeadReaderJs -Encoding ASCII

  $readWith = {
    param([string]$TargetDb)
    $env:J3_GUARD_DB = $TargetDb
    $text = ''
    $code = 1
    try {
      $text = (& $nodeCmd.Source $readerPath 2>$null | Out-String).Trim()
      $code = $LASTEXITCODE
    } catch {
      $code = 1
    } finally {
      Remove-Item Env:\J3_GUARD_DB -ErrorAction SilentlyContinue
    }
    return @{ Code = $code; Text = $text }
  }

  # First choice: read the live database directly in read-only mode.
  $first = & $readWith $DbPath
  if ($first.Code -eq 0 -and $first.Text -match '^\d+$') {
    Remove-Item -LiteralPath $readerPath -Force -ErrorAction SilentlyContinue
    return @{ Ok = $true; Head = [int]$first.Text; UsedCopy = $false }
  }

  # Fallback for WAL databases that refuse read-only recovery: copy the DB and its
  # WAL/SHM sidecars to a temp directory and read the copy. The live DB is never written.
  $tempDir = Join-Path $env:TEMP ('j3-guard-dbcopy-' + [guid]::NewGuid().ToString('N'))
  try {
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $tempDb = Join-Path $tempDir 'statev2.sqlite'
    Copy-Item -LiteralPath $DbPath -Destination $tempDb -Force
    foreach ($suffix in @('-wal', '-shm')) {
      $sidecar = "$DbPath$suffix"
      if (Test-Path -LiteralPath $sidecar) {
        Copy-Item -LiteralPath $sidecar -Destination "$tempDb$suffix" -Force
      }
    }
    $second = & $readWith $tempDb
    if ($second.Code -eq 0 -and $second.Text -match '^\d+$') {
      return @{ Ok = $true; Head = [int]$second.Text; UsedCopy = $true }
    }
    return @{ Ok = $false; Head = -1; Error = "Could not read effect_sql_migrations head from $DbPath (node exit $($first.Code)/$($second.Code))." }
  } catch {
    return @{ Ok = $false; Head = -1; Error = "Migration-head copy fallback failed: $($_.Exception.Message)" }
  } finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $readerPath -Force -ErrorAction SilentlyContinue
  }
}

function Test-WingetBlockingPin {
  $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
  if (-not $winget) {
    Add-Failure 'winget.exe was not found; cannot verify the T3Tools.T3Code blocking pin. Install App Installer or rerun with -SkipWingetPinCheck.'
    return
  }
  $output = ''
  try {
    $output = (& winget.exe pin list 2>&1 | Out-String)
  } catch {
    Add-Failure "`"winget pin list`" failed: $($_.Exception.Message)"
    return
  }
  if (@($output -split "`n" | Where-Object { $_ -match 'T3Tools\.T3Code' -and $_ -match 'Blocking' }).Count -gt 0) {
    Write-Ok 'winget blocking pin for T3Tools.T3Code is present.'
  } else {
    Add-Failure 'T3Tools.T3Code is NOT pinned Blocking, so winget can silently upgrade the J3 install. Run: winget pin add --id T3Tools.T3Code --exact --blocking --accept-source-agreements ; then retry (or pass -SkipWingetPinCheck).'
  }
}

function Test-RunningT3Processes {
  $processes = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
    ($_.Name -like 'T3 Code*') -or
    ($_.ExecutablePath -and $_.ExecutablePath.StartsWith($InstallDir, [System.StringComparison]::OrdinalIgnoreCase)) -or
    ($_.Name -eq 'node.exe' -and $_.CommandLine -and $_.CommandLine.Contains((Join-Path $InstallDir 'resources\server.asar')))
  })

  if ($processes.Count -eq 0) {
    Write-Ok 'No running T3 Code processes.'
    return
  }

  $detail = ($processes | ForEach-Object { "PID $($_.ProcessId) $($_.Name)" }) -join '; '
  Add-Failure "T3 Code appears to be running ($detail). Fully quit the app (including its tray/background server) before installing. This script never kills processes."
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

Write-Section 'J3 Windows guarded install - preflight'
Write-Host "  InstallerPath       : $InstallerPath"
Write-Host "  BuildMigrationHead  : $BuildMigrationHead"
Write-Host "  BaseDir (userdata)  : $BaseDir"
Write-Host "  InstallDir          : $InstallDir"
Write-Host "  CheckOnly           : $CheckOnly"

if (-not $SkipWingetPinCheck) {
  Write-Section 'winget overwrite guard'
  Test-WingetBlockingPin
} else {
  Write-WarnLine 'Skipping winget pin check (-SkipWingetPinCheck). winget may still upgrade T3Tools.T3Code.'
}

Write-Section 'Installer file'
if (-not (Test-Path -LiteralPath $InstallerPath)) {
  Add-Failure "Installer not found: $InstallerPath"
} else {
  Write-Ok "Installer exists: $InstallerPath"

  if ($ExpectedSha256) {
    $actualHash = (Get-FileHash -LiteralPath $InstallerPath -Algorithm SHA256).Hash
    $expectedHash = $ExpectedSha256.Trim().ToUpperInvariant()
    if ($actualHash -ne $expectedHash) {
      Add-Failure "Installer SHA-256 mismatch.`n    expected: $expectedHash`n    actual:   $actualHash"
    } else {
      Write-Ok 'Installer SHA-256 matches -ExpectedSha256.'
    }
  }

  $installerVersion = $null
  try {
    $installerVersion = (Get-Item -LiteralPath $InstallerPath).VersionInfo.ProductVersion
  } catch {
    $installerVersion = $null
  }

  if ($ExpectedVersion -and $installerVersion -and $ExpectedVersion -ne $installerVersion) {
    Add-Failure "Installer ProductVersion '$installerVersion' does not match -ExpectedVersion '$ExpectedVersion'."
  } elseif ($installerVersion) {
    Write-Ok "Installer ProductVersion: $installerVersion"
  }

  $versionForWarning = $ExpectedVersion
  if (-not $versionForWarning -and $installerVersion) { $versionForWarning = $installerVersion }
  if ($versionForWarning -and $versionForWarning -match '-j3') {
    Write-WarnLine "Version '$versionForWarning' is a J3 prerelease in the shared com.t3tools.t3code slot. SemVer sorts it BELOW the official release (0.1.18-j3.1 < 0.1.18), so winget/electron-updater treat official as an upgrade. Keep the winget blocking pin and the official update feed disabled."
  }
}

Write-Section 'Database migration-head guard'
$dbPath = Join-Path $BaseDir 'statev2.sqlite'
$headResult = Read-MigrationHead -DbPath $dbPath
if (-not $headResult.Ok) {
  Add-Failure $headResult.Error
} else {
  if ($headResult.UsedCopy) {
    Write-WarnLine "Read migration head from a temporary copy (read-only open was unavailable)."
  }
  Write-Ok "Database migration head: $($headResult.Head) (this installer supports up to $BuildMigrationHead)."
  if ($BuildMigrationHead -lt $headResult.Head) {
    Add-Failure "REFUSING DOWNGRADE: installer build migration head is $BuildMigrationHead, but the database at '$dbPath' is already at migration $($headResult.Head). Install a J3/build with migration head >= $($headResult.Head), or restore a database backup taken before that migration. Opening a newer database with an older build fails with IncompatibleDatabaseError (exit 76)."
  } else {
    Write-Ok 'Installer migration head is new enough for this database.'
  }
}

Write-Section 'Running-process guard'
Test-RunningT3Processes

# ---------------------------------------------------------------------------
# Preflight verdict
# ---------------------------------------------------------------------------

Write-Host ''
if ($script:Failures.Count -gt 0) {
  Write-Host "Preflight FAILED with $($script:Failures.Count) blocking issue(s). No changes were made." -ForegroundColor Red
  $index = 0
  foreach ($failure in $script:Failures) {
    $index++
    Write-Host ("  {0}. {1}" -f $index, $failure) -ForegroundColor Red
  }
  exit 1
}

Write-Host 'All preflight checks passed.' -ForegroundColor Green
if ($CheckOnly) {
  Write-Host 'CheckOnly: no backup, install, or other system change was performed.' -ForegroundColor Green
  exit 0
}

# ---------------------------------------------------------------------------
# Backup, install, post-install verification
# ---------------------------------------------------------------------------

Write-Section 'Database backup before install'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupDir = Join-Path $BaseDir ("j3-guard-backup-" + $stamp)
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
foreach ($suffix in @('', '-wal', '-shm')) {
  $source = "$dbPath$suffix"
  if (Test-Path -LiteralPath $source) {
    Copy-Item -LiteralPath $source -Destination (Join-Path $backupDir ("statev2.sqlite" + $suffix)) -Force
  }
}
Write-Ok "Database (and WAL/SHM when present) backed up to: $backupDir"

Write-Section 'Running installer silently (/S)'
$installProcess = Start-Process -FilePath $InstallerPath -ArgumentList '/S' -PassThru -Wait
if ($null -eq $installProcess -or $installProcess.ExitCode -ne 0) {
  $code = if ($installProcess) { $installProcess.ExitCode } else { 'unknown' }
  Add-Failure "Installer exited with code $code. The previous database backup is at $backupDir."
  exit 1
}
Write-Ok 'Installer completed with exit code 0.'

Write-Section 'Post-install verification'
$exeCandidates = @(
  (Join-Path $InstallDir 'T3 Code (Beta).exe'),
  (Join-Path $InstallDir 'T3 Code.exe'),
  (Join-Path $InstallDir 'J3 Code.exe')
)
$installedExe = $null
foreach ($candidate in $exeCandidates) {
  if (Test-Path -LiteralPath $candidate) { $installedExe = $candidate; break }
}

if (-not $installedExe) {
  Add-Failure "Could not find the installed T3/J3 executable under $InstallDir."
} else {
  # The app exe's ProductVersion drops the prerelease suffix (0.1.18.0); FileVersion keeps it.
  $installedVersion = (Get-Item -LiteralPath $installedExe).VersionInfo.FileVersion
  Write-Ok "Installed executable: $installedExe (FileVersion $installedVersion)"
  if ($ExpectedVersion -and $installedVersion -ne $ExpectedVersion) {
    Add-Failure "Post-install FileVersion '$installedVersion' does not match -ExpectedVersion '$ExpectedVersion'."
  }
}

$installedFeed = Join-Path $InstallDir 'resources\app-update.yml'
if (Test-Path -LiteralPath $installedFeed) {
  $feedText = Get-Content -LiteralPath $installedFeed -Raw
  if ($feedText -match 'pingdotgg' -and $feedText -match 't3code') {
    Add-Failure "Installed resources\app-update.yml points at the official pingdotgg/t3code feed; the built-in updater can overwrite J3. Rebuild with the J3 feed guard or remove that file."
  } else {
    Write-Ok 'resources\app-update.yml exists but does not point at pingdotgg/t3code.'
  }
} else {
  Write-Ok 'No resources\app-update.yml in the install (official update feed disabled).'
}

Write-Host ''
if ($script:Failures.Count -gt 0) {
  Write-Host "Install finished but post-install verification reported $($script:Failures.Count) issue(s)." -ForegroundColor Red
  foreach ($failure in $script:Failures) { Write-Host "  - $failure" -ForegroundColor Red }
  exit 1
}

Write-Host 'J3 Windows install completed and passed post-install guards.' -ForegroundColor Green
Write-Host "Database backup retained at: $backupDir" -ForegroundColor Green
exit 0

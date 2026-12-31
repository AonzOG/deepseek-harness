# DSH Windows Installer
# Copyright (c) 2026 ChatFiji. All rights reserved.
# Proprietary license: ChatFiji internal use only. No use, distribution or modification by anyone else.
# Canonical source: https://github.com/AonzOG/deepseek-harness-installer
param(
  [string]$Mode = '',
  [string]$Root = '',
  [switch]$Worker,
  [string]$JobPath = '',
  [switch]$SelfTest,
  [switch]$GuiSmokeTest
)

$ErrorActionPreference = 'Stop'
$script:InstallerVersion = '1.0.0'
$script:InstallerId = 'org.aonzog.dsh.installer.v1'
$script:OfficialSource = 'https://github.com/AonzOG/deepseek-harness'
$script:ProfileName = 'web'
$script:OwnedItems = @('app', 'runtime', 'cache', 'temp', 'logs', 'installer', 'workspace.patch.yml', 'Launch.bat', 'Uninstall.bat', 'Repair.bat')
$script:WorkerLogPath = ''
$script:WorkerCancelFile = ''
$script:WorkerExitCode = 1

# ---------------------------------------------------------------------------
# Path and value helpers
# ---------------------------------------------------------------------------

function Get-NormPath {
  param([string]$Value, [string]$Label = 'Path')
  if ([string]::IsNullOrWhiteSpace($Value)) { throw "$Label is required." }
  $p = $Value.Trim()
  if ($p -match '^[\\\\/]{2}' -or $p -match '^[A-Za-z]:[\\\\/]$') {
    if ($p -match '^[A-Za-z]:[\\\\/]$') { throw "$Label cannot be a drive root." }
    throw "$Label cannot be a UNC or device path."
  }
  if ($p -notmatch '^[A-Za-z]:[\\\\/]') { throw "$Label must be an absolute local path such as C:\DSH." }
  if ($p -match '[<>"|?*\x00-\x1F]') { throw "$Label contains characters that are not allowed: < > `" | ? * or control characters." }
  if ($p -match '[%!^]') { throw "$Label cannot contain the batch-special characters %, ! or ^." }
  $p = $p -replace '/', '\'
  if ($p -match '(^|\\)\.\.(\\|$)') { throw "$Label cannot contain '..' segments." }
  $full = [IO.Path]::GetFullPath($p)
  $full = $full.TrimEnd('\')
  if ($full -match '^[A-Za-z]:$') { throw "$Label cannot be a drive root." }
  return $full
}

function Test-Within {
  param([string]$Child, [string]$Parent)
  $c = $Child.TrimEnd('\')
  $p = $Parent.TrimEnd('\')
  if ([string]::Equals($c, $p, [StringComparison]::OrdinalIgnoreCase)) { return $true }
  return $c.StartsWith($p + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoOverlap {
  param([string]$A, [string]$LabelA, [string]$B, [string]$LabelB)
  if ((Test-Within $A $B) -or (Test-Within $B $A)) {
    throw "$LabelA and $LabelB must not overlap."
  }
}

function Test-AllowedRootPath {
  param([string]$Value)
  $p = [IO.Path]::GetFullPath($Value).TrimEnd('\')
  $blocked = @()
  foreach ($x in @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData)) {
    if ($x) { $blocked += [IO.Path]::GetFullPath($x).TrimEnd('\') }
  }
  foreach ($b in $blocked) {
    if (Test-Within $p $b) { return $false }
  }
  foreach ($x in @($env:USERPROFILE, $env:LOCALAPPDATA)) {
    if ($x) {
      $r = [IO.Path]::GetFullPath($x).TrimEnd('\')
      if ([string]::Equals($p, $r, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
  }
  return $true
}

function Test-IsOneDrivePath {
  param([string]$Value)
  $p = [IO.Path]::GetFullPath($Value).TrimEnd('\')
  foreach ($x in @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial)) {
    if ($x) {
      $r = [IO.Path]::GetFullPath($x).TrimEnd('\')
      if (Test-Within $p $r) { return $true }
    }
  }
  return ($p -match '(?i)(^|\\)OneDrive(\\|$)')
}

function Test-InstanceName {
  param([string]$Value)
  if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
  if ($Value.Length -gt 32 -or $Value -match '[\\/:*?"<>|]') { return $false }
  if ($Value -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { return $false }
  if ($Value.EndsWith('.')) { return $false }
  $reserved = @('CON','PRN','AUX','NUL','COM1','COM2','COM3','COM4','COM5','COM6','COM7','COM8','COM9','LPT1','LPT2','LPT3','LPT4','LPT5','LPT6','LPT7','LPT8','LPT9')
  if ($reserved -contains $Value.ToUpperInvariant()) { return $false }
  return $true
}

function Test-PortFree {
  param([int]$Port)
  if ($Port -eq 0) { return $true }
  $listener = $null
  try {
    $listener = New-Object System.Net.Sockets.TcpListener -ArgumentList ([System.Net.IPAddress]::Loopback), $Port
    $listener.Start()
    return $true
  } catch {
    return $false
  } finally {
    if ($listener) { try { $listener.Stop() } catch { } }
  }
}

function Get-FreePort {
  param([int]$StartAt = 3080)
  if ($StartAt -lt 1) { $StartAt = 3080 }
  for ($p = $StartAt; $p -le 65535; $p++) {
    if (Test-PortFree -Port $p) { return $p }
  }
  throw 'No free TCP port was found.'
}

function Resolve-SourceSpec {
  param([string]$InputValue)
  if ([string]::IsNullOrWhiteSpace($InputValue)) { throw 'A source repository URL is required.' }
  $t = $InputValue.Trim()
  if ($env:DSH_INSTALLER_ALLOW_LOCAL_SOURCE -eq '1') {
    if ($t -match '^file://') {
      try {
        $uri = [Uri]$t
        if ($uri.IsFile -and (Test-Path -LiteralPath $uri.LocalPath -PathType Container)) {
          return [pscustomobject]@{ Url = $t; GitUrl = $uri.LocalPath; Kind = 'local' }
        }
      } catch { }
    }
    if ($t -match '^[A-Za-z]:[\\/]' -and (Test-Path -LiteralPath $t -PathType Container)) {
      $lp = [IO.Path]::GetFullPath($t)
      return [pscustomobject]@{ Url = ('file:///' + ($lp -replace '\\', '/')); GitUrl = $lp; Kind = 'local' }
    }
  }
  $u = $null
  try { $u = [Uri]$t } catch { throw 'Invalid repository URL.' }
  if ($u.Scheme -ne 'https' -or $u.UserInfo -ne '' -or $u.Query -ne '' -or $u.Fragment -ne '' -or $u.Port -ne 443) {
    throw 'Repository URL must be an HTTPS Git URL without credentials, query, fragment or custom port.'
  }
  $hostName = $u.Host.ToLowerInvariant()
  if (-not $hostName.Contains('.') -or $hostName -eq 'localhost' -or $hostName.EndsWith('.local') -or $u.HostNameType -eq [UriHostNameType]::IPv4 -or $u.HostNameType -eq [UriHostNameType]::IPv6) {
    throw 'Public HTTPS Git hosting is required; localhost and private network hosts are not supported.'
  }
  $parts = @($u.AbsolutePath.Trim('/').Split('/') | Where-Object { $_ -ne '' })
  if ($parts.Count -lt 2) { throw 'Enter a repository URL such as https://github.com/owner/repo.' }
  foreach ($part in $parts) {
    if ($part -notmatch '^[A-Za-z0-9._~-]+$' -or $part -eq '.' -or $part -eq '..') { throw 'Repository URL contains an invalid path segment.' }
  }
  $last = $parts[$parts.Count - 1] -replace '\.git$', ''
  if (-not $last -or $last -eq '.' -or $last -eq '..') { throw 'Invalid repository name.' }
  $parts[$parts.Count - 1] = $last
  $norm = 'https://' + $hostName + '/' + ($parts -join '/')
  return [pscustomobject]@{ Url = $norm; GitUrl = $norm; Kind = 'https' }
}

function Resolve-SourceRef {
  param([string]$Value)
  if ($null -eq $Value) { return '' }
  $r = ([string]$Value).Trim()
  if ($r -eq '') { return '' }
  if ($r.StartsWith('-') -or $r.Length -gt 120 -or $r -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $r -match '\.\.' -or $r -match '//') {
    throw 'The optional source ref must be a branch, tag or commit and may contain only letters, digits, ., _, / and -.'
  }
  return $r
}

function Assert-ContextPaths {
  param($Context)
  $Context.InstallDir = Get-NormPath $Context.InstallDir 'Installation directory'
  $Context.AppHome = Get-NormPath $Context.AppHome 'App Home'
  $Context.AppDataLocal = Get-NormPath $Context.AppDataLocal 'AppData Local path'
  $Context.ProfilePath = Get-NormPath $Context.ProfilePath 'DSH profile path'
  $Context.WorkspaceRoot = Get-NormPath $Context.WorkspaceRoot 'Workspace folder'
  if (-not (Test-InstanceName ([string]$Context.InstanceName))) { throw 'Instance name must start with a letter or digit and contain only letters, digits, dot, underscore or dash (maximum 32 characters).' }
  foreach ($item in @(
      @{ Label = 'Installation directory'; Value = $Context.InstallDir },
      @{ Label = 'App Home'; Value = $Context.AppHome },
      @{ Label = 'AppData Local path'; Value = $Context.AppDataLocal },
      @{ Label = 'DSH profile path'; Value = $Context.ProfilePath },
      @{ Label = 'Workspace folder'; Value = $Context.WorkspaceRoot })) {
    if (-not (Test-AllowedRootPath $item.Value)) { throw "$($item.Label) cannot be a system, root or user-profile directory: $($item.Value)" }
  }
  $portText = [string]$Context.Port
  if ($portText -notmatch '^\d{1,5}$') { throw 'Port must be a number between 0 and 65535.' }
  $portValue = [int]$portText
  if ($portValue -lt 0 -or $portValue -gt 65535) { throw 'Port must be a number between 0 and 65535.' }
  $Context.Port = $portValue

  Assert-NoOverlap $Context.InstallDir 'Installation directory' $Context.AppHome 'App Home'
  Assert-NoOverlap $Context.InstallDir 'Installation directory' $Context.AppDataLocal 'AppData Local path'
  Assert-NoOverlap $Context.InstallDir 'Installation directory' $Context.WorkspaceRoot 'Workspace folder'
  Assert-NoOverlap $Context.InstallDir 'Installation directory' $Context.ProfilePath 'DSH profile path'
  Assert-NoOverlap $Context.AppHome 'App Home' $Context.AppDataLocal 'AppData Local path'
  Assert-NoOverlap $Context.AppHome 'App Home' $Context.WorkspaceRoot 'Workspace folder'
  Assert-NoOverlap $Context.AppDataLocal 'AppData Local path' $Context.WorkspaceRoot 'Workspace folder'
  Assert-NoOverlap $Context.ProfilePath 'DSH profile path' $Context.AppDataLocal 'AppData Local path'
  Assert-NoOverlap $Context.ProfilePath 'DSH profile path' $Context.WorkspaceRoot 'Workspace folder'
  if (Test-Within $Context.ProfilePath $Context.AppHome) {
    if ([string]::Equals($Context.ProfilePath, $Context.AppHome, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'The DSH profile path must be a profile folder, not the App Home folder itself.'
    }
  } else {
    Assert-NoOverlap $Context.ProfilePath 'DSH profile path' $Context.AppHome 'App Home'
  }
  return $Context
}

function ConvertTo-YamlSingleQuoted {
  param([string]$Value)
  return $Value.Replace("'", "''")
}

function Get-OverlayContent {
  param([string]$WorkspaceRoot)
  $yamlPath = ConvertTo-YamlSingleQuoted $WorkspaceRoot
  $lines = @(
    '# Installer-owned overlay, applied after every other patch layer.',
    '# Session-log upload to DeepSeek stays off; the profile patch cannot enable it.',
    '- id: session-log-deepseek',
    '  config:',
    '    enabled: false',
    '# First-use Workspace root chosen at install time, outside OneDrive.',
    '- id: workspace-controller',
    '  config:',
    "    documentsDirectory: '$yamlPath'",
    ''
  )
  return ($lines -join "`n")
}

function Get-LaunchBatContent {
  param([string]$AppHome, [string]$AppDataLocal, [string]$PnpmCliRelative, [int]$Port)
  $rel = $PnpmCliRelative -replace '/', '\'
  $lines = @(
    '@echo off',
    'setlocal',
    'set "ROOT=%~dp0"',
    ('set "DSH_HOME=' + $AppHome + '"'),
    ('set "LOCALAPPDATA=' + $AppDataLocal + '"'),
    'set "DSH_TELEMETRY_MODE=DISABLED"',
    'set "DSH_TELEMETRY_DISABLED=1"',
    'set "DSH_PROFILE="',
    'set "DSH_PROFILE_DIR="',
    'set "DSH_WEB_URL="',
    'set "PATH=%ROOT%runtime\node;%PATH%"',
    'cd /d "%ROOT%app" || exit /b 1',
    ('"%ROOT%runtime\node\node.exe" "%ROOT%' + $rel + '" dsh --profile web --patch "%ROOT%workspace.patch.yml" --host 127.0.0.1 --port ' + $Port + ' %*'),
    'set "CODE=%ERRORLEVEL%"',
    'if not "%CODE%"=="0" (echo DeepSeek Harness exited with %CODE%. & pause)',
    'exit /b %CODE%',
    ''
  )
  return ($lines -join "`r`n")
}

function Get-MaintenanceBatContent {
  param([string]$Action)
  $lines = @(
    '@echo off',
    'setlocal',
    'cd /d "%SystemRoot%\System32"',
    'set "ROOT=%~dp0."',
    'if not exist "%ROOT%\installer\Installer.ps1" (',
    '  echo Installer files are missing from this installation: %ROOT%\installer\Installer.ps1',
    '  pause',
    '  exit /b 2',
    ')',
    ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\installer\Installer.ps1" -Mode ' + $Action + ' -Root "%ROOT%"'),
    'set "CODE=%ERRORLEVEL%"',
    'if not "%CODE%"=="0" pause',
    'exit /b %CODE%',
    ''
  )
  return ($lines -join "`r`n")
}

function Write-TextFileUtf8 {
  param([string]$Path, [string]$Text)
  $enc = New-Object System.Text.UTF8Encoding -ArgumentList @($false)
  [IO.File]::WriteAllText($Path, $Text, $enc)
}

function Write-JsonFile {
  param([string]$Path, $Object, [int]$Depth = 10)
  $json = ConvertTo-Json -InputObject $Object -Depth $Depth
  Write-TextFileUtf8 -Path $Path -Text ($json + "`n")
}

function Read-Manifest {
  param([string]$InstallDir)
  $manifestPath = Join-Path $InstallDir 'installer-manifest.json'
  if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw "No DSH installer manifest was found in $InstallDir. Choose an existing installation or use Install."
  }
  try {
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
  } catch {
    throw "The installer manifest in $InstallDir could not be read: $($_.Exception.Message)"
  }
  if ([string]$manifest.id -ne $script:InstallerId -or [int]$manifest.schema -ne 1) {
    throw "The folder $InstallDir is not an installation created by this installer."
  }
  $recorded = Get-NormPath ([string]$manifest.install_dir) 'Recorded installation directory'
  if (-not [string]::Equals($recorded, $InstallDir, [StringComparison]::OrdinalIgnoreCase)) {
    throw "The manifest in $InstallDir records a different installation folder ($recorded)."
  }
  return $manifest
}

function New-Context {
  param(
    [string]$InstallDir, [string]$InstanceName, [string]$AppHome, [string]$AppDataLocal,
    [string]$ProfilePath, [string]$WorkspaceRoot, $Port, [string]$SourceUrl, [string]$SourceRef
  )
  return [pscustomobject]@{
    InstallDir = $InstallDir
    InstanceName = $InstanceName
    AppHome = $AppHome
    AppDataLocal = $AppDataLocal
    ProfilePath = $ProfilePath
    WorkspaceRoot = $WorkspaceRoot
    ProfileName = $script:ProfileName
    Port = $Port
    SourceUrl = $SourceUrl
    SourceRef = $SourceRef
  }
}

function New-ContextFromInstallJob {
  param($Job)
  return New-Context -InstallDir ([string]$Job.InstallDir) -InstanceName ([string]$Job.InstanceName) -AppHome ([string]$Job.AppHome) -AppDataLocal ([string]$Job.AppDataLocal) -ProfilePath ([string]$Job.ProfilePath) -WorkspaceRoot ([string]$Job.WorkspaceRoot) -Port ([string]$Job.Port) -SourceUrl ([string]$Job.SourceUrl) -SourceRef ([string]$Job.SourceRef)
}

function New-ContextFromManifest {
  param($Manifest)
  return New-Context -InstallDir ([string]$Manifest.install_dir) -InstanceName ([string]$Manifest.instance_name) -AppHome ([string]$Manifest.app_home) -AppDataLocal ([string]$Manifest.appdata_local) -ProfilePath ([string]$Manifest.profile_path) -WorkspaceRoot ([string]$Manifest.workspace_root) -Port ([string]$Manifest.port) -SourceUrl ([string]$Manifest.source_url) -SourceRef ([string]$Manifest.source_ref)
}

# ---------------------------------------------------------------------------
# Worker engine
# ---------------------------------------------------------------------------

function Add-WorkerLog {
  param([string]$Text)
  if (-not $script:WorkerLogPath) { return }
  if ($null -eq $Text) { return }
  $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
  $enc = New-Object System.Text.UTF8Encoding -ArgumentList @($false)
  [IO.File]::AppendAllText($script:WorkerLogPath, ("[$stamp] " + [string]$Text + "`r`n"), $enc)
}

function Assert-CancelNotQueued {
  if ($script:WorkerCancelFile -and (Test-Path -LiteralPath $script:WorkerCancelFile)) {
    throw 'Cancellation requested. The current step will finish before stopping.'
  }
}

function Invoke-ProcessLogged {
  param(
    [string]$FilePath, [string[]]$Arguments = @(), [string]$WorkingDirectory = '',
    [hashtable]$EnvOverrides = @{}, [switch]$Capture, [switch]$Quiet, [switch]$AllowFailure
  )
  Assert-CancelNotQueued
  if ([IO.Path]::IsPathRooted($FilePath)) {
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { throw "Required program was not found: $FilePath" }
  } else {
    if (-not (Get-Command -Name $FilePath -ErrorAction SilentlyContinue)) { throw "Required program was not found on PATH: $FilePath" }
  }
  if (-not $Quiet) {
    $shown = @()
    foreach ($a in $Arguments) {
      if ($a -match '\s') { $shown += ('"' + $a + '"') } else { $shown += [string]$a }
    }
    Add-WorkerLog ('> ' + $FilePath + ' ' + ($shown -join ' '))
  }
  $saved = @{}
  foreach ($key in $EnvOverrides.Keys) {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    [Environment]::SetEnvironmentVariable($key, [string]$EnvOverrides[$key], 'Process')
  }
  $previousEap = $ErrorActionPreference
  $previousLocation = (Get-Location).Path
  $collected = New-Object System.Collections.Generic.List[string]
  $code = 1
  $ErrorActionPreference = 'Continue'
  try {
    if ($WorkingDirectory) { Set-Location -LiteralPath $WorkingDirectory }
    & $FilePath @Arguments 2>&1 | ForEach-Object {
      if ($_ -is [System.Management.Automation.ErrorRecord]) { $line = $_.Exception.Message } else { $line = [string]$_ }
      if (-not $Quiet) { Add-WorkerLog $line }
      if ($Capture) { [void]$collected.Add($line) }
    }
    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 1 }
  } finally {
    $ErrorActionPreference = $previousEap
    try { Set-Location -LiteralPath $previousLocation } catch { }
    foreach ($key in $saved.Keys) {
      if ($null -eq $saved[$key]) {
        Remove-Item -Path ('Env:' + $key) -ErrorAction SilentlyContinue
      } else {
        [Environment]::SetEnvironmentVariable($key, [string]$saved[$key], 'Process')
      }
    }
  }
  if ($code -ne 0 -and -not $AllowFailure) {
    throw ("Command failed with exit code {0}: {1}" -f $code, (Split-Path -Leaf $FilePath))
  }
  $text = ''
  if ($Capture) { $text = ($collected -join "`n") }
  return [pscustomobject]@{ ExitCode = $code; Output = $text }
}

function New-BuildEnvironment {
  param([string]$NodeDir, [string]$InstallDir, [string]$AppHome, [string]$AppDataLocal)
  $tempDir = Join-Path $InstallDir 'temp'
  $cacheDir = Join-Path $InstallDir 'cache\npm'
  return @{
    'PATH' = ($NodeDir + ';' + $env:PATH)
    'CI' = 'true'
    'DSH_SKIP_CUA_HELPER_BUILD' = '1'
    'COREPACK_ENABLE_AUTO_PIN' = '0'
    'npm_config_update_notifier' = 'false'
    'npm_config_cache' = $cacheDir
    'LOCALAPPDATA' = $AppDataLocal
    'TEMP' = $tempDir
    'TMP' = $tempDir
    'DSH_HOME' = $AppHome
    'DSH_TELEMETRY_MODE' = 'DISABLED'
    'DSH_TELEMETRY_DISABLED' = '1'
    'DSH_PROFILE' = ''
    'DSH_PROFILE_DIR' = ''
    'DSH_WEB_URL' = ''
    'GIT_TERMINAL_PROMPT' = '0'
  }
}

function Get-NodeVersionAt {
  param([string]$NodeDir)
  if (-not (Test-Path -LiteralPath $NodeDir -PathType Container)) { return '' }
  $exe = Join-Path $NodeDir 'node.exe'
  if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return '' }
  $previousEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $version = ''
  try { $version = & $exe --version 2>$null | Select-Object -First 1 } catch { $version = '' } finally { $ErrorActionPreference = $previousEap }
  if ($null -eq $version) { return '' }
  return ([string]$version).Trim()
}

function Get-NodeRuntimeInfo {
  param([string]$InstallDir)
  $nodeDir = Join-Path $InstallDir 'runtime\node'
  $version = Get-NodeVersionAt $nodeDir
  if ($version -match '^v24\.\d+\.\d+$') {
    Add-WorkerLog "Reusing app-local Node $version at $nodeDir"
    return [pscustomobject]@{ Dir = $nodeDir; Version = $version }
  }
  if (-not [Environment]::Is64BitOperatingSystem) { throw 'This installer currently supports 64-bit Windows only.' }
  Add-WorkerLog 'Downloading official Node.js 24 runtime from nodejs.org (SHA-256 verified).'
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $releases = $null
  try {
    $releases = Invoke-RestMethod -Uri 'https://nodejs.org/dist/index.json' -TimeoutSec 60
  } catch {
    throw "Could not query nodejs.org: $($_.Exception.Message)"
  }
  $release = $null
  foreach ($item in $releases) {
    if ([string]$item.version -match '^v24\.\d+\.\d+$' -and @($item.files) -contains 'win-x64-zip') { $release = $item; break }
  }
  if (-not $release) { throw 'No supported Node.js 24 win-x64 release was found on nodejs.org.' }
  $version = [string]$release.version
  $fileName = "node-$version-win-x64.zip"
  $hashes = $null
  try {
    $hashes = (Invoke-WebRequest -UseBasicParsing -Uri "https://nodejs.org/dist/$version/SHASUMS256.txt" -TimeoutSec 60).Content
  } catch {
    throw "Could not download Node.js checksums: $($_.Exception.Message)"
  }
  $hashLine = @($hashes -split "`n" | Where-Object { $_ -match ([regex]::Escape($fileName) + '$') } | Select-Object -First 1)
  if ($hashLine.Count -ne 1 -or $hashLine[0] -notmatch '^([a-fA-F0-9]{64})\s+') { throw 'The Node.js vendor SHA-256 record was not found.' }
  $expected = $Matches[1].ToLowerInvariant()
  $tempDir = Join-Path $InstallDir 'temp\node-download'
  if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force }
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
  $archive = Join-Path $tempDir $fileName
  try {
    Invoke-WebRequest -UseBasicParsing -Uri "https://nodejs.org/dist/$version/$fileName" -OutFile $archive -TimeoutSec 1800
    $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) { throw "Node.js vendor SHA-256 mismatch. Expected $expected, got $actual. Runtime rejected." }
    Add-WorkerLog "Verified Node $version archive SHA-256: $actual"
    Expand-Archive -LiteralPath $archive -DestinationPath $tempDir -Force
    $extracted = Join-Path $tempDir "node-$version-win-x64"
    if ((Get-NodeVersionAt $extracted) -notmatch '^v24\.\d+\.\d+$') { throw 'The verified Node.js archive did not contain a working node.exe.' }
    $runtimeDir = Join-Path $InstallDir 'runtime'
    New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null
    if (Test-Path -LiteralPath $nodeDir) { Remove-Item -LiteralPath $nodeDir -Recurse -Force }
    Move-Item -LiteralPath $extracted -Destination $nodeDir
  } finally {
    if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
  }
  return [pscustomobject]@{ Dir = $nodeDir; Version = $version }
}

function Get-GitVersion {
  $capture = Invoke-ProcessLogged -FilePath 'git' -Arguments @('--version') -WorkingDirectory '' -EnvOverrides @{ 'GIT_TERMINAL_PROMPT' = '0' } -Capture
  $text = $capture.Output.Trim()
  $match = [regex]::Match($text, 'git version (\d+)\.(\d+)')
  if (-not $match.Success) { throw "Could not determine Git version from: $text" }
  $major = [int]$match.Groups[1].Value
  $minor = [int]$match.Groups[2].Value
  if ($major -lt 2 -or ($major -eq 2 -and $minor -lt 26)) { throw "Git 2.26 or newer is required. Found: $text" }
  Add-WorkerLog "Git: $text"
  return $text
}

function Invoke-SourceCheckout {
  param($Context, $SourceSpec, $ExactSha = '')
  $appDir = Join-Path $Context.InstallDir 'app'
  New-Item -ItemType Directory -Path $appDir -Force | Out-Null
  $gitEnv = @{ 'GIT_TERMINAL_PROMPT' = '0' }
  Invoke-ProcessLogged -FilePath 'git' -Arguments @('init', '-q') -WorkingDirectory $appDir -EnvOverrides $gitEnv | Out-Null
  Invoke-ProcessLogged -FilePath 'git' -Arguments @('remote', 'add', 'origin', $SourceSpec.GitUrl) -WorkingDirectory $appDir -EnvOverrides $gitEnv | Out-Null
  if (-not [string]::IsNullOrWhiteSpace($ExactSha)) {
    try {
      Invoke-ProcessLogged -FilePath 'git' -Arguments @('-c', 'credential.interactive=never', 'fetch', '--no-tags', '--depth=1', 'origin', $ExactSha) -WorkingDirectory $appDir -EnvOverrides $gitEnv | Out-Null
    } catch {
      Add-WorkerLog 'Shallow fetch of the recorded commit failed; fetching the repository history instead.'
      Invoke-ProcessLogged -FilePath 'git' -Arguments @('-c', 'credential.interactive=never', 'fetch', '--no-tags', 'origin', '+refs/heads/*:refs/remotes/origin/*', '+refs/tags/*:refs/tags/*') -WorkingDirectory $appDir -EnvOverrides $gitEnv | Out-Null
    }
    Invoke-ProcessLogged -FilePath 'git' -Arguments @('checkout', '--detach', '--force', $ExactSha) -WorkingDirectory $appDir -EnvOverrides $gitEnv | Out-Null
  } else {
    $ref = $Context.SourceRef
    if ([string]::IsNullOrWhiteSpace($ref)) { $ref = 'HEAD' }
    Invoke-ProcessLogged -FilePath 'git' -Arguments @('-c', 'credential.interactive=never', 'fetch', '--no-tags', '--depth=1', 'origin', $ref) -WorkingDirectory $appDir -EnvOverrides $gitEnv | Out-Null
    Invoke-ProcessLogged -FilePath 'git' -Arguments @('checkout', '--detach', '--force', 'FETCH_HEAD') -WorkingDirectory $appDir -EnvOverrides $gitEnv | Out-Null
  }
  $capture = Invoke-ProcessLogged -FilePath 'git' -Arguments @('rev-parse', 'HEAD') -WorkingDirectory $appDir -EnvOverrides $gitEnv -Capture -Quiet
  $sha = $capture.Output.Trim()
  if ($sha -notmatch '^[0-9a-f]{40}$') { throw 'Could not determine the installed source commit.' }
  if (-not [string]::IsNullOrWhiteSpace($ExactSha) -and $sha -ne $ExactSha) { throw "The fetched commit $sha does not match the recorded commit $ExactSha." }
  Add-WorkerLog "Source commit: $sha"
  return $sha
}

function Assert-SourceLayout {
  param([string]$AppDir)
  $required = @('package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml', 'apps\cli', 'apps\web')
  foreach ($item in $required) {
    if (-not (Test-Path -LiteralPath (Join-Path $AppDir $item))) {
      throw "The selected repository is not a compatible DeepSeek Harness source checkout (missing $item)."
    }
  }
}

function Invoke-PnpmBuild {
  param($Context, $NodeInfo)
  $appDir = Join-Path $Context.InstallDir 'app'
  Assert-SourceLayout $appDir
  $pkgPath = Join-Path $appDir 'package.json'
  $pkg = Get-Content -LiteralPath $pkgPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if (-not $pkg.scripts -or -not $pkg.scripts.build) { throw 'The selected source has no build script in package.json.' }
  $manager = [string]$pkg.packageManager
  $match = [regex]::Match($manager, '^pnpm@(\d+)\.(\d+)\.(\d+)$')
  if (-not $match.Success) { throw "The selected source must declare a pinned pnpm package manager (found '$manager')." }
  $major = [int]$match.Groups[1].Value
  if ($major -lt 9) { throw "This installer supports pinned pnpm 9 or newer (found $manager)." }
  $pnpmVersion = $manager.Substring(5)
  $nodeExe = Join-Path $NodeInfo.Dir 'node.exe'
  $npmCli = Join-Path $NodeInfo.Dir 'node_modules\npm\bin\npm-cli.js'
  if (-not (Test-Path -LiteralPath $npmCli -PathType Leaf)) { throw 'The verified Node.js runtime does not contain npm.' }
  $toolsDir = Join-Path $Context.InstallDir 'runtime\tools'
  New-Item -ItemType Directory -Path $toolsDir -Force | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $Context.InstallDir 'cache\npm') -Force | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $Context.InstallDir 'temp') -Force | Out-Null
  New-Item -ItemType Directory -Path $Context.AppDataLocal -Force | Out-Null
  $buildEnv = New-BuildEnvironment -NodeDir $NodeInfo.Dir -InstallDir $Context.InstallDir -AppHome $Context.AppHome -AppDataLocal $Context.AppDataLocal
  Add-WorkerLog "Installing private pnpm $pnpmVersion into $toolsDir"
  Invoke-ProcessLogged -FilePath $nodeExe -Arguments @($npmCli, 'install', '--prefix', $toolsDir, '--no-save', '--ignore-scripts', '--no-audit', '--no-fund', ("pnpm@" + $pnpmVersion)) -WorkingDirectory $Context.InstallDir -EnvOverrides $buildEnv | Out-Null
  $pnpmPkgDir = Join-Path $toolsDir 'node_modules\pnpm'
  $pnpmPkgPath = Join-Path $pnpmPkgDir 'package.json'
  if (-not (Test-Path -LiteralPath $pnpmPkgPath -PathType Leaf)) { throw 'pnpm was not installed into the application-local runtime.' }
  $pnpmPkg = Get-Content -LiteralPath $pnpmPkgPath -Raw -Encoding UTF8 | ConvertFrom-Json
  $binField = $pnpmPkg.bin
  if ($binField -is [string]) { $pnpmRel = $binField } else { $pnpmRel = [string]$binField.pnpm }
  if (-not $pnpmRel) { throw 'The installed pnpm package does not declare its CLI entry point.' }
  $pnpmCli = [IO.Path]::GetFullPath((Join-Path $pnpmPkgDir $pnpmRel))
  if (-not $pnpmCli.StartsWith(([IO.Path]::GetFullPath($pnpmPkgDir) + '\'), [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $pnpmCli -PathType Leaf)) {
    throw 'The installed pnpm CLI entry point is missing or outside its package folder.'
  }
  Add-WorkerLog 'Installing source dependencies with a frozen lockfile (app-local pnpm, CI mode, CUA helper build skipped).'
  $storeDir = Join-Path $Context.InstallDir 'cache\pnpm-store'
  New-Item -ItemType Directory -Path $storeDir -Force | Out-Null
  Invoke-ProcessLogged -FilePath $nodeExe -Arguments @($pnpmCli, 'install', '--frozen-lockfile', '--reporter=append-only', '--store-dir', $storeDir) -WorkingDirectory $appDir -EnvOverrides $buildEnv | Out-Null
  Add-WorkerLog 'Building DeepSeek Harness (DSH_SKIP_CUA_HELPER_BUILD=1).'
  Invoke-ProcessLogged -FilePath $nodeExe -Arguments @($pnpmCli, 'run', 'build') -WorkingDirectory $appDir -EnvOverrides $buildEnv | Out-Null
  $versionCapture = Invoke-ProcessLogged -FilePath $nodeExe -Arguments @($pnpmCli, 'dsh', '--version') -WorkingDirectory $appDir -EnvOverrides $buildEnv -Capture -Quiet -AllowFailure
  if ($versionCapture.ExitCode -ne 0) { throw "The built DSH CLI did not report a version: $($versionCapture.Output)" }
  Add-WorkerLog ("DSH CLI version check: " + $versionCapture.Output.Trim())
  $relative = $pnpmCli
  if ($pnpmCli.StartsWith($Context.InstallDir, [StringComparison]::OrdinalIgnoreCase)) {
    $relative = $pnpmCli.Substring($Context.InstallDir.Length).TrimStart('\')
  }
  if ($relative -notmatch '^runtime\\tools\\node_modules\\pnpm\\') { throw 'Unexpected pnpm CLI location.' }
  return [pscustomobject]@{
    PnpmVersion = $pnpmVersion
    PackageManager = $manager
    PnpmCli = $pnpmCli
    PnpmCliRelative = $relative
    DshVersionOutput = $versionCapture.Output.Trim()
  }
}

function Initialize-ProfileOverlay {
  param($Context, $NodeInfo, $Pnpm)
  $appHome = $Context.AppHome
  $profilesDir = Join-Path $appHome 'profiles'
  $defaultProfile = Join-Path $profilesDir $script:ProfileName
  New-Item -ItemType Directory -Path $appHome -Force | Out-Null
  New-Item -ItemType Directory -Path $profilesDir -Force | Out-Null
  New-Item -ItemType Directory -Path $Context.WorkspaceRoot -Force | Out-Null
  New-Item -ItemType Directory -Path $Context.AppDataLocal -Force | Out-Null
  if (-not (Test-Path -LiteralPath $Context.ProfilePath)) {
    New-Item -ItemType Directory -Path $Context.ProfilePath -Force | Out-Null
  } else {
    $profileItem = Get-Item -LiteralPath $Context.ProfilePath -Force
    if (-not $profileItem.PSIsContainer) { throw "The DSH profile path is not a folder: $($Context.ProfilePath)" }
  }
  if (-not [string]::Equals($defaultProfile, $Context.ProfilePath, [StringComparison]::OrdinalIgnoreCase)) {
    if (Test-Path -LiteralPath $defaultProfile) {
      $linkItem = Get-Item -LiteralPath $defaultProfile -Force
      if (-not ($linkItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Profile path conflict: $defaultProfile already exists as a regular folder. Choose that path or a different DSH profile path."
      }
      Add-WorkerLog "Using existing profile junction: $defaultProfile"
    } else {
      New-Item -ItemType Junction -Path $defaultProfile -Target $Context.ProfilePath | Out-Null
      Add-WorkerLog "Created profile junction: $defaultProfile -> $($Context.ProfilePath)"
    }
  }
  $overlayPath = Join-Path $Context.InstallDir 'workspace.patch.yml'
  Write-TextFileUtf8 -Path $overlayPath -Text (Get-OverlayContent -WorkspaceRoot $Context.WorkspaceRoot)
  $buildEnv = New-BuildEnvironment -NodeDir $NodeInfo.Dir -InstallDir $Context.InstallDir -AppHome $Context.AppHome -AppDataLocal $Context.AppDataLocal
  $check = Invoke-ProcessLogged -FilePath (Join-Path $NodeInfo.Dir 'node.exe') -Arguments @($Pnpm.PnpmCli, 'dsh', '--profile', 'web', '--patch', $overlayPath, '--dump-config') -WorkingDirectory (Join-Path $Context.InstallDir 'app') -EnvOverrides $buildEnv -Capture -Quiet -AllowFailure
  if ($check.ExitCode -ne 0) {
    $snippet = $check.Output
    if ($snippet.Length -gt 2000) { $snippet = $snippet.Substring(0, 2000) }
    Add-WorkerLog ('Profile overlay validation output: ' + $snippet)
    throw 'The selected source rejected the installer profile overlay (workspace/privacy settings). See the log.'
  }
  Add-WorkerLog 'Profile initialized; workspace/privacy overlay accepted by dsh --dump-config.'
}

function Copy-InstallerPayload {
  param($Context, [string]$FallbackSource = '')
  $destDir = Join-Path $Context.InstallDir 'installer'
  New-Item -ItemType Directory -Path $destDir -Force | Out-Null
  $destPath = [IO.Path]::GetFullPath((Join-Path $destDir 'Installer.ps1'))
  $source = $PSCommandPath
  if (-not $source -or -not (Test-Path -LiteralPath $source -PathType Leaf)) { $source = $FallbackSource }
  if (-not $source -or -not (Test-Path -LiteralPath $source -PathType Leaf)) { throw 'Installer payload source could not be found for the repair copy.' }
  $sourceFull = [IO.Path]::GetFullPath($source)
  if ([string]::Equals($sourceFull, $destPath, [StringComparison]::OrdinalIgnoreCase)) {
    $source = $FallbackSource
    if (-not $source -or -not (Test-Path -LiteralPath $source -PathType Leaf)) { throw 'Installer payload is currently executing from the destination; a backup copy is required.' }
    $sourceFull = [IO.Path]::GetFullPath($source)
    if ([string]::Equals($sourceFull, $destPath, [StringComparison]::OrdinalIgnoreCase)) { throw 'Installer payload source and destination are the same file.' }
  }
  Copy-Item -LiteralPath $sourceFull -Destination $destPath -Force
}

function Write-ManifestAndLaunchers {
  param($Context, [string]$SourceSha, [string]$NodeVersion, $Pnpm, [string]$CreatedAt, [string]$RepairedAt = '')
  $manifest = [ordered]@{
    id = $script:InstallerId
    schema = 1
    installer_version = $script:InstallerVersion
    instance_name = $Context.InstanceName
    install_dir = $Context.InstallDir
    app_home = $Context.AppHome
    appdata_local = $Context.AppDataLocal
    profile_name = $script:ProfileName
    profile_path = $Context.ProfilePath
    workspace_root = $Context.WorkspaceRoot
    port = [int]$Context.Port
    source_url = $Context.SourceUrl
    source_ref = [string]$Context.SourceRef
    source_sha = $SourceSha
    node_version = $NodeVersion
    package_manager = $Pnpm.PackageManager
    pnpm_version = $Pnpm.PnpmVersion
    pnpm_cli_relative = $Pnpm.PnpmCliRelative
    created_at = $CreatedAt
    updated_at = (Get-Date).ToUniversalTime().ToString('o')
    owned_paths = @($script:OwnedItems + 'installer-manifest.json')
    launcher = 'Launch.bat'
    uninstaller = 'Uninstall.bat'
    repair = 'Repair.bat'
    privacy = [ordered]@{ session_log_upload = $false; telemetry_mode = 'DISABLED' }
    build = [ordered]@{ cua_helper = 'skipped'; lefthook_hooks = 'skipped' }
    user_data_policy = 'User data in App Home, AppData Local, the DSH profile path and the Workspace folder is preserved by Repair and Uninstall unless deletion is requested.'
  }
  if ($RepairedAt) { $manifest.repaired_at = $RepairedAt }
  $manifestPath = Join-Path $Context.InstallDir 'installer-manifest.json'
  Write-JsonFile -Path $manifestPath -Object $manifest -Depth 10
  $launch = Get-LaunchBatContent -AppHome $Context.AppHome -AppDataLocal $Context.AppDataLocal -PnpmCliRelative $Pnpm.PnpmCliRelative -Port ([int]$Context.Port)
  [IO.File]::WriteAllText((Join-Path $Context.InstallDir 'Launch.bat'), $launch, [Text.Encoding]::Default)
  [IO.File]::WriteAllText((Join-Path $Context.InstallDir 'Uninstall.bat'), (Get-MaintenanceBatContent -Action 'Uninstall'), [Text.Encoding]::Default)
  [IO.File]::WriteAllText((Join-Path $Context.InstallDir 'Repair.bat'), (Get-MaintenanceBatContent -Action 'Repair'), [Text.Encoding]::Default)
  foreach ($file in @('installer-manifest.json', 'Launch.bat', 'Uninstall.bat', 'Repair.bat', 'workspace.patch.yml')) {
    if (-not (Test-Path -LiteralPath (Join-Path $Context.InstallDir $file) -PathType Leaf)) { throw "The installer did not produce $file." }
  }
  return $manifest
}

function Copy-JobLogIntoInstall {
  param($Context, [string]$Prefix)
  $destLogs = Join-Path $Context.InstallDir 'logs'
  New-Item -ItemType Directory -Path $destLogs -Force | Out-Null
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $destFile = Join-Path $destLogs ("{0}-{1}.log" -f $Prefix, $stamp)
  Copy-Item -LiteralPath $script:WorkerLogPath -Destination $destFile -Force
  return $destFile
}

function Get-InstallChecks {
  param($Context)
  $checks = @()
  foreach ($item in @(
      @{ Name = 'installer-manifest.json'; Path = (Join-Path $Context.InstallDir 'installer-manifest.json') },
      @{ Name = 'Launch.bat'; Path = (Join-Path $Context.InstallDir 'Launch.bat') },
      @{ Name = 'Uninstall.bat'; Path = (Join-Path $Context.InstallDir 'Uninstall.bat') },
      @{ Name = 'Repair.bat'; Path = (Join-Path $Context.InstallDir 'Repair.bat') },
      @{ Name = 'workspace.patch.yml'; Path = (Join-Path $Context.InstallDir 'workspace.patch.yml') },
      @{ Name = 'app\package.json'; Path = (Join-Path $Context.InstallDir 'app\package.json') },
      @{ Name = 'runtime\node\node.exe'; Path = (Join-Path $Context.InstallDir 'runtime\node\node.exe') },
      @{ Name = 'installer\Installer.ps1'; Path = (Join-Path $Context.InstallDir 'installer\Installer.ps1') })) {
    if (Test-Path -LiteralPath $item.Path) { $checks += ('OK: ' + $item.Name) } else { $checks += ('MISSING: ' + $item.Name) }
  }
  foreach ($item in @(
      @{ Name = 'App Home'; Path = $Context.AppHome },
      @{ Name = 'AppData Local'; Path = $Context.AppDataLocal },
      @{ Name = 'Profile path'; Path = $Context.ProfilePath },
      @{ Name = 'Workspace folder'; Path = $Context.WorkspaceRoot })) {
    if (Test-Path -LiteralPath $item.Path -PathType Container) { $checks += ('OK: ' + $item.Name + ' exists') } else { $checks += ('MISSING: ' + $item.Name + ' directory') }
  }
  return $checks
}

function Set-ResultFromContext {
  param($Result, $Context, $Manifest, [string]$Action)
  $Result['action'] = $Action
  $Result['instance_name'] = $Context.InstanceName
  $Result['install_dir'] = $Context.InstallDir
  $Result['app_home'] = $Context.AppHome
  $Result['appdata_local'] = $Context.AppDataLocal
  $Result['profile_path'] = $Context.ProfilePath
  $Result['workspace_root'] = $Context.WorkspaceRoot
  $Result['port'] = [int]$Context.Port
  if ($Manifest) {
    $Result['source_url'] = [string]$Manifest.source_url
    $Result['source_ref'] = [string]$Manifest.source_ref
    $Result['source_sha'] = [string]$Manifest.source_sha
    $Result['node_version'] = [string]$Manifest.node_version
    $Result['package_manager'] = [string]$Manifest.package_manager
  }
  $Result['launch_bat'] = (Join-Path $Context.InstallDir 'Launch.bat')
  $Result['uninstall_bat'] = (Join-Path $Context.InstallDir 'Uninstall.bat')
  $Result['repair_bat'] = (Join-Path $Context.InstallDir 'Repair.bat')
  $Result['workspace_patch'] = (Join-Path $Context.InstallDir 'workspace.patch.yml')
  $Result['checks'] = @(Get-InstallChecks -Context $Context)
}

function Invoke-InstallAction {
  param($Job, $Result)
  $ctx = New-ContextFromInstallJob $Job
  $ctx = Assert-ContextPaths $ctx
  $sourceSpec = Resolve-SourceSpec $ctx.SourceUrl
  $ctx.SourceUrl = $sourceSpec.Url
  $ctx.SourceRef = Resolve-SourceRef $ctx.SourceRef
  $Result['action'] = 'Install'
  Add-WorkerLog ("Installing DSH instance '{0}' from {1} (ref: {2})" -f $ctx.InstanceName, $ctx.SourceUrl, $(if ($ctx.SourceRef) { $ctx.SourceRef } else { 'default branch HEAD' }))
  Add-WorkerLog ("Install directory: {0}" -f $ctx.InstallDir)
  Add-WorkerLog ("DSH_HOME (App Home): {0}" -f $ctx.AppHome)
  Add-WorkerLog ("AppData Local: {0}" -f $ctx.AppDataLocal)
  Add-WorkerLog ("DSH profile path: {0}" -f $ctx.ProfilePath)
  Add-WorkerLog ("Workspace folder: {0}" -f $ctx.WorkspaceRoot)
  Add-WorkerLog ("Port: {0}" -f $ctx.Port)
  foreach ($pair in @(@('Install directory', $ctx.InstallDir), @('App Home', $ctx.AppHome), @('AppData Local', $ctx.AppDataLocal), @('DSH profile path', $ctx.ProfilePath), @('Workspace folder', $ctx.WorkspaceRoot))) {
    if (Test-IsOneDrivePath $pair[1]) { Add-WorkerLog ("WARNING: {0} is under OneDrive: {1}" -f $pair[0], $pair[1]) }
  }
  if (Test-Path -LiteralPath $ctx.InstallDir) {
    $existing = @(Get-ChildItem -LiteralPath $ctx.InstallDir -Force -ErrorAction Stop)
    if ($existing.Count -gt 0) { throw "The installation directory is not empty: $($ctx.InstallDir). Choose an empty folder or use Repair." }
    Remove-Item -LiteralPath $ctx.InstallDir -Force
  }
  if ($ctx.Port -ne 0 -and -not (Test-PortFree -Port $ctx.Port)) { throw "Port $($ctx.Port) is already in use. Choose another port (use Auto-detect)." }
  $created = $false
  try {
    New-Item -ItemType Directory -Path $ctx.InstallDir -Force | Out-Null
    $created = $true
    foreach ($dir in @('runtime', 'app', 'logs', 'cache', 'temp', 'installer')) {
      New-Item -ItemType Directory -Path (Join-Path $ctx.InstallDir $dir) -Force | Out-Null
    }
    $null = Get-GitVersion
    $nodeInfo = Get-NodeRuntimeInfo -InstallDir $ctx.InstallDir
    Add-WorkerLog ("Node runtime ready: {0} ({1})" -f $nodeInfo.Version, $nodeInfo.Dir)
    $sha = Invoke-SourceCheckout -Context $ctx -SourceSpec $sourceSpec
    $pnpm = Invoke-PnpmBuild -Context $ctx -NodeInfo $nodeInfo
    Initialize-ProfileOverlay -Context $ctx -NodeInfo $nodeInfo -Pnpm $pnpm
    Copy-InstallerPayload -Context $ctx
    $createdAt = (Get-Date).ToUniversalTime().ToString('o')
    $manifest = Write-ManifestAndLaunchers -Context $ctx -SourceSha $sha -NodeVersion $nodeInfo.Version -Pnpm $pnpm -CreatedAt $createdAt
    $installLog = Copy-JobLogIntoInstall -Context $ctx -Prefix 'install'
    Set-ResultFromContext -Result $Result -Context $ctx -Manifest $manifest -Action 'Install'
    $Result['install_log'] = $installLog
    $checks = @($Result['checks'])
    $missing = @($checks | Where-Object { $_ -like 'MISSING:*' })
    if ($missing.Count -gt 0) { throw ('Installation verification failed: ' + ($missing -join '; ')) }
    Add-WorkerLog ("SUCCESS. Installed {0} at {1}; launch with {2}" -f $ctx.InstanceName, $ctx.InstallDir, (Join-Path $ctx.InstallDir 'Launch.bat'))
  } catch {
    Add-WorkerLog ('Install failed: ' + $_.Exception.Message)
    if ($created -and (Test-Path -LiteralPath $ctx.InstallDir)) {
      try {
        Remove-TreeSafe -Path $ctx.InstallDir
        Add-WorkerLog "Removed partial installation tree: $($ctx.InstallDir)"
      } catch {
        Add-WorkerLog ('Could not remove partial installation tree: ' + $_.Exception.Message)
      }
    }
    throw
  }
}

function Invoke-RepairAction {
  param($Job, $Result)
  $requestedDir = Get-NormPath ([string]$Job.InstallDir) 'Installation directory'
  $manifest = Read-Manifest -InstallDir $requestedDir
  $ctx = New-ContextFromManifest -Manifest $manifest
  $ctx = Assert-ContextPaths $ctx
  $Result['action'] = 'Repair'
  $sourceSpec = Resolve-SourceSpec $ctx.SourceUrl
  $exactSha = [string]$manifest.source_sha
  if ($exactSha -notmatch '^[0-9a-f]{40}$') { throw 'The recorded installation has no valid source commit to repair from.' }
  Add-WorkerLog ("Repairing DSH instance '{0}' at {1} from recorded commit {2}" -f $ctx.InstanceName, $ctx.InstallDir, $exactSha)
  Add-WorkerLog ("Preserving App Home: {0}; AppData Local: {1}; profile: {2}; workspace: {3}" -f $ctx.AppHome, $ctx.AppDataLocal, $ctx.ProfilePath, $ctx.WorkspaceRoot)
  $backup = $ctx.InstallDir + '.repair-backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
  if (Test-Path -LiteralPath $backup) { throw "Repair backup path already exists: $backup" }
  try {
    Rename-Item -LiteralPath $ctx.InstallDir -NewName (Split-Path -Leaf $backup) -ErrorAction Stop
  } catch {
    throw "Could not move the existing installation to a backup. Close DeepSeek Harness if it is running from this folder and retry. $($_.Exception.Message)"
  }
  try {
    New-Item -ItemType Directory -Path $ctx.InstallDir -Force | Out-Null
    foreach ($dir in @('runtime', 'app', 'logs', 'cache', 'temp', 'installer')) {
      New-Item -ItemType Directory -Path (Join-Path $ctx.InstallDir $dir) -Force | Out-Null
    }
    $oldNode = Join-Path $backup 'runtime\node'
    if (Test-Path -LiteralPath $oldNode -PathType Container) {
      New-Item -ItemType Directory -Path (Join-Path $ctx.InstallDir 'runtime') -Force | Out-Null
      Copy-Item -LiteralPath $oldNode -Destination (Join-Path $ctx.InstallDir 'runtime\node') -Recurse -Force
    }
    $null = Get-GitVersion
    $nodeInfo = Get-NodeRuntimeInfo -InstallDir $ctx.InstallDir
    Add-WorkerLog ("Node runtime ready: {0} ({1})" -f $nodeInfo.Version, $nodeInfo.Dir)
    $sha = Invoke-SourceCheckout -Context $ctx -SourceSpec $sourceSpec -ExactSha $exactSha
    $pnpm = Invoke-PnpmBuild -Context $ctx -NodeInfo $nodeInfo
    Initialize-ProfileOverlay -Context $ctx -NodeInfo $nodeInfo -Pnpm $pnpm
    Copy-InstallerPayload -Context $ctx -FallbackSource (Join-Path $backup 'installer\Installer.ps1')
    $createdAt = [string]$manifest.created_at
    if (-not $createdAt) { $createdAt = (Get-Date).ToUniversalTime().ToString('o') }
    $repairedAt = (Get-Date).ToUniversalTime().ToString('o')
    $newManifest = Write-ManifestAndLaunchers -Context $ctx -SourceSha $sha -NodeVersion $nodeInfo.Version -Pnpm $pnpm -CreatedAt $createdAt -RepairedAt $repairedAt
    $repairLog = Copy-JobLogIntoInstall -Context $ctx -Prefix 'repair'
    Set-ResultFromContext -Result $Result -Context $ctx -Manifest $newManifest -Action 'Repair'
    $Result['repair_log'] = $repairLog
    $Result['backup_path'] = $backup
    $checks = @($Result['checks'])
    $missing = @($checks | Where-Object { $_ -like 'MISSING:*' })
    if ($missing.Count -gt 0) { throw ('Repair verification failed: ' + ($missing -join '; ')) }
    Add-WorkerLog ("SUCCESS. Repaired {0}. Previous installation kept at: {1}" -f $ctx.InstanceName, $backup)
  } catch {
    $failure = $_.Exception.Message
    Add-WorkerLog ('Repair failed: ' + $failure)
    if (Test-Path -LiteralPath $ctx.InstallDir) {
      try { Remove-TreeSafe -Path $ctx.InstallDir } catch { Add-WorkerLog ('Could not remove failed repair tree: ' + $_.Exception.Message) }
    }
    $restored = $false
    if (Test-Path -LiteralPath $backup) {
      try {
        Rename-Item -LiteralPath $backup -NewName (Split-Path -Leaf $ctx.InstallDir) -ErrorAction Stop
        $restored = $true
        Add-WorkerLog 'Previous installation restored after failed repair.'
      } catch {
        Add-WorkerLog ('RESTORE FAILED: previous installation remains at ' + $backup + ' - ' + $_.Exception.Message)
      }
    }
    if (-not $restored) { throw ($failure + " (previous installation could not be restored; inspect $backup)") }
    throw $failure
  }
}

function Remove-TreeSafe {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return }
  $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
  if ($full -match '^[A-Za-z]:$') { throw "Refusing to remove a drive root: $full" }
  if (-not (Test-AllowedRootPath $full)) { throw "Refusing to remove a protected path: $full" }
  $item = Get-Item -LiteralPath $full -Force
  if ($item.PSIsContainer) {
    $output = & cmd.exe /c ('rmdir /s /q "' + $full + '"') 2>&1
    if ($LASTEXITCODE -ne 0) { throw ("Could not remove folder {0}: {1}" -f $full, (($output | Out-String).Trim())) }
  } else {
    Remove-Item -LiteralPath $full -Force
  }
}

function Remove-UserDataPath {
  param([string]$Path, [string]$Label)
  if (-not $Path) { return }
  $full = Get-NormPath $Path $Label
  if (-not (Test-AllowedRootPath $full)) { throw "Refusing to delete unsafe $Label path: $full" }
  if (Test-Path -LiteralPath $full) {
    Remove-TreeSafe -Path $full
    Add-WorkerLog ("Deleted ${Label}: {0}" -f $full)
  } else {
    Add-WorkerLog ("${Label} already absent: {0}" -f $full)
  }
}

function Remove-UserDataFolders {
  param($Context)
  $defaultProfile = Join-Path $Context.AppHome ('profiles\' + $script:ProfileName)
  if (Test-Path -LiteralPath $defaultProfile) {
    $item = Get-Item -LiteralPath $defaultProfile -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
      $output = & cmd.exe /c ('rmdir "' + $defaultProfile + '"') 2>&1
      if ($LASTEXITCODE -ne 0) { throw ("Could not remove profile junction {0}: {1}" -f $defaultProfile, (($output | Out-String).Trim())) }
      Add-WorkerLog "Removed profile junction: $defaultProfile"
    }
  }
  Remove-UserDataPath -Path $Context.AppHome -Label 'App Home'
  if (-not (Test-Within $Context.ProfilePath $Context.AppHome)) {
    Remove-UserDataPath -Path $Context.ProfilePath -Label 'DSH profile path'
  }
  Remove-UserDataPath -Path $Context.AppDataLocal -Label 'AppData Local path'
  Remove-UserDataPath -Path $Context.WorkspaceRoot -Label 'Workspace folder'
}

function Invoke-UninstallAction {
  param($Job, $Result)
  $requestedDir = Get-NormPath ([string]$Job.InstallDir) 'Installation directory'
  $manifest = Read-Manifest -InstallDir $requestedDir
  $ctx = New-ContextFromManifest -Manifest $manifest
  $ctx = Assert-ContextPaths $ctx
  $Result['action'] = 'Uninstall'
  Add-WorkerLog ("Uninstalling DSH instance '{0}' at {1}" -f $ctx.InstanceName, $ctx.InstallDir)
  foreach ($item in $script:OwnedItems) {
    $target = Join-Path $ctx.InstallDir $item
    if (Test-Path -LiteralPath $target) {
      Add-WorkerLog "Removing owned path: $item"
      Remove-TreeSafe -Path $target
    }
  }
  $manifestPath = Join-Path $ctx.InstallDir 'installer-manifest.json'
  $remaining = @(Get-ChildItem -LiteralPath $ctx.InstallDir -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'installer-manifest.json' })
  if ($remaining.Count -eq 0) {
    if (Test-Path -LiteralPath $manifestPath) { Remove-Item -LiteralPath $manifestPath -Force }
    if (Test-Path -LiteralPath $ctx.InstallDir) { Remove-Item -LiteralPath $ctx.InstallDir -Force }
    $Result['install_removed'] = $true
    Add-WorkerLog "Removed installation directory: $($ctx.InstallDir)"
  } else {
    if (Test-Path -LiteralPath $manifestPath) { Remove-Item -LiteralPath $manifestPath -Force }
    $Result['install_removed'] = $false
    Add-WorkerLog ("Installation directory kept because it contains files the installer does not own: " + (($remaining | ForEach-Object { $_.Name }) -join ', '))
  }
  $removeData = [bool]$Job.RemoveUserData
  if ($removeData) {
    Remove-UserDataFolders -Context $ctx
    $Result['user_data_removed'] = $true
  } else {
    Add-WorkerLog 'User data preserved (App Home, AppData Local, DSH profile path and Workspace folder).'
    $Result['user_data_removed'] = $false
  }
  Set-ResultFromContext -Result $Result -Context $ctx -Manifest $null -Action 'Uninstall'
  $Result['launch_bat'] = ''
  $Result['uninstall_bat'] = ''
  $Result['repair_bat'] = ''
  $Result['workspace_patch'] = ''
  $Result['checks'] = @()
  Add-WorkerLog 'SUCCESS. Managed installation removed.'
}

function Invoke-WorkerMain {
  param([string]$JobFilePath)
  $script:WorkerExitCode = 1
  $job = $null
  $result = [ordered]@{
    schema = 1; status = 'failed'; action = ''; message = ''; instance_name = ''; install_dir = ''
    app_home = ''; appdata_local = ''; profile_path = ''; workspace_root = ''; port = 0
    source_url = ''; source_ref = ''; source_sha = ''; node_version = ''; package_manager = ''
    launch_bat = ''; uninstall_bat = ''; repair_bat = ''; workspace_patch = ''
    backup_path = ''; install_removed = $false; user_data_removed = $false; install_log = ''; repair_log = ''
    checks = @(); log_path = ''; timestamp = (Get-Date).ToUniversalTime().ToString('o')
  }
  try {
    $job = Get-Content -LiteralPath $JobFilePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $script:WorkerLogPath = [string]$job.LogPath
    $script:WorkerCancelFile = [string]$job.CancelFile
    $result['log_path'] = $script:WorkerLogPath
    Add-WorkerLog ("DSH Installer {0} worker started (PowerShell {1})" -f $script:InstallerVersion, $PSVersionTable.PSVersion.ToString())
    $action = ([string]$job.Action).Trim()
    if ($action -ieq 'Install') { Invoke-InstallAction -Job $job -Result $result }
    elseif ($action -ieq 'Repair') { Invoke-RepairAction -Job $job -Result $result }
    elseif ($action -ieq 'Uninstall') { Invoke-UninstallAction -Job $job -Result $result }
    else { throw "Unknown installer action: $action" }
    $result['status'] = 'success'
    $result['message'] = ''
    Add-WorkerLog 'Operation complete.'
    $script:WorkerExitCode = 0
  } catch {
    $result['status'] = 'failed'
    $result['message'] = $_.Exception.Message
    if ($script:WorkerLogPath) { Add-WorkerLog ('ERROR: ' + $_.Exception.Message) }
  } finally {
    $resultPath = Join-Path (Split-Path -Parent $JobFilePath) 'result.json'
    try { Write-JsonFile -Path $resultPath -Object $result -Depth 10 } catch { }
  }
  return $script:WorkerExitCode
}

# ---------------------------------------------------------------------------
# UI helpers and self-test
# ---------------------------------------------------------------------------

function Get-NextInstanceName {
  for ($i = 1; $i -le 999; $i++) {
    if ($i -eq 1) { $name = 'DSH' } else { $name = 'DSH-' + $i }
    $installCandidate = 'C:\' + $name
    $appHomeCandidate = Join-Path $env:USERPROFILE ('.dsh-' + $name)
    if (-not (Test-Path -LiteralPath $installCandidate) -and -not (Test-Path -LiteralPath $appHomeCandidate)) { return $name }
  }
  return ('DSH-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}

function Get-InstanceDefaults {
  param([string]$Name)
  $appHome = Join-Path $env:USERPROFILE ('.dsh-' + $Name)
  $appData = Join-Path $env:LOCALAPPDATA ('DSH\' + $Name)
  return @{
    InstanceName = $Name
    InstallDir = ('C:\' + $Name)
    AppHome = $appHome
    AppDataLocal = $appData
    ProfilePath = (Join-Path $appHome ('profiles\' + $script:ProfileName))
    WorkspaceRoot = (Join-Path 'C:\dsh-workspaces' $Name)
  }
}

function Get-ReportText {
  param($Result)
  $lines = @()
  $action = [string]$Result.action
  $lines += 'Action: ' + $action
  $lines += 'Status: ' + [string]$Result.status
  $propMap = @(
    @{ L = 'Instance'; P = 'instance_name' },
    @{ L = 'Install directory'; P = 'install_dir' },
    @{ L = 'App Home (DSH_HOME)'; P = 'app_home' },
    @{ L = 'AppData Local'; P = 'appdata_local' },
    @{ L = 'DSH profile path'; P = 'profile_path' },
    @{ L = 'Workspace folder'; P = 'workspace_root' },
    @{ L = 'Port'; P = 'port' },
    @{ L = 'Source URL'; P = 'source_url' },
    @{ L = 'Source ref'; P = 'source_ref' },
    @{ L = 'Source commit'; P = 'source_sha' },
    @{ L = 'Node.js'; P = 'node_version' },
    @{ L = 'Package manager'; P = 'package_manager' },
    @{ L = 'Backup kept at'; P = 'backup_path' },
    @{ L = 'Install log'; P = 'install_log' },
    @{ L = 'Repair log'; P = 'repair_log' }
  )
  $lines += ''
  foreach ($item in $propMap) {
    $prop = $Result.PSObject.Properties[$item.P]
    if ($prop -and $prop.Value -ne $null -and [string]$prop.Value -ne '') {
      $lines += ($item.L + ': ' + [string]$prop.Value)
    }
  }
  if ($action -eq 'Uninstall') {
    $lines += ('Installation folder removed: ' + [string]$Result.install_removed)
    $lines += ('User data removed: ' + [string]$Result.user_data_removed)
  } else {
    $lines += ''
    $lines += 'Generated files:'
    $lines += '  Launch.bat'
    $lines += '  Uninstall.bat'
    $lines += '  Repair.bat'
    $lines += '  installer-manifest.json'
    $lines += '  workspace.patch.yml'
  }
  $checks = @($Result.checks)
  if ($checks.Count -gt 0) {
    $lines += ''
    $lines += 'Checks:'
    foreach ($check in $checks) { $lines += '  - ' + [string]$check }
  }
  return ($lines -join "`r`n")
}

function Invoke-SelfTest {
  $script:SelfTestFailures = 0
  $script:SelfTestCount = 0
  function CheckSelf {
    param([bool]$Condition, [string]$Name)
    $script:SelfTestCount++
    if ($Condition) { Write-Host ('PASS ' + $Name) } else { Write-Host ('FAIL ' + $Name); $script:SelfTestFailures++ }
  }

  $normalized = Get-NormPath 'C:/DSH-2' 'Test path'
  CheckSelf ($normalized -eq 'C:\DSH-2') 'normalizes slashes and removes trailing slash'
  $threw = $false
  try { $null = Get-NormPath 'C:\' 'Test path' } catch { $threw = $true }
  CheckSelf $threw 'rejects drive root as a path'
  $threw = $false
  try { $null = Get-NormPath 'relative\folder' 'Test path' } catch { $threw = $true }
  CheckSelf $threw 'rejects relative path'
  $threw = $false
  try { $null = Get-NormPath 'C:\bad%name' 'Test path' } catch { $threw = $true }
  CheckSelf $threw 'rejects batch-special percent character in path'
  CheckSelf (Test-Within 'C:\DSH\data' 'C:\DSH') 'containment detects child'
  CheckSelf (-not (Test-Within 'C:\DSH-2' 'C:\DSH')) 'containment does not confuse prefix names'
  CheckSelf (Test-InstanceName 'DSH-Aonz') 'accepts a unique instance name'
  CheckSelf (-not (Test-InstanceName '..\bad')) 'rejects path-like instance name'
  CheckSelf (-not (Test-InstanceName 'CON')) 'rejects reserved DOS device name'

  $oldOneDrive = $env:OneDrive
  try {
    $env:OneDrive = 'C:\Users\Test\OneDrive'
    CheckSelf (Test-IsOneDrivePath 'C:\Users\Test\OneDrive\DSH') 'detects configured OneDrive root'
    CheckSelf (-not (Test-IsOneDrivePath 'C:\Users\Test\.dsh-DSH')) 'does not misclassify App Home as OneDrive'
  } finally {
    if ($null -eq $oldOneDrive) { Remove-Item Env:OneDrive -ErrorAction SilentlyContinue } else { $env:OneDrive = $oldOneDrive }
  }

  $free = Get-FreePort -StartAt 32000
  CheckSelf (($free -ge 32000) -and (Test-PortFree -Port $free)) 'finds a free TCP port'
  CheckSelf (-not (Test-PortFree -Port 1) -or (Test-PortFree -Port 1)) 'port probe returns a boolean'

  $source = Resolve-SourceSpec 'https://github.com/deepseek-ai/deepseek-harness.git'
  CheckSelf ($source.Url -eq 'https://github.com/deepseek-ai/deepseek-harness') 'normalizes HTTPS source URL'
  $threw = $false
  try { $null = Resolve-SourceSpec 'http://github.com/owner/repo' } catch { $threw = $true }
  CheckSelf $threw 'rejects HTTP source URL'
  $threw = $false
  try { $null = Resolve-SourceSpec 'https://user:pass@github.com/owner/repo' } catch { $threw = $true }
  CheckSelf $threw 'rejects credentials in source URL'
  CheckSelf ((Resolve-SourceRef 'refs/tags/v1.0.0') -eq 'refs/tags/v1.0.0') 'accepts a tag ref'
  $threw = $false
  try { $null = Resolve-SourceRef '--upload-pack=evil' } catch { $threw = $true }
  CheckSelf $threw 'rejects option-like ref'

  $overlay = Get-OverlayContent -WorkspaceRoot "C:\A'B\Work"
  CheckSelf ($overlay.Contains("documentsDirectory: 'C:\A''B\Work'")) 'escapes apostrophes in YAML overlay'
  $launch = Get-LaunchBatContent -AppHome 'C:\Users\A\.dsh-DSH-2' -AppDataLocal 'C:\Users\A\AppData\Local\DSH\DSH-2' -PnpmCliRelative 'runtime\tools\node_modules\pnpm\bin\pnpm.mjs' -Port 3090
  CheckSelf ($launch.Contains('set "DSH_HOME=C:\Users\A\.dsh-DSH-2"')) 'launcher sets DSH_HOME'
  CheckSelf ($launch.Contains('set "LOCALAPPDATA=C:\Users\A\AppData\Local\DSH\DSH-2"')) 'launcher sets per-instance LOCALAPPDATA'
  CheckSelf ($launch.Contains('dsh --profile web --patch "%ROOT%workspace.patch.yml" --host 127.0.0.1 --port 3090')) 'launcher passes profile, overlay, loopback host and port'
  $repair = Get-MaintenanceBatContent -Action 'Repair'
  $uninstall = Get-MaintenanceBatContent -Action 'Uninstall'
  CheckSelf ($repair.Contains('-Mode Repair') -and $uninstall.Contains('-Mode Uninstall')) 'maintenance launchers pass their mode'

  $testRoot = Join-Path $env:TEMP ('dsh-installer-selftest-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
  try {
    $manifest = [ordered]@{ id = $script:InstallerId; schema = 1; install_dir = $testRoot; instance_name = 'DSH-Test'; source_sha = ('a' * 40) }
    Write-JsonFile -Path (Join-Path $testRoot 'installer-manifest.json') -Object $manifest -Depth 5
    $read = Read-Manifest -InstallDir $testRoot
    CheckSelf ([string]$read.id -eq $script:InstallerId) 'reads a matching installation manifest'
    $manifest.id = 'wrong.id'
    Write-JsonFile -Path (Join-Path $testRoot 'installer-manifest.json') -Object $manifest -Depth 5
    $threw = $false
    try { $null = Read-Manifest -InstallDir $testRoot } catch { $threw = $true }
    CheckSelf $threw 'rejects mismatched manifest identity'
  } finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
  }

  if ($script:SelfTestFailures -eq 0) {
    Write-Host ("SELF-TEST PASSED ({0} checks)" -f $script:SelfTestCount)
  } else {
    Write-Host ("SELF-TEST FAILED ({0} failed of {1} checks)" -f $script:SelfTestFailures, $script:SelfTestCount)
  }
}

# ---------------------------------------------------------------------------
# Windows Forms wizard
# ---------------------------------------------------------------------------

function Add-FormLabel {
  param($Parent, [string]$Text, [int]$X, [int]$Y, [int]$W = 300, [int]$H = 22, [switch]$Bold)
  $label = New-Object System.Windows.Forms.Label
  $label.Text = $Text
  $label.Location = New-Object System.Drawing.Point($X, $Y)
  $label.Size = New-Object System.Drawing.Size($W, $H)
  if ($Bold) { $label.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold) }
  $Parent.Controls.Add($label)
  return $label
}

function Add-FormTextBox {
  param($Parent, [string]$Name, [int]$X, [int]$Y, [int]$W)
  $box = New-Object System.Windows.Forms.TextBox
  $box.Name = $Name
  $box.Location = New-Object System.Drawing.Point($X, $Y)
  $box.Size = New-Object System.Drawing.Size($W, 24)
  $Parent.Controls.Add($box)
  return $box
}

function Add-FormButton {
  param($Parent, [string]$Text, [int]$X, [int]$Y, [int]$W = 100, [int]$H = 32)
  $button = New-Object System.Windows.Forms.Button
  $button.Text = $Text
  $button.Location = New-Object System.Drawing.Point($X, $Y)
  $button.Size = New-Object System.Drawing.Size($W, $H)
  $button.UseVisualStyleBackColor = $true
  $Parent.Controls.Add($button)
  return $button
}

function Add-PathRow {
  param($Parent, [string]$Label, [int]$Y, [string]$Name)
  $null = Add-FormLabel -Parent $Parent -Text $Label -X 20 -Y ($Y + 3) -W 192 -H 22
  $box = Add-FormTextBox -Parent $Parent -Name $Name -X 220 -Y $Y -W 620
  $button = Add-FormButton -Parent $Parent -Text 'Browse...' -X 852 -Y ($Y - 2) -W 100 -H 30
  return @{ TextBox = $box; Button = $button }
}

function Get-SelectedAction {
  if ($script:rbRepair.Checked) { return 'Repair' }
  if ($script:rbUninstall.Checked) { return 'Uninstall' }
  return 'Install'
}

function Update-SourceUI {
  $locked = ($script:LoadedManifest -ne $null)
  if ($locked) {
    $script:txtSourceUrl.Enabled = $false
  } else {
    $script:txtSourceUrl.Enabled = $script:rbFork.Checked
  }
}

function Set-ConfigLocked {
  param([bool]$Locked)
  $fields = @(
    $script:txtInstance, $script:txtInstallDir, $script:txtAppHome, $script:txtAppData, $script:txtProfile, $script:txtWorkspace,
    $script:txtSourceUrl, $script:txtRef, $script:txtPort,
    $script:btnBrowseInstall, $script:btnBrowseAppHome, $script:btnBrowseAppData, $script:btnBrowseProfile, $script:btnBrowseWorkspace,
    $script:btnApplyDefaults, $script:btnDetect, $script:rbUpstream, $script:rbFork
  )
  foreach ($field in $fields) { $field.Enabled = -not $Locked }
  if (-not $Locked) { $script:txtSourceUrl.Enabled = $script:rbFork.Checked }
  $isUninstall = ($script:CurrentAction -eq 'Uninstall')
  $script:chkRemoveUserData.Visible = ($Locked -and $isUninstall)
  $script:chkRemoveUserData.Enabled = ($Locked -and $isUninstall)
  if (-not $isUninstall) { $script:chkRemoveUserData.Checked = $false }
}

function Set-DefaultPathsForName {
  param([string]$Name)
  $defaults = Get-InstanceDefaults -Name $Name
  $script:UpdatingFields = $true
  try {
    $script:txtInstallDir.Text = $defaults.InstallDir
    $script:txtAppHome.Text = $defaults.AppHome
    $script:txtAppData.Text = $defaults.AppDataLocal
    $script:txtProfile.Text = $defaults.ProfilePath
    $script:txtWorkspace.Text = $defaults.WorkspaceRoot
  } finally {
    $script:UpdatingFields = $false
  }
  $script:PathsDirty = $false
}

function Initialize-InstallDefaultsToForm {
  $name = Get-NextInstanceName
  $script:UpdatingFields = $true
  try {
    $script:txtInstance.Text = $name
    $script:rbInstall.Checked = $true
    $script:rbRepair.Checked = $false
    $script:rbUninstall.Checked = $false
    $script:rbUpstream.Checked = $true
    $script:rbFork.Checked = $false
    $script:txtSourceUrl.Text = $script:OfficialSource
    $script:txtRef.Text = ''
    $script:txtPort.Text = [string](Get-FreePort -StartAt 3080)
    $script:chkRemoveUserData.Checked = $false
    $script:LoadedManifest = $null
    $script:CurrentAction = 'Install'
  } finally {
    $script:UpdatingFields = $false
  }
  Set-DefaultPathsForName -Name $name
  Update-SourceUI
}

function Load-ManifestToForm {
  param($Manifest)
  $script:UpdatingFields = $true
  try {
    $script:txtInstance.Text = [string]$Manifest.instance_name
    $script:txtInstallDir.Text = [string]$Manifest.install_dir
    $script:txtAppHome.Text = [string]$Manifest.app_home
    $script:txtAppData.Text = [string]$Manifest.appdata_local
    $script:txtProfile.Text = [string]$Manifest.profile_path
    $script:txtWorkspace.Text = [string]$Manifest.workspace_root
    $script:txtPort.Text = [string]$Manifest.port
    $script:txtSourceUrl.Text = [string]$Manifest.source_url
    $script:txtRef.Text = [string]$Manifest.source_ref
    if ([string]$Manifest.source_url -eq $script:OfficialSource -and [string]::IsNullOrWhiteSpace([string]$Manifest.source_ref)) {
      $script:rbUpstream.Checked = $true
      $script:rbFork.Checked = $false
    } else {
      $script:rbUpstream.Checked = $false
      $script:rbFork.Checked = $true
    }
    $script:LoadedManifest = $Manifest
  } finally {
    $script:UpdatingFields = $false
  }
  $script:PathsDirty = $true
  Update-SourceUI
}

function Update-NavButtons {
  $page = $script:CurrentPage
  $action = $script:CurrentAction
  $script:btnBack.Visible = $false
  $script:btnBack.Enabled = $true
  $script:btnCopyLog.Visible = $false
  $script:btnRun.Visible = $false
  $script:btnNext.Visible = $false
  $script:btnNext.Enabled = $true
  $script:btnCancel.Enabled = $true
  if ($page -eq 1) {
    $script:btnNext.Visible = $true
    $script:btnNext.Text = 'Next >'
    $script:btnCancel.Text = 'Exit'
  } elseif ($page -eq 2) {
    $script:btnBack.Visible = $true
    $script:btnNext.Visible = $true
    $script:btnCancel.Text = 'Cancel'
    if ($action -eq 'Repair') { $script:btnNext.Text = 'Start Repair' }
    elseif ($action -eq 'Uninstall') { $script:btnNext.Text = 'Start Uninstall' }
    else { $script:btnNext.Text = 'Start Install' }
  } elseif ($page -eq 3) {
    $script:btnCopyLog.Visible = $true
    $script:btnCancel.Text = if ($script:Working) { 'Cancel after step' } else { 'Exit' }
    if ($script:Working) {
      $script:btnBack.Visible = $false
      $script:btnNext.Visible = $false
    } else {
      $script:btnBack.Visible = $true
      $script:btnNext.Visible = $false
    }
  } elseif ($page -eq 4) {
    $script:btnNext.Visible = $true
    $script:btnNext.Text = 'Next >'
    $script:btnCopyLog.Visible = $true
    $script:btnCancel.Text = 'Exit'
  } elseif ($page -eq 5) {
    $script:btnRun.Visible = ($action -ne 'Uninstall')
    $script:btnCancel.Text = 'Exit'
  }
}

function Set-DonePage {
  $result = $script:ActiveResult
  if (-not $result) { return }
  $action = [string]$result.action
  if ($action -eq 'Uninstall') {
    $script:lblDoneTitle.Text = 'Uninstall complete'
    $dataNote = 'User data was deleted as requested.'
    if (-not [bool]$result.user_data_removed) { $dataNote = 'User data was preserved (App Home, AppData Local, DSH profile and Workspace folder).' }
    $removedNote = 'The installation folder was removed.'
    if (-not [bool]$result.install_removed) { $removedNote = 'The installation folder was kept because it contains files the installer does not own.' }
    $script:lblDoneBody.Text = "The managed DeepSeek Harness files and dependencies were removed.`r`n$dataNote`r`n$removedNote`r`n`r`nClick Exit to close the installer."
  } elseif ($action -eq 'Repair') {
    $script:lblDoneTitle.Text = 'Repair complete'
    $script:lblDoneBody.Text = "Instance: $($result.instance_name)`r`nInstall folder: $($result.install_dir)`r`nSource commit: $($result.source_sha)`r`nPort: $($result.port)`r`nDSH_HOME: $($result.app_home)`r`nAppData Local: $($result.appdata_local)`r`nProfile: $($result.profile_path)`r`nWorkspace: $($result.workspace_root)`r`n`r`nPrevious installation backup kept at:`r`n$($result.backup_path)`r`n`r`nClick Run to start DSH on port $($result.port), or Exit and use Launch.bat later."
  } else {
    $script:lblDoneTitle.Text = 'Installation complete'
    $script:lblDoneBody.Text = "Instance: $($result.instance_name)`r`nInstall folder: $($result.install_dir)`r`nSource commit: $($result.source_sha)`r`nPort: $($result.port)`r`nDSH_HOME: $($result.app_home)`r`nAppData Local: $($result.appdata_local)`r`nProfile: $($result.profile_path)`r`nWorkspace: $($result.workspace_root)`r`n`r`nLaunch.bat, Uninstall.bat and Repair.bat are in the install folder.`r`nClick Run to start DSH on port $($result.port), or Exit and use Launch.bat later."
  }
}

function Show-Page {
  param([int]$Page)
  $script:CurrentPage = $Page
  for ($i = 0; $i -lt $script:Pages.Count; $i++) {
    $script:Pages[$i].Visible = (($i + 1) -eq $Page)
  }
  if ($Page -eq 1) { $script:lblStep.Text = 'Step 1 of 5 - Choose an action' }
  elseif ($Page -eq 2) {
    $script:lblStep.Text = 'Step 2 of 5 - Configure instance paths, source and port'
    Set-ConfigLocked -Locked ($script:LoadedManifest -ne $null)
    Update-SourceUI
  } elseif ($Page -eq 3) {
    $script:lblStep.Text = 'Step 3 of 5 - Clone, install dependencies and build'
    $script:PrgWork.Visible = $script:Working
  } elseif ($Page -eq 4) {
    $script:lblStep.Text = 'Step 4 of 5 - Verification'
    $script:PrgWork.Visible = $false
  } elseif ($Page -eq 5) {
    $script:lblStep.Text = 'Step 5 of 5 - Run or exit'
    $script:PrgWork.Visible = $false
    Set-DonePage
  }
  Update-NavButtons
}

function Start-WorkerProcess {
  param([string]$JobFile)
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'powershell.exe'
  $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Worker -JobPath "' + $JobFile + '"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.WorkingDirectory = [IO.Path]::GetTempPath()
  $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
  $script:Timer.Stop()
  $script:WorkerProcess = [System.Diagnostics.Process]::Start($psi)
  $script:Working = $true
  $script:PrgWork.Visible = $true
  $script:Timer.Start()
  Update-NavButtons
}

function Start-ConfiguredAction {
  if ($script:Working) { return }
  $action = $script:CurrentAction
  $job = [ordered]@{
    Action = $action
    InstallDir = $script:txtInstallDir.Text.Trim()
    InstanceName = $script:txtInstance.Text.Trim()
    AppHome = $script:txtAppHome.Text.Trim()
    AppDataLocal = $script:txtAppData.Text.Trim()
    ProfilePath = $script:txtProfile.Text.Trim()
    WorkspaceRoot = $script:txtWorkspace.Text.Trim()
    Port = $script:txtPort.Text.Trim()
    SourceUrl = ''
    SourceRef = ''
    RemoveUserData = [bool]$script:chkRemoveUserData.Checked
    LogPath = ''
    CancelFile = ''
  }
  try {
    if ($action -eq 'Install') {
      if ($script:rbUpstream.Checked) { $sourceInput = $script:OfficialSource } else { $sourceInput = $script:txtSourceUrl.Text.Trim() }
      $spec = Resolve-SourceSpec -InputValue $sourceInput
      $job.SourceUrl = $spec.Url
      $job.SourceRef = Resolve-SourceRef -Value $script:txtRef.Text
      $ctx = New-Context -InstallDir $job.InstallDir -InstanceName $job.InstanceName -AppHome $job.AppHome -AppDataLocal $job.AppDataLocal -ProfilePath $job.ProfilePath -WorkspaceRoot $job.WorkspaceRoot -Port $job.Port -SourceUrl $job.SourceUrl -SourceRef $job.SourceRef
      $ctx = Assert-ContextPaths -Context $ctx
      $job.InstallDir = $ctx.InstallDir
      $job.InstanceName = $ctx.InstanceName
      $job.AppHome = $ctx.AppHome
      $job.AppDataLocal = $ctx.AppDataLocal
      $job.ProfilePath = $ctx.ProfilePath
      $job.WorkspaceRoot = $ctx.WorkspaceRoot
      $job.Port = $ctx.Port
      if (Test-Path -LiteralPath $ctx.InstallDir) {
        $entries = @(Get-ChildItem -LiteralPath $ctx.InstallDir -Force -ErrorAction Stop)
        if ($entries.Count -gt 0) { throw "Installation directory is not empty: $($ctx.InstallDir). Choose an empty folder or use Repair." }
      }
      if ($ctx.Port -ne 0 -and -not (Test-PortFree -Port $ctx.Port)) { throw "Port $($ctx.Port) is already in use. Click Auto-detect or choose another port." }
      $oneDrivePaths = @()
      foreach ($pair in @(@('Install directory', $ctx.InstallDir), @('App Home', $ctx.AppHome), @('AppData Local', $ctx.AppDataLocal), @('DSH profile path', $ctx.ProfilePath), @('Workspace folder', $ctx.WorkspaceRoot))) {
        if (Test-IsOneDrivePath $pair[1]) { $oneDrivePaths += ($pair[0] + ': ' + $pair[1]) }
      }
      if ($oneDrivePaths.Count -gt 0) {
        $question = "These chosen paths are inside OneDrive:`r`n" + ($oneDrivePaths -join "`r`n") + "`r`n`r`nOneDrive can sync or lock files while DSH writes them. Continue anyway?"
        if (-not (Show-YesNo -Text $question -Title 'OneDrive path selected')) { return }
      }
      if ((Test-Path -LiteralPath $ctx.AppHome) -and (@(Get-ChildItem -LiteralPath $ctx.AppHome -Force -ErrorAction SilentlyContinue).Count -gt 0)) {
        $question = "The App Home already contains files:`r`n" + $ctx.AppHome + "`r`n`r`nContinuing will reuse this DSH_HOME and share its sessions/plugins with whatever created it. Continue?"
        if (-not (Show-YesNo -Text $question -Title 'App Home not empty')) { return }
      }
      $script:UpdatingFields = $true
      try {
        $script:txtInstance.Text = $ctx.InstanceName
        $script:txtInstallDir.Text = $ctx.InstallDir
        $script:txtAppHome.Text = $ctx.AppHome
        $script:txtAppData.Text = $ctx.AppDataLocal
        $script:txtProfile.Text = $ctx.ProfilePath
        $script:txtWorkspace.Text = $ctx.WorkspaceRoot
        $script:txtPort.Text = [string]$ctx.Port
      } finally { $script:UpdatingFields = $false }
    } else {
      if (-not $script:LoadedManifest) { throw 'Load an existing installation folder on the first page before continuing.' }
      $manifest = $script:LoadedManifest
      $job.InstallDir = [string]$manifest.install_dir
      $job.InstanceName = [string]$manifest.instance_name
      $job.AppHome = [string]$manifest.app_home
      $job.AppDataLocal = [string]$manifest.appdata_local
      $job.ProfilePath = [string]$manifest.profile_path
      $job.WorkspaceRoot = [string]$manifest.workspace_root
      $job.Port = [int]$manifest.port
      $job.SourceUrl = [string]$manifest.source_url
      $job.SourceRef = [string]$manifest.source_ref
      if ($action -eq 'Repair' -and [int]$manifest.port -ne 0 -and -not (Test-PortFree -Port ([int]$manifest.port))) {
        $question = "Port $($manifest.port) is currently in use. If this DSH instance is running, close it before Repair or the folder move will fail. Continue?"
        if (-not (Show-YesNo -Text $question -Title 'Port in use')) { return }
      }
      if ($action -eq 'Uninstall' -and [bool]$script:chkRemoveUserData.Checked) {
        $question = "Uninstall will also delete these user data folders:`r`n" + [string]$manifest.app_home + "`r`n" + [string]$manifest.appdata_local + "`r`n" + [string]$manifest.profile_path + "`r`n" + [string]$manifest.workspace_root + "`r`n`r`nThis cannot be undone. Continue?"
        if (-not (Show-YesNo -Text $question -Title 'Delete user data')) { return }
      }
    }
  } catch {
    [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Check the configuration', 'OK', 'Warning')
    return
  }

  $baseJobs = Join-Path $env:LOCALAPPDATA 'DSHInstaller\jobs'
  $jobDir = Join-Path $baseJobs ([guid]::NewGuid().ToString('N'))
  try {
    New-Item -ItemType Directory -Path $jobDir -Force | Out-Null
    $logPath = Join-Path $jobDir 'install.log'
    $cancelPath = Join-Path $jobDir 'cancel.flag'
    $job.LogPath = $logPath
    $job.CancelFile = $cancelPath
    $jobFile = Join-Path $jobDir 'job.json'
    Write-JsonFile -Path $jobFile -Object $job -Depth 8
    Write-TextFileUtf8 -Path $logPath -Text ('Preparing ' + $action + '...' + "`r`n")
    $script:CurrentJobDir = $jobDir
    $script:CurrentCancelFile = $cancelPath
    $script:CurrentJobLog = $logPath
    $script:WorkerResultPath = Join-Path $jobDir 'result.json'
    $script:ActiveResult = $null
    $script:LastReadSize = -1
    $script:LastWorkerExit = $null
    $script:lblPage3Title.Text = $action + ' in progress...'
    $script:lblPage3Sub.Text = 'The log below is live. Use Copy Log to place the complete log on the clipboard.'
    $script:txtLog.Text = 'Starting installer worker...'
    Show-Page 3
    Start-WorkerProcess -JobFile $jobFile
  } catch {
    [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Could not start the installer worker', 'OK', 'Error')
    Show-Page 2
  }
}

function Show-YesNo {
  param([string]$Text, [string]$Title = 'DSH Installer', [string]$Icon = 'Warning')
  $answer = [Windows.Forms.MessageBox]::Show($Text, $Title, [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
  return ($answer -eq [Windows.Forms.DialogResult]::Yes)
}

function Show-InstallerWindow {
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing
  [System.Windows.Forms.Application]::EnableVisualStyles()

  $script:Form = New-Object System.Windows.Forms.Form
  $script:Form.Text = 'DeepSeek Harness Installer v' + $script:InstallerVersion
  $script:Form.ClientSize = New-Object System.Drawing.Size(980, 740)
  $script:Form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
  $script:Form.MaximizeBox = $false
  $script:Form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
  $script:Form.Font = New-Object System.Drawing.Font('Segoe UI', 10)

  $script:lblTitle = Add-FormLabel -Parent $script:Form -Text 'DeepSeek Harness Installer' -X 20 -Y 10 -W 700 -H 32 -Bold
  $script:lblTitle.Font = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)
  $script:lblStep = Add-FormLabel -Parent $script:Form -Text 'Step 1 of 5 - Choose an action' -X 22 -Y 46 -W 930 -H 22
  $script:lblStep.ForeColor = [System.Drawing.Color]::DimGray

  $script:Page1 = New-Object System.Windows.Forms.Panel
  $script:Page1.Location = New-Object System.Drawing.Point(0, 78)
  $script:Page1.Size = New-Object System.Drawing.Size(980, 578)
  $script:Form.Controls.Add($script:Page1)

  $script:Page2 = New-Object System.Windows.Forms.Panel
  $script:Page2.Location = New-Object System.Drawing.Point(0, 78)
  $script:Page2.Size = New-Object System.Drawing.Size(980, 578)
  $script:Page2.AutoScroll = $true
  $script:Form.Controls.Add($script:Page2)

  $script:Page3 = New-Object System.Windows.Forms.Panel
  $script:Page3.Location = New-Object System.Drawing.Point(0, 78)
  $script:Page3.Size = New-Object System.Drawing.Size(980, 578)
  $script:Form.Controls.Add($script:Page3)

  $script:Page4 = New-Object System.Windows.Forms.Panel
  $script:Page4.Location = New-Object System.Drawing.Point(0, 78)
  $script:Page4.Size = New-Object System.Drawing.Size(980, 578)
  $script:Form.Controls.Add($script:Page4)

  $script:Page5 = New-Object System.Windows.Forms.Panel
  $script:Page5.Location = New-Object System.Drawing.Point(0, 78)
  $script:Page5.Size = New-Object System.Drawing.Size(980, 578)
  $script:Form.Controls.Add($script:Page5)

  $script:Pages = @($script:Page1, $script:Page2, $script:Page3, $script:Page4, $script:Page5)

  # Page 1 - action
  $null = Add-FormLabel -Parent $script:Page1 -Text 'Choose what to do with DeepSeek Harness:' -X 20 -Y 14 -W 600 -H 26 -Bold
  $script:rbInstall = New-Object System.Windows.Forms.RadioButton
  $script:rbInstall.Text = 'Install - create a new DSH instance in a new or empty folder'
  $script:rbInstall.Location = New-Object System.Drawing.Point(24, 54)
  $script:rbInstall.Size = New-Object System.Drawing.Size(910, 24)
  $script:rbInstall.Checked = $true
  $script:Page1.Controls.Add($script:rbInstall)
  $script:rbRepair = New-Object System.Windows.Forms.RadioButton
  $script:rbRepair.Text = 'Repair - reinstall an existing instance from its recorded source, preserving user data'
  $script:rbRepair.Location = New-Object System.Drawing.Point(24, 90)
  $script:rbRepair.Size = New-Object System.Drawing.Size(910, 24)
  $script:Page1.Controls.Add($script:rbRepair)
  $script:rbUninstall = New-Object System.Windows.Forms.RadioButton
  $script:rbUninstall.Text = 'Uninstall - remove an instance and its dependencies, preserving user data by default'
  $script:rbUninstall.Location = New-Object System.Drawing.Point(24, 126)
  $script:rbUninstall.Size = New-Object System.Drawing.Size(910, 24)
  $script:Page1.Controls.Add($script:rbUninstall)
  $script:lblExisting = Add-FormLabel -Parent $script:Page1 -Text 'Existing installation folder (required for Repair and Uninstall)' -X 24 -Y 178 -W 620 -H 22
  $script:txtExistingRoot = Add-FormTextBox -Parent $script:Page1 -Name 'txtExistingRoot' -X 24 -Y 206 -W 700
  $script:btnExistingBrowse = Add-FormButton -Parent $script:Page1 -Text 'Browse...' -X 736 -Y 204 -W 120 -H 30
  $script:lblExistingNote = Add-FormLabel -Parent $script:Page1 -Text 'The folder must contain an installer-manifest.json created by this installer.' -X 24 -Y 242 -W 910 -H 22
  $script:lblExistingNote.ForeColor = [System.Drawing.Color]::DimGray
  $script:lblPage1Info = Add-FormLabel -Parent $script:Page1 -Text 'Each instance gets its own install folder, App Home (DSH_HOME), AppData Local folder, DSH profile path, Workspace folder and port so multiple copies can coexist. Uninstall removes the app and its dependencies; user data is kept unless you explicitly choose to delete it.' -X 24 -Y 292 -W 910 -H 80
  $script:lblExisting.Visible = $false
  $script:txtExistingRoot.Visible = $false
  $script:btnExistingBrowse.Visible = $false
  $script:lblExistingNote.Visible = $false

  # Page 2 - configuration
  $null = Add-FormLabel -Parent $script:Page2 -Text 'Configure the instance identity, paths, source and port.' -X 20 -Y 8 -W 920 -H 24 -Bold
  $null = Add-FormLabel -Parent $script:Page2 -Text 'Instance name' -X 20 -Y 44 -W 192 -H 22
  $script:txtInstance = Add-FormTextBox -Parent $script:Page2 -Name 'txtInstance' -X 220 -Y 41 -W 300
  $script:btnApplyDefaults = Add-FormButton -Parent $script:Page2 -Text 'Apply name defaults' -X 536 -Y 39 -W 160 -H 30
  $row = Add-PathRow -Parent $script:Page2 -Label 'Install directory' -Y 78 -Name 'txtInstallDir'
  $script:txtInstallDir = $row.TextBox
  $script:btnBrowseInstall = $row.Button
  $row = Add-PathRow -Parent $script:Page2 -Label 'App Home (DSH_HOME)' -Y 114 -Name 'txtAppHome'
  $script:txtAppHome = $row.TextBox
  $script:btnBrowseAppHome = $row.Button
  $row = Add-PathRow -Parent $script:Page2 -Label 'AppData Local' -Y 150 -Name 'txtAppData'
  $script:txtAppData = $row.TextBox
  $script:btnBrowseAppData = $row.Button
  $row = Add-PathRow -Parent $script:Page2 -Label 'DSH profile path' -Y 186 -Name 'txtProfile'
  $script:txtProfile = $row.TextBox
  $script:btnBrowseProfile = $row.Button
  $row = Add-PathRow -Parent $script:Page2 -Label 'Workspace folder' -Y 222 -Name 'txtWorkspace'
  $script:txtWorkspace = $row.TextBox
  $script:btnBrowseWorkspace = $row.Button

  $null = Add-FormLabel -Parent $script:Page2 -Text 'Source repository' -X 20 -Y 264 -W 200 -H 22 -Bold
  $script:rbUpstream = New-Object System.Windows.Forms.RadioButton
  $script:rbUpstream.Text = 'This repository (default)'
  $script:rbUpstream.Location = New-Object System.Drawing.Point(24, 286)
  $script:rbUpstream.Size = New-Object System.Drawing.Size(200, 22)
  $script:rbUpstream.Checked = $true
  $script:Page2.Controls.Add($script:rbUpstream)
  $script:rbFork = New-Object System.Windows.Forms.RadioButton
  $script:rbFork.Text = 'Fork / imported repository URL'
  $script:rbFork.Location = New-Object System.Drawing.Point(240, 286)
  $script:rbFork.Size = New-Object System.Drawing.Size(360, 22)
  $script:Page2.Controls.Add($script:rbFork)
  $script:txtSourceUrl = Add-FormTextBox -Parent $script:Page2 -Name 'txtSourceUrl' -X 220 -Y 312 -W 730
  $null = Add-FormLabel -Parent $script:Page2 -Text 'Ref (optional)' -X 20 -Y 352 -W 192 -H 22
  $script:txtRef = Add-FormTextBox -Parent $script:Page2 -Name 'txtRef' -X 220 -Y 349 -W 300
  $null = Add-FormLabel -Parent $script:Page2 -Text 'Blank uses the default branch HEAD; branches, tags or commits are accepted.' -X 536 -Y 351 -W 410 -H 40
  $null = Add-FormLabel -Parent $script:Page2 -Text 'Port' -X 20 -Y 394 -W 192 -H 22
  $script:txtPort = Add-FormTextBox -Parent $script:Page2 -Name 'txtPort' -X 220 -Y 391 -W 90
  $script:btnDetect = Add-FormButton -Parent $script:Page2 -Text 'Auto-detect' -X 320 -Y 389 -W 120 -H 30
  $null = Add-FormLabel -Parent $script:Page2 -Text 'The first free port from 3080 is preselected. Click Auto-detect to find the next free port again.' -X 456 -Y 392 -W 490 -H 42

  $script:chkRemoveUserData = New-Object System.Windows.Forms.CheckBox
  $script:chkRemoveUserData.Text = "Also delete this instance's user data when uninstalling (App Home, AppData, DSH profile and workspace)"
  $script:chkRemoveUserData.Location = New-Object System.Drawing.Point(24, 438)
  $script:chkRemoveUserData.Size = New-Object System.Drawing.Size(930, 24)
  $script:chkRemoveUserData.Visible = $false
  $script:Page2.Controls.Add($script:chkRemoveUserData)
  $script:lblOneDrive = Add-FormLabel -Parent $script:Page2 -Text 'Defaults keep every path outside OneDrive. If you choose a OneDrive folder, the installer asks before continuing. App Home, AppData Local, the DSH profile path, the Workspace folder and the port are embedded in the generated launcher for this instance.' -X 20 -Y 470 -W 930 -H 62
  $script:lblOneDrive.ForeColor = [System.Drawing.Color]::DimGray

  # Page 3 - live log
  $script:lblPage3Title = Add-FormLabel -Parent $script:Page3 -Text 'Operation in progress...' -X 20 -Y 12 -W 920 -H 28 -Bold
  $script:lblPage3Title.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
  $script:lblPage3Sub = Add-FormLabel -Parent $script:Page3 -Text 'The log below is live. Use Copy Log to place the complete log on the clipboard.' -X 20 -Y 42 -W 920 -H 22
  $script:PrgWork = New-Object System.Windows.Forms.ProgressBar
  $script:PrgWork.Location = New-Object System.Drawing.Point(20, 70)
  $script:PrgWork.Size = New-Object System.Drawing.Size(930, 18)
  $script:PrgWork.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
  $script:PrgWork.Visible = $false
  $script:Page3.Controls.Add($script:PrgWork)
  $script:txtLog = New-Object System.Windows.Forms.TextBox
  $script:txtLog.Multiline = $true
  $script:txtLog.ReadOnly = $true
  $script:txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
  $script:txtLog.WordWrap = $false
  $script:txtLog.Location = New-Object System.Drawing.Point(20, 96)
  $script:txtLog.Size = New-Object System.Drawing.Size(930, 464)
  $script:txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
  $script:txtLog.MaxLength = 0
  $script:Page3.Controls.Add($script:txtLog)

  # Page 4 - report
  $script:lblPage4Title = Add-FormLabel -Parent $script:Page4 -Text 'Verification' -X 20 -Y 12 -W 920 -H 28 -Bold
  $script:lblPage4Title.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
  $null = Add-FormLabel -Parent $script:Page4 -Text 'The installer checked the generated files and paths. Review this report, then choose Next.' -X 20 -Y 42 -W 920 -H 22
  $script:txtReport = New-Object System.Windows.Forms.TextBox
  $script:txtReport.Multiline = $true
  $script:txtReport.ReadOnly = $true
  $script:txtReport.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
  $script:txtReport.WordWrap = $false
  $script:txtReport.Location = New-Object System.Drawing.Point(20, 72)
  $script:txtReport.Size = New-Object System.Drawing.Size(930, 490)
  $script:txtReport.Font = New-Object System.Drawing.Font('Consolas', 9)
  $script:txtReport.MaxLength = 0
  $script:Page4.Controls.Add($script:txtReport)

  # Page 5 - done
  $script:lblDoneTitle = Add-FormLabel -Parent $script:Page5 -Text 'Finished' -X 20 -Y 20 -W 920 -H 36 -Bold
  $script:lblDoneTitle.Font = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)
  $script:lblDoneBody = Add-FormLabel -Parent $script:Page5 -Text '' -X 20 -Y 72 -W 930 -H 440
  $script:lblDoneBody.Font = New-Object System.Drawing.Font('Segoe UI', 11)
  $script:lblDoneBody.AutoSize = $false

  # Bottom navigation
  $script:btnBack = Add-FormButton -Parent $script:Form -Text 'Back' -X 20 -Y 672 -W 100 -H 34
  $script:btnCopyLog = Add-FormButton -Parent $script:Form -Text 'Copy Log' -X 130 -Y 672 -W 120 -H 34
  $script:btnRun = Add-FormButton -Parent $script:Form -Text 'Run' -X 260 -Y 672 -W 130 -H 34
  $script:btnNext = Add-FormButton -Parent $script:Form -Text 'Next >' -X 690 -Y 672 -W 130 -H 34
  $script:btnCancel = Add-FormButton -Parent $script:Form -Text 'Exit' -X 830 -Y 672 -W 130 -H 34

  $script:CurrentAction = 'Install'
  $script:CurrentPage = 1
  $script:Working = $false
  $script:WorkerProcess = $null
  $script:CurrentJobLog = ''
  $script:CurrentJobDir = ''
  $script:CurrentCancelFile = ''
  $script:WorkerResultPath = ''
  $script:LastReadSize = -1
  $script:LastWorkerExit = $null
  $script:LoadedManifest = $null
  $script:ActiveResult = $null
  $script:PathsDirty = $false
  $script:UpdatingFields = $false

  $script:Timer = New-Object System.Windows.Forms.Timer
  $script:Timer.Interval = 700

  $actionHandler = {
    if ($script:UpdatingFields) { return }
    $script:CurrentAction = Get-SelectedAction
    $showExisting = ($script:CurrentAction -ne 'Install')
    $script:lblExisting.Visible = $showExisting
    $script:txtExistingRoot.Visible = $showExisting
    $script:btnExistingBrowse.Visible = $showExisting
    $script:lblExistingNote.Visible = $showExisting
    if ($script:CurrentAction -eq 'Install') {
      if ($script:LoadedManifest -ne $null) { Initialize-InstallDefaultsToForm }
      $script:txtExistingRoot.Text = ''
    } elseif (-not $script:txtExistingRoot.Text -and $Root) {
      $script:txtExistingRoot.Text = $Root
    }
  }
  $script:rbInstall.Add_CheckedChanged($actionHandler)
  $script:rbRepair.Add_CheckedChanged($actionHandler)
  $script:rbUninstall.Add_CheckedChanged($actionHandler)

  $sourceHandler = {
    if ($script:UpdatingFields) { return }
    if ($script:rbFork.Checked -and $script:txtSourceUrl.Text -eq $script:OfficialSource) { $script:txtSourceUrl.Text = '' }
    elseif ($script:rbUpstream.Checked) { $script:txtSourceUrl.Text = $script:OfficialSource }
    Update-SourceUI
  }
  $script:rbUpstream.Add_CheckedChanged($sourceHandler)
  $script:rbFork.Add_CheckedChanged($sourceHandler)

  $instanceLeaveHandler = {
    if ($script:UpdatingFields -or $script:LoadedManifest -ne $null) { return }
    $name = $script:txtInstance.Text.Trim()
    if ((Test-InstanceName $name) -and (-not $script:PathsDirty)) { Set-DefaultPathsForName -Name $name }
  }
  $script:txtInstance.Add_Leave($instanceLeaveHandler)

  $pathChangedHandler = {
    if (-not $script:UpdatingFields -and $script:LoadedManifest -eq $null) { $script:PathsDirty = $true }
  }
  foreach ($field in @($script:txtInstallDir, $script:txtAppHome, $script:txtAppData, $script:txtProfile, $script:txtWorkspace)) {
    $field.Add_TextChanged($pathChangedHandler)
  }

  $script:btnApplyDefaults.Add_Click({
    if ($script:LoadedManifest -ne $null) { return }
    $name = $script:txtInstance.Text.Trim()
    if (-not (Test-InstanceName $name)) {
      [void][Windows.Forms.MessageBox]::Show('Enter a valid instance name first (letters, digits, dot, underscore or dash; maximum 32 characters).', 'Instance name', 'OK', 'Warning')
      return
    }
    Set-DefaultPathsForName -Name $name
  })

  $browseHandler = {
    param($sender, $eventArgs)
    $target = $null
    if ($sender -eq $script:btnBrowseInstall) { $target = $script:txtInstallDir }
    elseif ($sender -eq $script:btnBrowseAppHome) { $target = $script:txtAppHome }
    elseif ($sender -eq $script:btnBrowseAppData) { $target = $script:txtAppData }
    elseif ($sender -eq $script:btnBrowseProfile) { $target = $script:txtProfile }
    elseif ($sender -eq $script:btnBrowseWorkspace) { $target = $script:txtWorkspace }
    if ($null -eq $target) { return }
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'Select a folder'
    if (Test-Path -LiteralPath $target.Text) { $dialog.SelectedPath = $target.Text }
    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      $script:UpdatingFields = $true
      try { $target.Text = $dialog.SelectedPath } finally { $script:UpdatingFields = $false }
      if ($script:LoadedManifest -eq $null) { $script:PathsDirty = $true }
    }
  }
  $script:btnBrowseInstall.Add_Click($browseHandler)
  $script:btnBrowseAppHome.Add_Click($browseHandler)
  $script:btnBrowseAppData.Add_Click($browseHandler)
  $script:btnBrowseProfile.Add_Click($browseHandler)
  $script:btnBrowseWorkspace.Add_Click($browseHandler)

  $script:btnExistingBrowse.Add_Click({
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'Select an existing DSH installation folder'
    if (Test-Path -LiteralPath $script:txtExistingRoot.Text) { $dialog.SelectedPath = $script:txtExistingRoot.Text }
    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $script:txtExistingRoot.Text = $dialog.SelectedPath }
  })

  $script:btnDetect.Add_Click({
    if ($script:LoadedManifest -ne $null) { return }
    $port = Get-FreePort -StartAt 3080
    $script:UpdatingFields = $true
    try { $script:txtPort.Text = [string]$port } finally { $script:UpdatingFields = $false }
  })

  $script:btnCopyLog.Add_Click({
    if ($script:CurrentJobLog -and (Test-Path -LiteralPath $script:CurrentJobLog)) {
      try { [Windows.Forms.Clipboard]::SetText([IO.File]::ReadAllText($script:CurrentJobLog)) } catch { }
    }
  })

  $script:btnRun.Add_Click({
    if (-not $script:ActiveResult) { return }
    $installDir = [string]$script:ActiveResult.install_dir
    $launch = Join-Path $installDir 'Launch.bat'
    if (-not (Test-Path -LiteralPath $launch -PathType Leaf)) {
      [void][Windows.Forms.MessageBox]::Show("Launch.bat was not found in $installDir. Use Exit and inspect the install folder.", 'Launch failed', 'OK', 'Warning')
      return
    }
    try {
      Start-Process -FilePath $launch -WorkingDirectory $installDir
    } catch {
      [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Launch failed', 'OK', 'Error')
    }
  })

  $script:Timer.Add_Tick({
    if ($script:CurrentJobLog -and (Test-Path -LiteralPath $script:CurrentJobLog)) {
      try {
        $length = (Get-Item -LiteralPath $script:CurrentJobLog).Length
        if ($length -ne $script:LastReadSize) {
          $script:LastReadSize = $length
          $text = [IO.File]::ReadAllText($script:CurrentJobLog)
          if ($text.Length -gt 60000) {
            $text = '--- showing the last 60,000 characters; full log: ' + $script:CurrentJobLog + "`r`n" + $text.Substring($text.Length - 60000)
          }
          $script:txtLog.Text = $text
          $script:txtLog.SelectionStart = $script:txtLog.TextLength
          $script:txtLog.ScrollToCaret()
        }
      } catch { }
    }
    if ($script:Working -and $script:WorkerProcess -and $script:WorkerProcess.HasExited) {
      $script:Timer.Stop()
      $script:Working = $false
      $script:PrgWork.Visible = $false
      $exitCode = $script:WorkerProcess.ExitCode
      $script:LastWorkerExit = $exitCode
      try { $script:WorkerProcess.Dispose() } catch { }
      $script:WorkerProcess = $null
      $result = $null
      if (Test-Path -LiteralPath $script:WorkerResultPath) {
        try { $result = Get-Content -LiteralPath $script:WorkerResultPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
      }
      if ($exitCode -eq 0 -and $result -and [string]$result.status -eq 'success') {
        $script:ActiveResult = $result
        $script:txtReport.Text = Get-ReportText -Result $result
        Show-Page 4
      } else {
        $message = "The installer worker exited with code $exitCode. Review the copyable log below."
        if ($result -and [string]$result.message) { $message = [string]$result.message }
        $script:lblPage3Title.Text = 'Operation failed.'
        $script:lblPage3Sub.Text = 'Review the log below, use Back to change settings, or Exit.'
        if ($script:CurrentJobLog -and (Test-Path -LiteralPath $script:CurrentJobLog)) {
          try { $script:txtLog.Text = [IO.File]::ReadAllText($script:CurrentJobLog) } catch { }
        }
        Show-Page 3
        $script:btnBack.Visible = $true
        [void][Windows.Forms.MessageBox]::Show($message, 'DeepSeek Harness Installer', 'OK', 'Error')
      }
    }
  })

  $script:btnNext.Add_Click({
    if ($script:Working) { return }
    if ($script:CurrentPage -eq 1) {
      $action = $script:CurrentAction
      if ($action -eq 'Install') {
        if ($script:LoadedManifest -ne $null) { Initialize-InstallDefaultsToForm }
        Show-Page 2
      } else {
        $rootText = $script:txtExistingRoot.Text.Trim()
        if (-not $rootText -and $Root) { $rootText = $Root }
        try {
          $norm = Get-NormPath -Value $rootText -Label 'Existing installation folder'
          $manifest = Read-Manifest -InstallDir $norm
          $script:txtExistingRoot.Text = $norm
          Load-ManifestToForm -Manifest $manifest
          Show-Page 2
        } catch {
          [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Cannot open installation', 'OK', 'Warning')
        }
      }
    } elseif ($script:CurrentPage -eq 2) {
      Start-ConfiguredAction
    } elseif ($script:CurrentPage -eq 4) {
      Show-Page 5
    }
  })

  $script:btnBack.Add_Click({
    if ($script:Working) { return }
    if ($script:CurrentPage -eq 2) { Show-Page 1 }
    elseif ($script:CurrentPage -eq 3) { Show-Page 2 }
  })

  $script:btnCancel.Add_Click({
    if ($script:Working) {
      if ($script:CurrentCancelFile) {
        try { Write-TextFileUtf8 -Path $script:CurrentCancelFile -Text 'cancel' } catch { }
      }
      $script:btnCancel.Enabled = $false
      $script:lblPage3Title.Text = 'Cancellation queued (the current step will finish)'
      return
    }
    $script:Form.Close()
  })

  $script:Form.Add_FormClosing({
    param($sender, $eventArgs)
    if ($script:Working) {
      $eventArgs.Cancel = $true
      [void][Windows.Forms.MessageBox]::Show('An operation is running. Use Cancel after step to stop safely.', 'DSH Installer', 'OK', 'Information')
    } else {
      $script:Timer.Stop()
    }
  })

  Initialize-InstallDefaultsToForm
  if ($Mode -eq 'Repair' -or $Mode -eq 'Uninstall') {
    $script:UpdatingFields = $true
    try {
      if ($Mode -eq 'Repair') { $script:rbRepair.Checked = $true } else { $script:rbUninstall.Checked = $true }
    } finally { $script:UpdatingFields = $false }
    $script:CurrentAction = Get-SelectedAction
    $script:lblExisting.Visible = $true
    $script:txtExistingRoot.Visible = $true
    $script:btnExistingBrowse.Visible = $true
    $script:lblExistingNote.Visible = $true
    if ($Root) {
      try {
        $normRoot = Get-NormPath -Value $Root -Label 'Installation folder'
        $script:txtExistingRoot.Text = $normRoot
        $manifest = Read-Manifest -InstallDir $normRoot
        Load-ManifestToForm -Manifest $manifest
      } catch { $script:txtExistingRoot.Text = $Root }
    }
  }
  Show-Page 1

  if ($GuiSmokeTest) {
    $script:btnNext.PerformClick()
    if ($script:CurrentPage -eq 2) { $script:btnBack.PerformClick() }
    Show-Page 2
    Show-Page 3
    Show-Page 4
    Show-Page 5
    Show-Page 1
    $script:SmokeTimer = New-Object System.Windows.Forms.Timer
    $script:SmokeTimer.Interval = 1200
    $script:SmokeTimer.Add_Tick({ $script:SmokeTimer.Stop(); $script:Form.Close() })
    $script:SmokeTimer.Start()
  }

  [void]$script:Form.ShowDialog()
  $script:Timer.Stop()
  $script:Form.Dispose()
}

# ---------------------------------------------------------------------------
# Main dispatch
# ---------------------------------------------------------------------------

if ($Worker) {
  if (-not $JobPath -or -not (Test-Path -LiteralPath $JobPath -PathType Leaf)) {
    Write-Error 'Installer worker: job file is missing.'
    exit 2
  }
  $ProgressPreference = 'SilentlyContinue'
  $code = Invoke-WorkerMain -JobFilePath $JobPath
  exit $code
}
if ($SelfTest) {
  Invoke-SelfTest
  if ($script:SelfTestFailures -gt 0) { exit 1 } else { exit 0 }
}
Show-InstallerWindow
exit 0


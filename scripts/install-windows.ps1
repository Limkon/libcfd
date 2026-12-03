#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Installs or removes the libcfd.exe Windows named-tunnel connector.

.DESCRIPTION
    install-windows.ps1 is the libcfd.exe counterpart of `cloudflared service install`:

      * copies libcfd.exe to the install directory (default: Program Files\libcfd)
      * stores the connector token in a UTF-8 (no BOM) text file that only SYSTEM
        and Administrators can read
      * registers a scheduled task (default: libcfd-tunnel) that starts the
        connector at system boot as SYSTEM, with automatic restart on failure
      * starts the connector immediately unless -NoStart is given

    Run from an elevated 64-bit PowerShell. The token never appears on a
    command line or in shell history; only the token file path is passed to
    the executable.

.PARAMETER ExePath
    Path to the libcfd.exe to install (download it from the
    libcfd-windows-x64 artifact of the Windows CLI workflow).

.PARAMETER Token
    Connector token string (starts with eyJ). Alternative to -TokenFile.

.PARAMETER TokenFile
    Path to an existing text file containing the connector token.
    Provide either -Token or -TokenFile, not both.

.PARAMETER Origin
    Local HTTP origin that tunnel traffic is forwarded to.
    Must be an http:// URL (the CLI does not accept https origins).
    Default: http://127.0.0.1:8080

.PARAMETER InstallDir
    Installation directory. Default: Program Files\libcfd

.PARAMETER TaskName
    Name of the scheduled task. Default: libcfd-tunnel

.PARAMETER NoStart
    Register the task but do not start the connector immediately.

.PARAMETER Uninstall
    Remove the scheduled task and delete the installation directory.

.EXAMPLE
    .\install-windows.ps1 -ExePath .\libcfd.exe -TokenFile .\tunnel-token.txt

.EXAMPLE
    .\install-windows.ps1 -ExePath .\libcfd.exe -Token 'eyJhIjoi...' -Origin http://127.0.0.1:3000

.EXAMPLE
    .\install-windows.ps1 -Uninstall
#>
[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Install')]
    [string]$ExePath,

    [Parameter(ParameterSetName = 'Install')]
    [string]$Token,

    [Parameter(ParameterSetName = 'Install')]
    [string]$TokenFile,

    [Parameter(ParameterSetName = 'Install')]
    [string]$Origin = 'http://127.0.0.1:8080',

    [Parameter(ParameterSetName = 'Install')]
    [switch]$NoStart,

    [Parameter(Mandatory = $true, ParameterSetName = 'Uninstall')]
    [switch]$Uninstall,

    [string]$InstallDir = (Join-Path $env:ProgramFiles 'libcfd'),

    [string]$TaskName = 'libcfd-tunnel'
)

$ErrorActionPreference = 'Stop'

# Normalize once so the scheduled task always gets an absolute executable path.
$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
$exeTarget = Join-Path $InstallDir 'libcfd.exe'
$tokenTarget = Join-Path $InstallDir 'tunnel-token.txt'

function Write-Step {
    param([string]$Message)
    Write-Host "[libcfd] $Message" -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# Uninstall
# ---------------------------------------------------------------------------
if ($PSCmdlet.ParameterSetName -eq 'Uninstall') {
    Write-Step "Removing scheduled task '$TaskName' (if present)"
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Step "Task '$TaskName' removed"
    }

    if (Test-Path -LiteralPath $InstallDir) {
        $installPattern = Join-Path $InstallDir '*'
        Get-Process -Name 'libcfd' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ($_.Path -like $installPattern) } |
            Stop-Process -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Step "Removed $InstallDir"
    }
    else {
        Write-Step "Install directory not found: $InstallDir"
    }

    Write-Step 'Uninstall complete.'
    return
}

# ---------------------------------------------------------------------------
# Install: validate inputs
# ---------------------------------------------------------------------------
if ($Token -and $TokenFile) {
    throw 'Provide either -Token or -TokenFile, not both.'
}
if (-not $Token -and -not $TokenFile) {
    throw 'Provide the connector token with -Token <string> or -TokenFile <path>.'
}
if ($Origin -notmatch '^http://\S+$') {
    throw "-Origin must be a single http:// URL without spaces (got: '$Origin'). The CLI does not accept https origins."
}
if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
    throw "libcfd.exe not found: $ExePath"
}
$sourceExe = (Resolve-Path -LiteralPath $ExePath).Path

# ---------------------------------------------------------------------------
# Install: token content (normalize: strip BUT and all whitespace)
# ---------------------------------------------------------------------------
if ($TokenFile) {
    if (-not (Test-Path -LiteralPath $TokenFile -PathType Leaf)) {
        throw "Token file not found: $TokenFile"
    }
    $tokenContent = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $TokenFile).Path)
}
else {
    $tokenContent = $Token
}
# Remove a leading UTF-8 BOM (U+FEFF) and every whitespace character.
$tokenContent = ($tokenContent -replace '^\uFEFF', '') -replace '\s', ''
if (-not $tokenContent) {
    throw 'Token is empty after normalization.'
}
if ($tokenContent -notlike 'eyJ*') {
    Write-Warning 'Token does not start with "eyJ". Double-check that it is a Cloudflare connector token.'
}

# ---------------------------------------------------------------------------
# Install: files
# ---------------------------------------------------------------------------
Write-Step "Installing to $InstallDir"
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
$exeTargetFull = [System.IO.Path]::GetFullPath($exeTarget)
if ($sourceExe.Equals($exeTargetFull, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Step "Executable already in place: $exeTarget"
}
else {
    Copy-Item -LiteralPath $sourceExe -Destination $exeTarget -Force
}

# Write the token without a BOM; the CLI reads it as UTF-8 and trims it.
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($tokenTarget, $tokenContent, $utf8NoBom)

# Restrict the token file to SYSTEM and Administrators only.
& icacls.exe $tokenTarget /inheritance:r /grant:r '*S-1-5-32-544:(F)' '*S-1-5-18:(F)' | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "icacls failed with exit code $LASTEXITCODE; secure the token file manually before use."
}
Write-Step "Token stored at $tokenTarget (readable by SYSTEM and Administrators only)"

# ---------------------------------------------------------------------------
# Install: scheduled task (console app, so a task instead of a Windows service)
# ---------------------------------------------------------------------------
$argument = '--token-file "{0}" --origin {1}' -f $tokenTarget, $Origin
$action = New-ScheduledTaskAction -Execute $exeTarget -Argument $argument -WorkingDirectory $InstallDir
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -Hidden
Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings `
    -Description 'libcfd named-tunnel connector (HTTP/2 to the Cloudflare edge)' `
    -Force | Out-Null
Write-Step "Scheduled task '$TaskName' registered (starts at system boot as SYSTEM)"

# ---------------------------------------------------------------------------
# Install: start and verify
# ---------------------------------------------------------------------------
if ($NoStart) {
    Write-Step 'Installed (not started, -NoStart given).'
    Write-Host "Start it with:  Start-ScheduledTask -TaskName '$TaskName'"
    return
}

Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 3

$state = (Get-ScheduledTask -TaskName $TaskName).State
$info = Get-ScheduledTask -TaskName $TaskName | Get-ScheduledTaskInfo
if ($state -eq 'Running') {
    Write-Step 'Connector is running.'
}
else {
    $code = $info.LastTaskResult
    Write-Warning "Task state is '$state' instead of 'Running'. LastTaskResult=$code (0x$('{0:X8}' -f $code))."
    Write-Warning 'Run the connector interactively to see the error:'
    Write-Warning "  $exeTarget --token-file `"$tokenTarget`" --origin $Origin"
}

Write-Host ''
Write-Host 'Summary' -ForegroundColor Green
Write-Host "  Executable : $exeTarget"
Write-Host "  Token file : $tokenTarget"
Write-Host "  Origin     : $Origin"
Write-Host "  Task       : $TaskName (at startup, restarts up to 3 times)"
Write-Host "  Logs       : run manually with RUST_LOG=debug to see tracing output"
Write-Host "  Uninstall  : .\install-windows.ps1 -Uninstall"

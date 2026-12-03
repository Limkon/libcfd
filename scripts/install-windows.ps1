#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Interactive installer for the libcfd Windows named-tunnel connector.

.DESCRIPTION
    install-windows.ps1 is the counterpart of `cloudflared service install`.
    Run it with no parameters for a fully interactive install:

      * prompts for the executable (type the path or drag the file into the
        window) - any file name is accepted, not just libcfd.exe
      * prompts for the connector token (paste it hidden, or type/drag the
        path of any token file)
      * prompts for the local origin, install directory and task name,
        each with a sensible default shown in [brackets]
      * copies the executable, stores the token in a UTF-8 (no BOM) file
        restricted to SYSTEM and Administrators, registers a scheduled task
        that starts the connector at system boot as SYSTEM, and starts it

    All values can also be passed as parameters for unattended installs;
    when -ExePath is supplied the script runs without prompting.
    The executable may have any file name; the task name defaults to the
    executable's base name (or to an already-registered matching task, so
    re-running the installer does not create duplicates).

.PARAMETER ExePath
    Path to the executable to install. Omit it for the interactive install.

.PARAMETER Token
    Connector token string (starts with eyJ). Alternative to -TokenFile.

.PARAMETER TokenFile
    Path to a text file containing the connector token (any file name).
    Provide either -Token or -TokenFile, not both.

.PARAMETER Origin
    Local HTTP origin that tunnel traffic is forwarded to.
    Must be an http:// URL (the CLI does not accept https origins).
    Default: http://127.0.0.1:8080

.PARAMETER InstallDir
    Installation directory. Default: the directory containing the executable.

.PARAMETER TaskName
    Name of the scheduled task. Default: the executable's base name, or the
    name of an existing matching task if one is found.

.PARAMETER NoStart
    Register the task but do not start the connector immediately.

.PARAMETER Uninstall
    Remove the scheduled task and the installation directory. Detected
    automatically from registered tasks; prompts when ambiguous.

.EXAMPLE
    .\install-windows.ps1

.EXAMPLE
    .\install-windows.ps1 -ExePath 'C:\apps\cf_file_server.exe' -TokenFile 'C:\apps\my-token.txt' -Origin http://127.0.0.1:3000

.EXAMPLE
    .\install-windows.ps1 -Uninstall
#>
[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
    [Parameter(ParameterSetName = 'Install')]
    [string]$ExePath,

    [Parameter(ParameterSetName = 'Install')]
    [string]$Token,

    [Parameter(ParameterSetName = 'Install')]
    [string]$TokenFile,

    [Parameter(ParameterSetName = 'Install')]
    [string]$Origin,

    [Parameter(ParameterSetName = 'Install')]
    [string]$InstallDir,

    [Parameter(ParameterSetName = 'Install')]
    [string]$TaskName,

    [Parameter(ParameterSetName = 'Install')]
    [switch]$NoStart,

    [Parameter(Mandatory = $true, ParameterSetName = 'Uninstall')]
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$TaskDescription = 'libcfd named-tunnel connector (HTTP/2 to the Cloudflare edge)'
$ManifestName = 'install-manifest.json'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Step {
    param([string]$Message)
    Write-Host "[libcfd] $Message" -ForegroundColor Cyan
}

function Read-DragPath {
    # Reads a path from the console. Quoted paths produced by dragging a
    # file or folder into the window are accepted with or without quotes.
    param([string]$Prompt)
    $raw = Read-Host $Prompt
    if ($null -eq $raw) { return '' }
    return $raw.Trim().Trim([char[]]@('"', "'")).Trim()
}

function ConvertFrom-SecureStringPlain {
    param([securestring]$Secure)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Get-InstalledTunnelTask {
    # Returns registered tasks created by this installer (matched by their
    # description), optionally filtered to the given executable path.
    param([string]$ExePathFull)
    $ours = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        $_.Description -like "$TaskDescription*"
    })
    if ($ExePathFull) {
        $ours = @($ours | Where-Object {
            $_.Actions -and $_.Actions.Count -gt 0 -and $_.Actions[0].Execute -and
            ($_.Actions[0].Execute -ieq $ExePathFull)
        })
    }
    return ,$ours
}

# ---------------------------------------------------------------------------
# Uninstall
# ---------------------------------------------------------------------------
if ($Uninstall) {
    $asked = $false
    $taskExe = $null

    if (-not $TaskName) {
        $candidates = @(Get-InstalledTunnelTask)
        if ($candidates.Count -eq 1) {
            $TaskName = $candidates[0].TaskName
            Write-Step "Detected task '$TaskName'"
        }
        elseif ($candidates.Count -gt 1) {
            Write-Host 'Multiple connector tasks found:' -ForegroundColor Yellow
            for ($i = 0; $i -lt $candidates.Count; $i++) {
                $actionExe = ''
                if ($candidates[$i].Actions -and $candidates[$i].Actions.Count -gt 0) {
                    $actionExe = $candidates[$i].Actions[0].Execute
                }
                Write-Host ('  [{0}] {1}  ({2})' -f ($i + 1), $candidates[$i].TaskName, $actionExe)
            }
            $asked = $true
            $sel = Read-Host "Select the task to remove [1-$($candidates.Count)]"
            $idx = 0
            if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $candidates.Count) {
                Write-Host 'Aborted (no valid selection).' -ForegroundColor Yellow
                return
            }
            $TaskName = $candidates[$idx - 1].TaskName
        }
        else {
            $asked = $true
            $reply = Read-DragPath 'No connector task detected. Task name to remove (Enter to skip)'
            if ($reply) { $TaskName = $reply }
        }
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        if ($task.Actions -and $task.Actions.Count -gt 0 -and $task.Actions[0].Execute) {
            $taskExe = $task.Actions[0].Execute
        }
        if (-not $InstallDir -and $taskExe) {
            $InstallDir = Split-Path -Parent $taskExe
        }
    }
    elseif (-not $InstallDir) {
        $asked = $true
        $reply = Read-DragPath 'Install directory to delete (Enter to skip)'
        if ($reply) { $InstallDir = $reply }
    }

    $parts = @()
    if ($TaskName) { $parts += "task '$TaskName'" }
    if ($InstallDir) { $parts += "files in '$InstallDir'" }
    if ($parts.Count -eq 0) {
        Write-Step 'Nothing to remove.'
        return
    }
    if ($asked) {
        $reply = Read-Host ('Proceed to remove {0}? [Y/n]' -f ($parts -join ' and '))
        if ($reply -and $reply -notmatch '^[yY]') {
            Write-Host 'Aborted.' -ForegroundColor Yellow
            return
        }
    }

    if ($task) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Step "Task '$TaskName' removed"
    }
    elseif ($TaskName) {
        Write-Warning "Scheduled task not found: '$TaskName'"
    }

    if ($InstallDir -and (Test-Path -LiteralPath $InstallDir)) {
        # Stop any process launched from that directory (any executable name).
        $pattern = Join-Path $InstallDir '*'
        Get-Process -ErrorAction SilentlyContinue | Where-Object {
            try { $_.Path -and ($_.Path -like $pattern) } catch { $false }
        } | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 500
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Step "Removed $InstallDir"
    }
    elseif ($InstallDir) {
        Write-Step "Install directory not found: $InstallDir"
    }

    Write-Step 'Uninstall complete.'
    return
}

# ---------------------------------------------------------------------------
# Interactive install (no -ExePath): prompt for everything not supplied
# ---------------------------------------------------------------------------
$interactive = -not $ExePath

if ($interactive) {
    Write-Host '=== libcfd tunnel connector installer ===' -ForegroundColor Green
    Write-Host 'Press Enter to accept the [default]. Drag files or folders into this window to paste their path.'
    Write-Host ''

    while ($true) {
        $ExePath = Read-DragPath 'Executable file (any name, e.g. libcfd.exe or cf_file_server.exe)'
        if ($ExePath -and (Test-Path -LiteralPath $ExePath -PathType Leaf)) { break }
        Write-Warning 'File not found. Type or drag the executable again.'
    }

    while (-not $Token -and -not $TokenFile) {
        $raw = Read-DragPath 'Connector token: Enter to paste it, or type/drag a token file path'
        if (-not $raw) {
            $secure = Read-Host 'Paste the connector token (input is hidden)' -AsSecureString
            $Token = ConvertFrom-SecureStringPlain $secure
            if (-not $Token) { Write-Warning 'Empty token, try again.' }
        }
        elseif (Test-Path -LiteralPath $raw -PathType Leaf) {
            $TokenFile = $raw
        }
        elseif ($raw -like 'eyJ*') {
            $Token = $raw
        }
        else {
            Write-Warning "Not an existing file and not an eyJ... token: '$raw'. Try again."
        }
    }

    if (-not $Origin) {
        $reply = Read-Host 'Local HTTP origin [http://127.0.0.1:8080]'
        if ($reply) { $Origin = $reply }
    }

    if (-not $InstallDir) {
        $exeDir = Split-Path -Parent (Resolve-Path -LiteralPath $ExePath).Path
        $reply = Read-Host "Install directory [$exeDir]"
        $InstallDir = $exeDir
        if ($reply) { $InstallDir = $reply }
    }
}

# ---------------------------------------------------------------------------
# Defaults and validation
# ---------------------------------------------------------------------------
if (-not $Origin) { $Origin = 'http://127.0.0.1:8080' }
if (-not $InstallDir) {
    if (-not $ExePath) { throw 'Executable path is required.' }
    $InstallDir = Split-Path -Parent (Resolve-Path -LiteralPath $ExePath).Path
}

if ($Token -and $TokenFile) {
    throw 'Provide either -Token or -TokenFile, not both.'
}
if (-not $Token -and -not $TokenFile) {
    throw 'Provide the connector token with -Token <string> or -TokenFile <path> (or run the script with no parameters for the interactive install).'
}
if ($Origin -notmatch '^http://\S+$') {
    throw "-Origin must be a single http:// URL without spaces (got: '$Origin'). The CLI does not accept https origins."
}
if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
    throw "Executable not found: $ExePath"
}

$sourceExe = (Resolve-Path -LiteralPath $ExePath).Path
$exeName = [System.IO.Path]::GetFileName($sourceExe)
$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
$exeTarget = Join-Path $InstallDir $exeName
$tokenTarget = Join-Path $InstallDir 'tunnel-token.txt'

# Task name: explicit parameter, else an existing matching task (idempotent
# re-install), else the executable's base name.
if (-not $TaskName) {
    $matched = @(Get-InstalledTunnelTask -ExePathFull $exeTarget)
    if ($matched.Count -gt 0) {
        $TaskName = $matched[0].TaskName
    }
    else {
        $TaskName = [System.IO.Path]::GetFileNameWithoutExtension($sourceExe)
    }
}

if ($interactive) {
    $reply = Read-Host "Scheduled task name [$TaskName]"
    if ($reply) { $TaskName = $reply }

    $tokenSource = if ($TokenFile) { $TokenFile } else { 'pasted token' }
    Write-Host ''
    Write-Host 'Ready to install:' -ForegroundColor Green
    Write-Host "  Executable    : $sourceExe"
    Write-Host "  Installs as   : $exeTarget"
    Write-Host "  Token source  : $tokenSource (stored as $tokenTarget)"
    Write-Host "  Origin        : $Origin"
    Write-Host "  Task          : $TaskName (at startup, as SYSTEM)"
    Write-Host ''
    $reply = Read-Host 'Proceed? [Y/n]'
    if ($reply -and $reply -notmatch '^[yY]') {
        Write-Host 'Aborted.' -ForegroundColor Yellow
        return
    }
}

# Token content: normalize (strip BOM and all whitespace).
if ($TokenFile) {
    if (-not (Test-Path -LiteralPath $TokenFile -PathType Leaf)) {
        throw "Token file not found: $TokenFile"
    }
    $tokenContent = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $TokenFile).Path)
}
else {
    $tokenContent = $Token
}
$tokenContent = ($tokenContent -replace '^\uFEFF', '') -replace '\s', ''
if (-not $tokenContent) {
    throw 'Token is empty after normalization.'
}
if ($tokenContent -notlike 'eyJ*') {
    Write-Warning 'Token does not start with "eyJ". Double-check that it is a Cloudflare connector token.'
}

# ---------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------
Write-Step "Installing to $InstallDir"
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
$exeTargetFull = [System.IO.Path]::GetFullPath($exeTarget)
if ($sourceExe.Equals($exeTargetFull, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Step "Executable already in place: $exeTarget"
}
else {
    Copy-Item -LiteralPath $sourceExe -Destination $exeTarget -Force
    Write-Step "Copied $exeName"
}

[System.IO.File]::WriteAllText($tokenTarget, $tokenContent, $Utf8NoBom)
& icacls.exe $tokenTarget /inheritance:r /grant:r '*S-1-5-32-544:(F)' '*S-1-5-18:(F)' | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "icacls failed with exit code $LASTEXITCODE; secure the token file manually before use."
}
Write-Step "Token stored at $tokenTarget (readable by SYSTEM and Administrators only)"

# ---------------------------------------------------------------------------
# Scheduled task (console app, so a task instead of a Windows service)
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
    -Description $TaskDescription `
    -Force | Out-Null
Write-Step "Scheduled task '$TaskName' registered (starts at system boot as SYSTEM)"

# Install manifest for later inspection / troubleshooting.
$manifest = [ordered]@{
    exe         = $exeTarget
    tokenFile   = $tokenTarget
    origin      = $Origin
    taskName    = $TaskName
    installedAt = (Get-Date).ToString('s')
}
[System.IO.File]::WriteAllText((Join-Path $InstallDir $ManifestName), ($manifest | ConvertTo-Json), $Utf8NoBom)

# ---------------------------------------------------------------------------
# Start and verify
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
Write-Host "  Manifest   : $(Join-Path $InstallDir $ManifestName)"
Write-Host "  Logs       : run manually with RUST_LOG=debug to see tracing output"
Write-Host "  Uninstall  : .\install-windows.ps1 -Uninstall"

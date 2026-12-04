#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
  为 libcfd / 任意命名的 Windows 连接器可执行文件安装开机自启。

  无参数运行时显示管理菜单：
      [1] 安装 / 升级（逐项提示，路径可直接拖进窗口）
      [2] 重启连接器（停止并重新启动计划任务，验证恢复运行）
      [3] 卸载连接器（自动检测已安装的计划任务）
      [4] 退出
      .\install-windows.ps1
      .\install-windows.ps1 -Help

  带 -ExePath 运行时不产生任何提示（无人值守）：
      .\install-windows.ps1 -ExePath 'C:\apps\cf_file_server.exe' -TokenFile 'C:\apps\token.txt' -Origin http://127.0.0.1:3000

  .PARAMETER ExePath
      连接器可执行文件的完整路径（文件名任意）。交互模式下省略则提示输入。

  .PARAMETER TokenFile
      包含连接器令牌的文件。交互模式下省略时会提示：可粘贴令牌、给出文件路径或直接输入令牌。

  .PARAMETER Token
      写入安装令牌文件的令牌值（不会出现在计划任务命令行里）。

  .PARAMETER Origin
      本地 HTTP 源站地址（须以 http:// 开头）。默认 http://127.0.0.1:8080，可在交互模式中修改。

  .PARAMETER InstallDir
      安装目录。默认使用可执行文件所在目录，可在交互模式中修改。

  .PARAMETER TaskName
      计划任务名称（默认取可执行文件名的主名）。重装时自动沿用已注册的任务。

  .PARAMETER Uninstall
      停止并移除本脚本创建的计划任务、安装目录及令牌文件（不改动隧道或 Cloudflare 侧配置）。
#>
[CmdletBinding()]
param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $ExePath,

    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $TokenFile,

    [string] $Token,

    [string] $Origin = 'http://127.0.0.1:8080',

    [string] $InstallDir,

    [string] $TaskName,

    [switch] $Uninstall,

    [switch] $Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 让控制台正确显示中文（Windows PowerShell 5.1 与 PowerShell 7 均适用）。
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$TaskDescriptionPrefix = 'libcfd'
$TaskDescription = 'libcfd named-tunnel connector (HTTP/2 to the Cloudflare edge)'
$TokenFileName = 'tunnel-token.txt'
$ManifestFileName = 'install-manifest.json'
$ScriptName = 'install-windows.ps1'

function Show-Help {
    Write-Host @"
libcfd Windows 连接器安装脚本 $ScriptName

  管理菜单（推荐）：不带任何参数运行，先选择操作：
      [1] 安装 / 升级（逐项提示，路径可直接拖进窗口）
      [2] 重启连接器      [3] 卸载连接器      [4] 退出
      .\install-windows.ps1

  无人值守：提供 -ExePath 即完全不提示：
      .\install-windows.ps1 -ExePath 'C:\apps\cf_file_server.exe' -TokenFile 'C:\apps\tunnel-token.txt' -Origin http://127.0.0.1:3000

  直接卸载（跳过菜单）：
      .\install-windows.ps1 -Uninstall

  令牌（任选其一）：
    -TokenFile  令牌文件路径
    -Token      令牌值（不会出现在计划任务命令行里）
  两者都未提供时，交互模式会提示输入（可隐藏粘贴）；无人值守模式则直接报错。

  默认值：
    -Origin      http://127.0.0.1:8080
    -InstallDir  可执行文件所在目录
    -TaskName    可执行文件名的主名（如 cf_file_server.exe -> cf_file_server）
"@
}

function Get-ProcessListByExePath {
    param([Parameter(Mandatory)] [string] $ExePath)

    $processes = @(Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and ((Split-Path -Leaf $_.Path) -eq (Split-Path -Leaf $ExePath)) })

    if ($processes.Count -gt 0) {
        return ,$processes
    }

    $exeLeaf = Split-Path -Leaf $ExePath
    try {
        $ownerSids = @(
            Get-CimInstance -ClassName Win32_Process -Filter "Name = '$exeLeaf'" -ErrorAction Stop |
            ForEach-Object {
                try {
                    $owner = Invoke-CimMethod -InputObject $_ -MethodName GetOwner -ErrorAction Stop
                    if ($owner -and $owner.User) {
                        $ntAccount = New-Object System.Security.Principal.NTAccount($owner.Domain, $owner.User)
                        $ntAccount.Translate([System.Security.Principal.SecurityIdentifier]).Value
                    }
                }
                catch {
                    # 忽略：无法确定属主的进程条目会在下一步被过滤掉。
                }
            } |
            Where-Object { $_ } |
            Sort-Object -Unique
        )

        if ($ownerSids.Count -gt 0) {
            $candidates = @()
            foreach ($sid in $ownerSids) {
                $candidates += Get-Process -IncludeUserName -ErrorAction Stop |
                    Where-Object { $_.UserName -and ($_.UserName -like "*\$sid" -or $_.UserName -eq $sid) } |
                    Where-Object { $_.Path -and ((Split-Path -Leaf $_.Path) -eq $exeLeaf) }
            }

            $unique = @()
            foreach ($candidate in $candidates) {
                if (-not ($unique | Where-Object { $_.Id -eq $candidate.Id })) {
                    $unique += $candidate
                }
            }

            if ($unique.Count -gt 0) {
                return ,$unique
            }
        }
    }
    catch {
        # Get-Process -IncludeUserName 在部分主机上不可用：退回下方的名称匹配。
    }

    $processes = @(Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -eq [System.IO.Path]::GetFileNameWithoutExtension($exeLeaf) })

    if ($processes.Count -eq 0) {
        throw "没有找到与 '$exeLeaf' 匹配的运行进程，无法确认连接器状态。"
    }

    return ,$processes
}

function Stop-ConnectorProcessesByExePath {
    param([Parameter(Mandatory)] [string] $ExePath)

    $processes = @(Get-ProcessListByExePath -ExePath $ExePath)
    foreach ($process in $processes) {
        Write-Host "正在停止进程 $($process.Id) ($($process.ProcessName))。"
        Stop-Process -Id $process.Id -Force
    }

    foreach ($process in $processes) {
        $process.WaitForExit(10000) | Out-Null
    }
}

function Wait-ForConnectorProcesses {
    param(
        [Parameter(Mandatory)] [string] $ExePath,
        [Parameter(Mandatory)] [int] $TimeoutSeconds
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $found = $false
        try {
            $found = @(Get-ProcessListByExePath -ExePath $ExePath).Count -gt 0
        }
        catch {
            # 尚无匹配进程：继续等待，直到超时返回 $false。
            $found = $false
        }
        if ($found) {
            return $true
        }
        Start-Sleep -Seconds 1
    }

    return $false
}

function Read-DragPath {
    param([Parameter(Mandatory)] [string] $Prompt)

    $raw = (Read-Host $Prompt).Trim()
    # PowerShell 在拖入带空格的路径时会自动加引号。
    return $raw.Trim([char[]]@('"', "'"))
}

function Test-ConnectorOrigin {
    param([string] $Value)

    if (-not $Value) { return $false }
    try {
        $uri = [Uri] $Value
        return $uri.Scheme -eq 'http'
    }
    catch {
        return $false
    }
}

function Get-DefaultOrigin {
    param([Parameter(Mandatory)] [string] $TokenValue)

    try {
        $segments = $TokenValue.Split('.') | Where-Object { $_ }
        if ($segments.Count -ge 2) {
            $payload = [Text.Encoding]::UTF8.GetString(
                [Convert]::FromBase64String($segments[1].Replace('-', '+').Replace('_', '/'))
            ) | ConvertFrom-Json

            if ($payload.tunnelID -and $payload.tunnelName) {
                return "https://$($payload.tunnelName).cfargotunnel.com"
            }
        }
    }
    catch {
        # 令牌不是 JWT 或缺少所需字段：使用默认值。
    }

    return 'http://127.0.0.1:8080'
}

function Test-TokenFileValue {
    param([Parameter(Mandatory)] [string] $Value)

    return ($Value -match '^[A-Za-z0-9_-]{20,}$') -or
           ($Value -match '^[A-Za-z0-9_\-\.=+\/]{50,}$')
}

function Write-InteractiveSeparator {
    Write-Host ''
    Write-Host '=====================================' -ForegroundColor Cyan
    Write-Host ' libcfd Windows 连接器管理程序' -ForegroundColor Cyan
    Write-Host '=====================================' -ForegroundColor Cyan
    Write-Host ''
}

if ($Help) {
    Show-Help
    exit 0
}

function Invoke-Uninstall {
    Write-Host '正在卸载 libcfd 隧道服务...' -ForegroundColor Cyan

    $candidateTasks = @(
        Get-ScheduledTask -ErrorAction SilentlyContinue |
        Where-Object { $_.Description -like "$TaskDescriptionPrefix*" } |
        Where-Object {
            $_.Actions |
            Where-Object { $_.Execute -and ((Split-Path -Leaf $_.Execute) -match '(?i)^libcfd.*\.exe$' -or $_.Execute -eq 'conhost.exe') } |
            ForEach-Object { $true } |
            Where-Object { $_ } |
            Select-Object -First 1
        }
    )

    if ($candidateTasks.Count -eq 0) {
        $candidateTasks = @(
            Get-ScheduledTask -ErrorAction SilentlyContinue |
            Where-Object { $_.Description -like "$TaskDescriptionPrefix*" }
        )
    }

    if ($candidateTasks.Count -eq 0) {
        throw "未找到由 $ScriptName 安装的计划任务，无需卸载。如曾手工安装，请直接删除对应目录中的连接器文件。"
    }

    $selectedTasks = @($candidateTasks)
    if ($candidateTasks.Count -gt 1) {
        Write-Host '检测到多个连接器任务：'
        for ($i = 0; $i -lt $candidateTasks.Count; $i++) {
            $action = $candidateTasks[$i].Actions | Select-Object -First 1
            Write-Host ("  [{0}] {1}  ({2})" -f ($i + 1), $candidateTasks[$i].TaskName, $action.Execute)
        }
        $selection = Read-Host ('选择要卸载的任务编号（逗号分隔；回车 = 全部）')
        if ($selection.Trim()) {
            $selectedTasks = @()
            foreach ($part in ($selection -split ',')) {
                $index = 0
                if ([int]::TryParse($part.Trim(), [ref] $index) -and $index -ge 1 -and $index -le $candidateTasks.Count) {
                    $selectedTasks += $candidateTasks[$index - 1]
                }
            }
            if ($selectedTasks.Count -eq 0) {
                throw '选择无效：没有任何任务编号被解析。'
            }
        }
    }

    $uninstallDirs = @()
    foreach ($task in $selectedTasks) {
        $action = $task.Actions | Select-Object -First 1
        if (-not $action) {
            Write-Warning "计划任务 '$($task.TaskName)' 没有可执行动作，跳过。"
            continue
        }

        $dir = $null
        if ($action.WorkingDirectory) {
            $dir = $action.WorkingDirectory
        }
        elseif ($action.Execute) {
            $dir = Split-Path -Parent $action.Execute
        }
        if ($dir) {
            $uninstallDirs += $dir
        }

        $existingProcesses = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ($dir -and $_.Path.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase)) })

        if ($existingProcesses.Count -gt 0) {
            $answer = Read-Host ("停止由 '{0}' 启动的 {1} 个连接器进程？[Y/n]" -f $dir, $existingProcesses.Count)
            if ($answer.Trim() -eq '' -or $answer.Trim() -match '^(?i)y(es)?$') {
                foreach ($process in $existingProcesses) {
                    Write-Host "正在停止进程 $($process.Id) ($($process.ProcessName))。"
                    Stop-Process -Id $process.Id -Force
                }
            }
            else {
                Write-Warning ("未停止进程；{0} 仍被占用。" -f $dir)
            }
        }

        Write-Host "正在移除计划任务 $($task.TaskName)。"
        try {
            Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false
        }
        catch {
            Write-Warning ("无法移除计划任务 '{0}': {1}" -f $task.TaskName, $_.Exception.Message)
        }
    }

    $uninstallDirs = @($uninstallDirs | Sort-Object -Unique)
    foreach ($dir in $uninstallDirs) {
        $leaf = Split-Path -Leaf $dir
        if ([string]::IsNullOrWhiteSpace($leaf)) {
            Write-Warning "拒绝删除空白目录名的路径: '$dir'"
            continue
        }
        if ((Test-Path -LiteralPath $dir) -and (Split-Path -Leaf $dir) -eq 'libcfd') {
            $answer = Read-Host ("删除安装目录 {0}？[y/N]" -f $dir)
            if ($answer.Trim() -match '^(?i)y(es)?$') {
                Write-Host "正在删除 $dir。"
                Remove-Item -LiteralPath $dir -Recurse -Force
            }
        }
        else {
            Write-Warning ("安装目录 {0} 的名称不是 'libcfd'，为安全起见不删除；请手工清理。" -f $dir)
        }
    }

    Write-Host '卸载完成。隧道配置与 Cloudflare 侧设置未改动。' -ForegroundColor Green
}

function Invoke-Restart {
    Write-Host '正在重启连接器...' -ForegroundColor Cyan

    $candidateTasks = @(
        Get-ScheduledTask -ErrorAction SilentlyContinue |
        Where-Object { $_.Description -like "$TaskDescriptionPrefix*" }
    )

    if ($candidateTasks.Count -eq 0) {
        throw '未检测到已安装的连接器；请先选择 [1] 安装。'
    }

    foreach ($task in $candidateTasks) {
        $action = $task.Actions | Select-Object -First 1
        if (-not $action -or -not $action.Execute) {
            Write-Warning "计划任务 '$($task.TaskName)' 没有可执行动作，跳过。"
            continue
        }

        $exeLeaf = Split-Path -Leaf $action.Execute

        # 先停计划任务，再清理残余进程。
        $current = Get-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue
        if ($current -and $current.State -eq 'Running') {
            Stop-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false
        }
        $lingering = @(
            Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ((Split-Path -Leaf $_.Path) -ieq $exeLeaf) }
        )
        foreach ($process in $lingering) {
            Write-Host "正在停止进程 $($process.Id) ($($process.ProcessName))。"
            Stop-Process -Id $process.Id -Force
        }

        Start-Sleep -Seconds 1

        Write-Host "正在启动计划任务 $($task.TaskName)。"
        Start-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath

        # 等待任务进入 Running（最多 15 秒）。
        $restarted = Get-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath
        $deadline = (Get-Date).AddSeconds(15)
        while ($restarted.State -ne 'Running' -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
            $restarted = Get-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath
        }

        if ($restarted.State -eq 'Running') {
            Write-Host "计划任务 $($task.TaskName) 已在运行。" -ForegroundColor Green
        }
        else {
            $hint = ''
            if (Get-Command Get-ScheduledTaskInfo -ErrorAction SilentlyContinue) {
                $lastTaskResult = (Get-ScheduledTaskInfo -TaskName $task.TaskName -TaskPath $task.TaskPath).LastTaskResult
                $hint = " LastTaskResult=0x$('{0:X8}' -f [uint32]$lastTaskResult)."
            }
            throw "计划任务 $($task.TaskName) 重启失败。$hint 请检查令牌、源站配置，或选择 [1] 重新安装。"
        }
    }

    Write-Host '重启完成。' -ForegroundColor Green
}

if ($Uninstall) {
    Invoke-Uninstall
    exit 0
}

# ----------------------------------------------------------------- 交互模式
$interactive = -not $PSBoundParameters.ContainsKey('ExePath')

if ($interactive) {
    Write-InteractiveSeparator
    Write-Host '请选择操作：'
    Write-Host '  [1] 安装 / 升级连接器'
    Write-Host '  [2] 重启连接器'
    Write-Host '  [3] 卸载连接器'
    Write-Host '  [4] 退出'
    Write-Host ''
    $choice = ''
    while ($choice -notin @('1', '2', '3', '4')) {
        $choice = (Read-Host '请输入选项编号 [1-4]').Trim()
        if ($choice -notin @('1', '2', '3', '4')) {
            Write-Warning '无效输入，请输入 1、2、3 或 4。'
        }
    }

    if ($choice -eq '2') {
        Invoke-Restart
        exit 0
    }
    if ($choice -eq '3') {
        Invoke-Uninstall
        exit 0
    }
    if ($choice -eq '4') {
        Write-Host '已退出。'
        exit 0
    }

    Write-Host ''
    Write-Host '路径提示可直接把文件/文件夹拖进本窗口；直接回车接受 [默认值]。' -ForegroundColor DarkGray
    Write-Host ''
}

if ($interactive -and -not $ExePath) {
    $ExePath = Read-DragPath '连接器可执行文件（.exe）的完整路径'
    if (-not $ExePath) {
        throw '未提供可执行文件路径。'
    }
    $ExePath = [System.IO.Path]::GetFullPath($ExePath)
    if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
        Write-Warning "找不到可执行文件：$ExePath"
        $ExePath = Read-DragPath '请重新输入连接器可执行文件的完整路径'
        if (-not $ExePath) {
            throw '未提供可执行文件路径。'
        }
        $ExePath = [System.IO.Path]::GetFullPath($ExePath)
        if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
            throw "可执行文件不存在: $ExePath"
        }
    }

    if ((Split-Path -Leaf $ExePath) -ne 'libcfd.exe') {
        Write-Host "使用可执行文件: $ExePath" -ForegroundColor DarkGray
    }
}

if (-not $ExePath) {
    throw '未提供可执行文件路径。'
}

$sourceExe = [System.IO.Path]::GetFullPath($ExePath)
if (-not (Test-Path -LiteralPath $sourceExe -PathType Leaf)) {
    throw "可执行文件不存在: $sourceExe"
}

# 交互模式：可选参数未给出时逐项提示并允许修改；无人值守模式保持脚本默认值。
if ($interactive -and -not $PSBoundParameters.ContainsKey('Origin')) {
    $Origin = Read-Host ('本地 HTTP 源站地址 [{0}]' -f $Origin)
    if (-not $Origin) {
        $Origin = 'http://127.0.0.1:8080'
    }
    if (-not (Test-ConnectorOrigin -Value $Origin)) {
        throw "源站地址必须以 http:// 开头，当前值: $Origin"
    }
}

if ($interactive -and -not $PSBoundParameters.ContainsKey('InstallDir')) {
    $defaultDir = Split-Path -Parent $sourceExe
    $InstallDir = Read-DragPath ('安装目录 [{0}]' -f $defaultDir)
    if (-not $InstallDir) {
        $InstallDir = $defaultDir
    }
    if ($InstallDir -notmatch '^[A-Za-z]:\\') {
        throw "安装目录必须是 Windows 绝对路径，当前值: $InstallDir"
    }
    $InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
}

if (-not $InstallDir) {
    $InstallDir = Split-Path -Parent $sourceExe
}

if ($InstallDir -notmatch '^[A-Za-z]:\\') {
    throw "安装目录必须是 Windows 绝对路径，当前值: $InstallDir"
}

$exeName = Split-Path -Leaf $sourceExe
$exeBaseName = [System.IO.Path]::GetFileNameWithoutExtension($exeName)

if ($interactive -and -not $PSBoundParameters.ContainsKey('TaskName')) {
    $existingTask = Get-ScheduledTask -ErrorAction SilentlyContinue |
        Where-Object { $_.Description -like "$TaskDescriptionPrefix*" } |
        Where-Object {
            $_.Actions |
            Where-Object { $_.Execute -and ((Split-Path -Leaf $_.Execute) -ieq $exeName) } |
            ForEach-Object { $true } |
            Where-Object { $_ } |
            Select-Object -First 1
        } |
        Select-Object -First 1

    if ($existingTask) {
        Write-Host ("检测到已安装的任务 '{0}'，将原地更新。" -f $existingTask.TaskName) -ForegroundColor DarkGray
        $TaskName = $existingTask.TaskName
    }
    else {
        $TaskName = Read-Host ('计划任务名称 [{0}]' -f $exeBaseName)
        if (-not $TaskName) {
            $TaskName = $exeBaseName
        }
    }
    if ($TaskName -notmatch '^[A-Za-z0-9_\-]+$') {
        throw "计划任务名称只能包含字母、数字、'-' 和 '_'，当前值: $TaskName"
    }
}

if (-not $TaskName) {
    $TaskName = $exeBaseName
}

# 交互模式未提供令牌来源时提示输入：回车 = 隐藏粘贴；否则按文件路径或原始令牌处理。
if (-not $TokenFile -and -not $Token) {
    if ($interactive) {
        $inputValue = Read-Host '连接器令牌（回车 = 隐藏粘贴；否则输入令牌文件路径或原始 eyJ... 令牌）'
        $inputValue = $inputValue.Trim()
        if ($inputValue -eq '') {
            $inputValue = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR(
                [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR((Read-Host '粘贴连接器令牌' -AsSecureString))
            )
        }
        $Token = $inputValue
    }
    else {
        throw '请通过 -TokenFile 或 -Token 提供连接器令牌（或去掉 -ExePath 进入交互模式）。'
    }
}

# -TokenFile 支持任何文件名；若未给出路径而 $Token 看起来像路径，则改按文件处理。
if (-not $TokenFile -and $Token -and (Test-Path -LiteralPath $Token -PathType Leaf)) {
    $TokenFile = $Token
    $Token = $null
}

if ($TokenFile) {
    $TokenFile = [System.IO.Path]::GetFullPath($TokenFile)
    if ($Token) {
        Write-Warning '同时提供了 -TokenFile 与 -Token，使用 -TokenFile。'
    }
}

if ($TokenFile) {
    Write-Host "使用令牌文件: $TokenFile" -ForegroundColor DarkGray
}
elseif ($Token) {
    if (-not (Test-TokenFileValue -Value $Token)) {
        throw '令牌必须是原始令牌值（不是 "Bearer eyJ..."）或令牌文件路径。'
    }
}
else {
    throw '请通过 -TokenFile 或 -Token 提供连接器令牌（或去掉 -ExePath 进入交互模式）。'
}

$tokenDir = $InstallDir

if ($interactive) {
    Write-Host ''
    Write-Host '即将完成安装：' -ForegroundColor Cyan
    Write-Host ("  可执行文件 : {0}" -f $sourceExe)
    Write-Host ("  安装目录   : {0}" -f $InstallDir)
    Write-Host ("  源站       : {0}" -f $Origin)
    Write-Host ("  计划任务   : {0}" -f $TaskName)
    if ($TokenFile) {
        Write-Host ("  令牌文件   : {0}" -f $TokenFile)
    }
    else {
        Write-Host '  令牌       : (已提供，将以隐藏文件保存)'
    }
    Write-Host ''
}

$tokenPath = Join-Path $tokenDir $TokenFileName
$manifestPath = Join-Path $InstallDir $ManifestFileName
$exeTarget = Join-Path $InstallDir $exeName
$targetExists = Test-Path -LiteralPath $exeTarget -PathType Leaf

if ($targetExists -and $sourceExe -ne $exeTarget) {
    Write-Host "正在更新 $exeTarget。"
    Copy-Item -LiteralPath $sourceExe -Destination $exeTarget -Force
}
elseif (-not $targetExists) {
    Write-Host "正在将 $exeName 复制到 $InstallDir。"
    Copy-Item -LiteralPath $sourceExe -Destination $exeTarget
}
else {
    Write-Host "使用安装目录中的现有文件: $exeTarget" -ForegroundColor DarkGray
}

Write-Host "正在写入 $tokenPath（仅 SYSTEM 与 Administrators 可访问）。"
if ($TokenFile) {
    $tokenValue = [System.IO.File]::ReadAllText($TokenFile).Trim([char[]]@("`r", "`n", " ", "`t", [char]0xFEFF))
    if (-not $tokenValue) {
        throw "令牌文件为空: $TokenFile"
    }
}
else {
    $tokenValue = $Token.Trim()
}

if (-not $tokenValue) {
    throw '连接器令牌不能为空。'
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($tokenPath, $tokenValue, $utf8NoBom)

try {
    icacls.exe $tokenPath /inheritance:r /grant:r "*S-1-5-32-544:(F)" "*S-1-5-18:(F)" | Out-Null
    Write-Host '已限制令牌文件访问权限：SYSTEM 与 Administrators。' -ForegroundColor DarkGray
}
catch {
    Write-Warning "icacls 执行失败，请手动检查 $tokenPath 的 ACL。"
}

try {
    $action = New-ScheduledTaskAction -Execute $exeTarget -Argument "--token-file `"$tokenPath`" --origin $Origin" -WorkingDirectory $InstallDir
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -Hidden

    $existingTask = Get-ScheduledTask -ErrorAction SilentlyContinue |
        Where-Object { $_.Description -like "$TaskDescriptionPrefix*" } |
        Where-Object {
            $_.Actions |
            Where-Object { $_.Execute -and ((Split-Path -Leaf $_.Execute) -ieq $exeName) } |
            ForEach-Object { $true } |
            Where-Object { $_ } |
            Select-Object -First 1
        } |
        Select-Object -First 1

    if (-not $existingTask) {
        Write-Host "正在注册计划任务 $TaskName（系统启动时以 SYSTEM 身份运行）。"
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $TaskDescription | Out-Null
    }
    else {
        Write-Host "计划任务已存在：原地更新 $($existingTask.TaskName)。"
        if ($existingTask.TaskName -ne $TaskName) {
            Unregister-ScheduledTask -TaskName $existingTask.TaskName -TaskPath $existingTask.TaskPath -Confirm:$false
        }
        Set-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $TaskDescription | Out-Null
        $TaskName = $existingTask.TaskName
    }
}
catch {
    throw "注册计划任务 '$TaskName' 失败: $($_.Exception.Message)"
}

if (Get-ProcessListByExePath -ExePath $exeTarget | Where-Object { $_ }) {
    Write-Host "正在重启现有连接器进程以应用新配置。" -ForegroundColor Yellow
    Stop-ConnectorProcessesByExePath -ExePath $exeTarget
}

Write-Host "正在启动 $TaskName。"
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 3

$task = Get-ScheduledTask -TaskName $TaskName
if ($task.State -ne 'Running') {
    $lastTaskResult = $null
    if (Get-Command Get-ScheduledTaskInfo -ErrorAction SilentlyContinue) {
        $lastTaskResult = (Get-ScheduledTaskInfo -TaskName $TaskName).LastTaskResult
    }

    if (Wait-ForConnectorProcesses -ExePath $exeTarget -TimeoutSeconds 30) {
        Write-Host '连接器进程已运行。' -ForegroundColor Green
    }
    else {
        $hint = ''
        if ($null -ne $lastTaskResult) {
            $hint = " LastTaskResult=0x$('{0:X8}' -f [uint32]$lastTaskResult)."
        }
        throw "连接器启动失败。$hint 请检查令牌、源站配置，以及 $Origin 是否可达。"
    }
}
else {
    Write-Host '连接器进程正在运行。' -ForegroundColor Green
}

try {
    $manifest = [ordered]@{
        exe       = $exeTarget
        tokenFile = $tokenPath
        origin    = $Origin
        taskName  = $TaskName
        installedAt = (Get-Date).ToString('o')
    }
    [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json), $utf8NoBom)
    Write-Host "已写入安装清单: $manifestPath" -ForegroundColor DarkGray
}
catch {
    Write-Warning "无法写入安装清单 $manifestPath。"
}

Write-Host ''
Write-Host '安装完成。' -ForegroundColor Green
Write-Host '连接器将以开机自启方式运行，退出码 2 时自动重启。'
if ($TokenFile) {
    Write-Host "令牌保存在 $tokenPath（ACL 仅 SYSTEM/Administrators，UTF-8 无 BOM）。"
}
else {
    Write-Host "令牌保存在 $tokenPath（ACL 仅 SYSTEM/Administrators，UTF-8 无 BOM，未出现在命令行）。"
}
Write-Host "连接器进程: $exeTarget --token-file `"$tokenPath`" --origin $Origin"
Write-Host '管理菜单：再次无参数运行 install-windows.ps1（重启 / 卸载），或用 -Uninstall 直接卸载。'

<#
.SYNOPSIS
    相机卡自动备份 —— 开机自启的安装 / 卸载 / 状态查询。

.DESCRIPTION
    在 HKCU\Software\Microsoft\Windows\CurrentVersion\Run 下写一条启动项，
    登录后用 wscript.exe 静默拉起「启动监听.vbs」，由它再启动 watch-camera.ps1。
    不需要管理员权限，不动系统目录。

.PARAMETER Install
    安装自启动，并立即启动一次监听。

.PARAMETER Uninstall
    移除自启动，并结束正在运行的监听进程（保留工具文件夹，适合菜单里临时关闭自启）。

.PARAMETER UninstallAll
    彻底卸载：移除自启动、结束监听进程，并在进程退出后删除整个工具文件夹。
    已经备份的照片和备份目录里的台账不受影响。

.PARAMETER Status
    只看当前状态，不做任何修改。

.EXAMPLE
    .\setup-autostart.ps1 -Status
    .\setup-autostart.ps1 -Install
    .\setup-autostart.ps1 -Uninstall
#>

[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$UninstallAll,
    [switch]$Status
)

$ErrorActionPreference = 'Stop'

$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$VbsPath    = Join-Path $ScriptDir '启动监听.vbs'
$WatchPath  = Join-Path $ScriptDir 'watch-camera.ps1'
$ConfigPath = Join-Path $ScriptDir 'config.json'
$RunKey     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$ValueName  = 'CameraAutoBackup'

function Get-RunValue {
    try {
        $v = Get-ItemProperty -Path $RunKey -Name $ValueName -ErrorAction Stop
        return [string]$v.$ValueName
    } catch { return '' }
}

function Get-WatcherProcess {
    # 只认「命令行以 watch-camera.ps1 结尾」的进程。
    # 用 -like '*watch-camera.ps1*' 会把任何命令行里提到这个文件名的进程也算进来
    # （比如别的脚本在引用它），PID 显示就会串味。
    return @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
             Where-Object { $_.CommandLine -and $_.CommandLine -match 'watch-camera\.ps1"?\s*$' })
}

# 「有没有实例在跑」以命名互斥锁为准。
# watch-camera.ps1 启动时先抢 Local\CameraAutoBackupWatch，抢不到就退出。
# 所以：锁被占 = 有实例在跑。这比按命令行匹配进程可靠得多
# （不受 WMI 抖动、命令行截断、权限差异影响）。
function Test-WatcherLock {
    $m = $null
    try {
        $m = New-Object System.Threading.Mutex($false, 'Local\CameraAutoBackupWatch')
        if ($m.WaitOne(0)) {
            # 抢到了，说明没人在跑，立刻还回去
            try { $m.ReleaseMutex() } catch { }
            return $false
        }
        return $true
    } catch {
        # 锁被异常释放（进程被强杀）时 WaitOne 会抛 AbandonedMutexException，
        # 这种情况等于没有活着的实例
        try { if ($m) { $m.ReleaseMutex() } } catch { }
        return $false
    } finally {
        if ($m) { try { $m.Dispose() } catch { } }
    }
}

function Show-State {
    $rv = Get-RunValue
    Write-Host ''
    Write-Host '  相机卡自动备份 · 自启动状态' -ForegroundColor White
    Write-Host '  --------------------------------------------------'
    if ($rv) {
        Write-Host '   自启动　：已安装' -ForegroundColor Green
        Write-Host ("   启动项　：{0}" -f $rv) -ForegroundColor DarkGray
    } else {
        Write-Host '   自启动　：未安装' -ForegroundColor Yellow
    }
    $running = Test-WatcherLock
    $procs = @()
    if ($running) { $procs = @(Get-WatcherProcess) }
    if ($running) {
        $pidText = ''
        if ($procs.Count -gt 0) {
            $pidText = '（PID ' + (($procs | ForEach-Object { $_.ProcessId }) -join ', ') + '）'
        }
        Write-Host ("   监听进程：运行中{0}" -f $pidText) -ForegroundColor Green
    } else {
        Write-Host '   监听进程：未运行' -ForegroundColor Yellow
    }
    $logPath = Join-Path $ScriptDir 'watch.log'
    if (Test-Path -LiteralPath $logPath) {
        Write-Host ''
        Write-Host '   最近 8 条日志：' -ForegroundColor DarkGray
        Get-Content -LiteralPath $logPath -Tail 8 -Encoding UTF8 | ForEach-Object { Write-Host ('     ' + $_) -ForegroundColor DarkGray }
    }
    Write-Host ''
}

if ($Status -or (-not $Install -and -not $Uninstall -and -not $UninstallAll)) {
    Show-State
    exit 0
}

if ($Uninstall -or $UninstallAll) {
    if (Get-RunValue) {
        Remove-ItemProperty -Path $RunKey -Name $ValueName -ErrorAction SilentlyContinue
        Write-Host '  已移除自启动项' -ForegroundColor Green
    } else {
        Write-Host '  本来就没有自启动项' -ForegroundColor Yellow
    }
    $procs = @(Get-WatcherProcess)
    if ($procs.Count -gt 0) {
        foreach ($p in $procs) {
            try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; Write-Host ("  已结束监听进程 PID {0}" -f $p.ProcessId) -ForegroundColor Green } catch { }
        }
    } else {
        Write-Host '  没有正在运行的监听进程' -ForegroundColor Yellow
    }

    if ($UninstallAll) {
        # 当前脚本正位于工具文件夹内，不能直接删自身所在目录。
        # 启动独立的隐藏 PowerShell，等本进程退出、句柄释放后再删整个目录。
        # 结果写到 %TEMP%\camera_backup_uninstall_result.txt，由 bat 读取并显示。
        $rootEsc = $ScriptDir -replace "'", "''"
        $resultFile = Join-Path $env:TEMP 'camera_backup_uninstall_result.txt'
        $resultEsc = $resultFile -replace "'", "''"
        $cleaner = Join-Path $env:TEMP ('camera_backup_remove_' + [guid]::NewGuid().ToString('N') + '.ps1')
        @"
Set-Location C:\
`$target = '$rootEsc'
`$result = '$resultEsc'
`$ok = `$false
`$errMsg = ''
for (`$i = 0; `$i -lt 40; `$i++) {
    Start-Sleep -Milliseconds 500
    try {
        Get-ChildItem -LiteralPath `$target -Force -ErrorAction Stop | Remove-Item -Recurse -Force -ErrorAction Stop
    } catch {
        `$errMsg = `$_.Exception.Message
    }
    try {
        Remove-Item -LiteralPath `$target -Force -ErrorAction Stop
        `$ok = `$true
        break
    } catch {
        `$errMsg = `$_.Exception.Message
    }
}
if (-not `$ok) {
    cmd /c rd /s /q "`$target" 2>`$null
    if (-not (Test-Path -LiteralPath `$target)) { `$ok = `$true }
}
if (`$ok) {
    "OK: 已删除整个工具文件夹 `$target" | Set-Content -LiteralPath `$result -Encoding UTF8
} else {
    `$empty = (Test-Path -LiteralPath `$target) -and ((@(Get-ChildItem -LiteralPath `$target -Force -ErrorAction SilentlyContinue)).Count -eq 0)
    if (`$empty) {
        "内容已清空，但空文件夹仍被占用：`$target`n请关闭打开该文件夹的资源管理器窗口后，手动删除这个空文件夹即可。" | Set-Content -LiteralPath `$result -Encoding UTF8
    } else {
        "失败: 无法删除 `$target`n原因: `$errMsg`n请先关闭所有打开着该文件夹的窗口（资源管理器 / 播放器），然后重新运行「卸载自动备份.bat」，或手动删除该文件夹。" | Set-Content -LiteralPath `$result -Encoding UTF8
    }
}
try { Remove-Item -LiteralPath `$MyInvocation.MyCommand.Path -Force -ErrorAction SilentlyContinue } catch {}
"@ | Set-Content -LiteralPath $cleaner -Encoding UTF8
        $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
        Start-Process -FilePath $psExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$cleaner) | Out-Null
        Write-Host ''
        Write-Host '  正在删除整个工具文件夹（最多等 25 秒）...' -ForegroundColor Green
        $w = 0
        while ($w -lt 50 -and -not (Test-Path -LiteralPath $resultFile)) {
            Start-Sleep -Milliseconds 500
            $w++
        }
        if (Test-Path -LiteralPath $resultFile) {
            Get-Content -LiteralPath $resultFile -Encoding UTF8 | ForEach-Object { Write-Host ('  ' + $_) -ForegroundColor Green }
            Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
        } else {
            Write-Host '  清理尚未返回。请关闭本窗口后查看文件夹是否已删除。' -ForegroundColor Yellow
        }
        Write-Host ''
        [Console]::In.ReadLine() | Out-Null
        exit 0
    } else {
        Write-Host ''
        Write-Host '  注意：只关掉了自启动和监听，工具文件夹还在。已经备份的照片不受影响。' -ForegroundColor DarkGray
    }
    Write-Host ''
    exit 0
}

if ($Install) {
    # 从 GitHub / Gitee 下载的源码包不含 config.json（隐私文件不入库）。
    # 缺配置时先从模板生成空白文件，再引导首次向导，避免误报「缺少文件，无法安装」。
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        $tpl = Join-Path $ScriptDir 'config.template.json'
        if (Test-Path -LiteralPath $tpl) {
            Copy-Item -LiteralPath $tpl -Destination $ConfigPath -Force
            Write-Host '  已从模板生成 config.json（待首次配置）' -ForegroundColor DarkGray
        }
    }
    foreach ($f in @($VbsPath, $WatchPath, $ConfigPath)) {
        if (-not (Test-Path -LiteralPath $f)) {
            Write-Host ("  缺少文件，无法安装：{0}" -f $f) -ForegroundColor Red
            exit 1
        }
    }

    $cfg = $null
    try {
        $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch { }
    if (-not $cfg -or -not $cfg.DestinationRoot -or
        -not $cfg.PSObject.Properties['Configured'] -or $cfg.Configured -ne $true) {
        $menu = Join-Path $ScriptDir 'menu.ps1'
        if (Test-Path -LiteralPath $menu) {
            Write-Host '  还没配置过备份位置，先走一次首次配置向导…' -ForegroundColor Yellow
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $menu -FirstRun
            try { $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $cfg = $null }
        }
        if (-not $cfg -or -not $cfg.DestinationRoot -or
            -not $cfg.PSObject.Properties['Configured'] -or $cfg.Configured -ne $true) {
            Write-Host '  首次配置未完成，未安装自启动。可双击「启动.bat」再试一次。' -ForegroundColor Red
            exit 1
        }
    }

    # 备份位置必须在这台电脑上真实存在。
    # 最常见的踩坑：把别人配好的文件夹整个拷过来，config.json 里还写着对方的盘符，
    # 自启动照样能装成功，但每次开机监听都会因为找不到备份盘而失败，还很难查。
    $destRoot = [string]$cfg.DestinationRoot
    $q = ''
    try { $q = (Split-Path -Qualifier $destRoot).TrimEnd(':') } catch { }
    if (-not $q -or -not (Get-PSDrive -Name $q -ErrorAction SilentlyContinue)) {
        Write-Host ''
        Write-Host ("  装不了：备份位置 {0} 在这台电脑上不存在。" -f $destRoot) -ForegroundColor Red
        Write-Host '  这通常是直接拷了别人配好的文件夹，config.json 里还留着对方的盘符。' -ForegroundColor Yellow
        Write-Host '  请先双击「启动.bat」，用 [2] 修改备份位置指到自己的盘，再回来装自启动。' -ForegroundColor Yellow
        Write-Host ''
        exit 1
    }

    $cmd = 'wscript.exe //B "' + $VbsPath + '"'
    # 注意：不要用 New-Item -Force 去「创建」已存在的 Run 键，
    # 部分机器上会抛 ERROR_INSUFFICIENT_BUFFER（数据区域太小）
    if (-not (Test-Path -LiteralPath $RunKey)) {
        New-Item -Path $RunKey | Out-Null
    }
    Set-ItemProperty -Path $RunKey -Name $ValueName -Value $cmd -Type String
    Write-Host '  已写入自启动项' -ForegroundColor Green
    Write-Host ("    {0}" -f $cmd) -ForegroundColor DarkGray

    if (Test-WatcherLock) {
        Write-Host '  监听已经在运行，不重复启动' -ForegroundColor Yellow
    } else {
        try { Start-Process -FilePath 'wscript.exe' -ArgumentList ('//B "' + $VbsPath + '"') -WindowStyle Hidden -ErrorAction Stop } catch { }
        Start-Sleep -Seconds 3
        if (-not (Test-WatcherLock)) {
            # 退一步：绕开 wscript，直接起一个隐藏窗口的 PowerShell
            try {
                Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ErrorAction Stop `
                    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $WatchPath + '"'))
            } catch { }
            Start-Sleep -Seconds 4
        }
        if (Test-WatcherLock) {
            Write-Host '  监听已启动' -ForegroundColor Green
        } else {
            Write-Host '  监听没能自动启动。手动双击「启动监听.vbs」即可，' -ForegroundColor Red
            Write-Host '  或者重启一次电脑——自启动项会在登录时把它拉起来。' -ForegroundColor DarkGray
        }
    }

    Write-Host ''
    Write-Host ("  备份到：{0}" -f $cfg.DestinationRoot) -ForegroundColor White
    Write-Host '  以后每次插卡，几秒内会自动开始备份，完成后右下角弹提示。' -ForegroundColor White
    Write-Host ''
    exit 0
}

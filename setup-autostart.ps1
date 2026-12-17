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
    移除自启动，并结束正在运行的监听进程。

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

if ($Status -or (-not $Install -and -not $Uninstall)) {
    Show-State
    exit 0
}

if ($Uninstall) {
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
    Write-Host ''
    Write-Host '  注意：已经备份过的照片不受影响，台账还在，随时可以重新装回来。' -ForegroundColor DarkGray
    Write-Host ''
    exit 0
}

if ($Install) {
    foreach ($f in @($VbsPath, $WatchPath, $ConfigPath)) {
        if (-not (Test-Path -LiteralPath $f)) {
            Write-Host ("  缺少文件，无法安装：{0}" -f $f) -ForegroundColor Red
            exit 1
        }
    }

    try {
        $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $cfg.DestinationRoot) { throw 'DestinationRoot 为空' }
        if (-not $cfg.PSObject.Properties['Configured'] -or $cfg.Configured -ne $true) { throw '还没完成首次配置' }
    } catch {
        Write-Host ('  config.json 有问题，先手动跑一次 import-camera.ps1 完成配置：' + $_.Exception.Message) -ForegroundColor Red
        exit 1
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

<#
.SYNOPSIS
    相机自动备份 —— 图形化主界面（双击「启动.bat」打开）。

.DESCRIPTION
    用 Windows 自带的 WinForms 做的操作面板，不需要 Python 或第三方库。
    插卡与 WiFi 都是后台自动监听，所以这里不堆「立即备份」按钮（要手动导
    一次可直接双击「相机卡导入.bat」或「WiFi 拉取一次.bat」）。主界面只做
    三件事：一眼看清运行状态、打开设置窗口、查看日志与维护。

.PARAMETER SelfTest
    不显示窗口，仅测试状态汇总（用于验证）。
#>
[CmdletBinding()]
param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$ConfigPath = Join-Path $ScriptDir 'config.json'
$ImportPath = Join-Path $ScriptDir 'import-camera.ps1'
$SettingsUi = Join-Path $ScriptDir '设置.ps1'
$RunKey     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$PsExe      = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Get-RunExists([string]$name) {
    try { return (-not [string]::IsNullOrWhiteSpace([string](Get-ItemProperty -Path $RunKey -Name $name -ErrorAction Stop).$name)) }
    catch { return $false }
}
function Read-CfgRaw {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    try { return (Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}
function Format-Size([long]$n) {
    if ($n -ge 1GB) { return ('{0:N2} GB' -f ($n / 1GB)) }
    if ($n -ge 1MB) { return ('{0:N1} MB' -f ($n / 1MB)) }
    if ($n -ge 1KB) { return ('{0:N0} KB' -f ($n / 1KB)) }
    return ("{0} B" -f $n)
}
function Get-StatusLines {
    $lines = @()
    $o = Read-CfgRaw
    $card = Get-RunExists 'CameraAutoBackup'
    $wifiRun = Get-RunExists 'CameraAutoBackupWifi'
    $w = if ($o -and $o.PSObject.Properties['wifi'] -and $o.wifi) { $o.wifi } else { $null }
    $wifiOn = [bool]($w -and $w.enabled)
    $lines += ('插卡自动监测：' + $(if ($card) { '已开启（开机自启 + 后台监听）' } else { '未开启' }))
    $lines += ('WiFi 自动监测：' + $(if ($wifiOn) { '已开启' } else { '未开启' }) + $(if ($wifiRun) { '（自启项已装）' } else { '' }))
    if ($o -and $o.DestinationRoot) {
        $dest = [string]$o.DestinationRoot
        $q = ''
        try { $q = (Split-Path -Qualifier $dest).TrimEnd(':') } catch { }
        $ready = [bool](Get-PSDrive -Name $q -ErrorAction SilentlyContinue)
        $lines += ('备份目录：' + $dest)
        $lines += ('备份盘 ' + $q + ': ' + $(if ($ready) { '在线' } else { '不在（请插上移动硬盘）' }))
        $ledger = Join-Path $dest '_导入台账.csv'
        if (Test-Path -LiteralPath $ledger) {
            $cnt = @(Import-Csv -LiteralPath $ledger -Encoding UTF8 -ErrorAction SilentlyContinue).Count
            $lines += ('台账记录：' + $cnt + ' 条')
        }
    } else {
        $lines += '尚未配置备份目录，请点「打开设置」选择。'
    }
    foreach ($f in @('watch.log', 'wifi.log')) {
        $p = Join-Path $ScriptDir $f
        if (Test-Path -LiteralPath $p) { $lines += ($f + '：' + (Format-Size (Get-Item -LiteralPath $p).Length)) }
    }
    return $lines
}

if ($SelfTest) {
    Get-StatusLines | ForEach-Object { Write-Host $_ }
    exit 0
}

# ---------------------------------------------------------------- 图形界面
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = '相机自动备份'
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.ClientSize = New-Object System.Drawing.Size(600, 560)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
$form.ShowInTaskbar = $true
$form.Add_Shown({
    $form.Activate(); $form.BringToFront(); $form.TopMost = $true
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 600
    $t.Add_Tick({ param($sender, $e) $form.TopMost = $false; $sender.Stop(); $sender.Dispose() })
    $t.Start()
})

$colorAcc  = [System.Drawing.Color]::FromArgb(0, 120, 215)
$colorHint = [System.Drawing.Color]::FromArgb(110, 118, 130)
$fontTitle = New-Object System.Drawing.Font('Microsoft YaHei UI', 13, [System.Drawing.FontStyle]::Bold)
$fontHint  = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
$fontMono  = New-Object System.Drawing.Font('Consolas', 9)

function New-Label([string]$text, $x, $y, $w = 200, $h = 22, $font = $null, $color = $null) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    if ($font) { $l.Font = $font }
    if ($color) { $l.ForeColor = $color }
    return $l
}
function New-Group([string]$text, $x, $y, $w, $h) {
    $g = New-Object System.Windows.Forms.GroupBox
    $g.Text = $text; $g.Location = New-Object System.Drawing.Point($x, $y)
    $g.Size = New-Object System.Drawing.Size($w, $h)
    $g.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    return $g
}
function New-Button([string]$text, $x, $y, $w, $h, [bool]$primary = $false) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.FlatStyle = 'Flat'
    if ($primary) { $b.BackColor = $colorAcc; $b.ForeColor = [System.Drawing.Color]::White }
    return $b
}

# 标题
$form.Controls.Add((New-Label '相机自动备份' 20 12 300 30 $fontTitle $colorAcc))
$form.Controls.Add((New-Label '插上卡、或连同一 WiFi，都会自动备份，无需手动点开始。' 20 44 560 20 $fontHint $colorHint))

# ---------- 状态 ----------
$g1 = New-Group '当前状态' 16 72 568 156
$txtStatus = New-Object System.Windows.Forms.TextBox
$txtStatus.Location = New-Object System.Drawing.Point(12, 26); $txtStatus.Size = New-Object System.Drawing.Size(544, 118)
$txtStatus.Multiline = $true; $txtStatus.ReadOnly = $true; $txtStatus.ScrollBars = 'Vertical'
$txtStatus.BorderStyle = 'None'; $txtStatus.BackColor = $form.BackColor
$txtStatus.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$g1.Controls.Add($txtStatus)
$form.Controls.Add($g1)

function Refresh-Status { $txtStatus.Lines = @(Get-StatusLines) }
Refresh-Status

# ---------- 操作 ----------
$g2 = New-Group '操作' 16 238 568 132
$btnSettings = New-Button '打开设置（备份目录 / 两个监测开关 / WiFi 选项）' 14 28 540 42 $true
$btnStatus   = New-Button '查看最近日志' 14 82 262 36
$btnMaint    = New-Button '维护（磁盘占用 / 压缩台账 / 清日志）' 292 82 262 36
$g2.Controls.Add($btnSettings); $g2.Controls.Add($btnStatus); $g2.Controls.Add($btnMaint)
$form.Controls.Add($g2)

# ---------- 输出 ----------
$g3 = New-Group '运行结果' 16 380 568 134
$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Location = New-Object System.Drawing.Point(12, 26); $txtOut.Size = New-Object System.Drawing.Size(544, 96)
$txtOut.Multiline = $true; $txtOut.ReadOnly = $true; $txtOut.ScrollBars = 'Vertical'
$txtOut.BackColor = [System.Drawing.Color]::White; $txtOut.Font = $fontMono
$g3.Controls.Add($txtOut)
$form.Controls.Add($g3)

# 底部
$btnRefresh = New-Button '刷新状态' 16 526 100 30
$btnClose   = New-Button '关闭' 496 526 88 30
$form.Controls.Add($btnRefresh); $form.Controls.Add($btnClose)
$btnClose.Add_Click({ $form.Close() })
$btnRefresh.Add_Click({ Refresh-Status })

$btnSettings.Add_Click({
    if (Test-Path -LiteralPath $SettingsUi) {
        & $PsExe -NoProfile -ExecutionPolicy Bypass -File $SettingsUi
        Refresh-Status
    } else {
        [System.Windows.Forms.MessageBox]::Show('缺少 设置.ps1', '出错', 'OK', 'Error')
    }
})

$btnStatus.Add_Click({
    $lines = @('=== watch.log 最近 15 行 ===')
    $wl = Join-Path $ScriptDir 'watch.log'
    if (Test-Path -LiteralPath $wl) { $lines += @(Get-Content -LiteralPath $wl -Tail 15 -Encoding UTF8) }
    $lines += @('', '=== wifi.log 最近 15 行 ===')
    $wfl = Join-Path $ScriptDir 'wifi.log'
    if (Test-Path -LiteralPath $wfl) { $lines += @(Get-Content -LiteralPath $wfl -Tail 15 -Encoding UTF8) }
    $txtOut.Lines = $lines
})

$btnMaint.Add_Click({
    $o = Read-CfgRaw
    $lines = @('=== 磁盘占用盘点 ===', '工具目录：')
    foreach ($f in @('watch.log', 'watch-state.json', 'config.json', 'wifi.log')) {
        $p = Join-Path $ScriptDir $f
        if (Test-Path -LiteralPath $p) { $lines += ('  ' + $f + '  ' + (Format-Size (Get-Item -LiteralPath $p).Length)) }
    }
    if ($o -and $o.DestinationRoot) {
        $lines += ('备份目录：' + $o.DestinationRoot)
        foreach ($f in @('_导入台账.csv', '_导入总表.csv', '_自动导入日志.txt')) {
            $p = Join-Path $o.DestinationRoot $f
            if (Test-Path -LiteralPath $p) { $lines += ('  ' + $f + '  ' + (Format-Size (Get-Item -LiteralPath $p).Length)) }
        }
    }
    $txtOut.Lines = $lines
    $choice = [System.Windows.Forms.MessageBox]::Show(
        '压缩台账 = 去掉重复行（安全）；清空日志 = 删除 watch.log。' + [Environment]::NewLine +
        '「是」压缩台账，「否」清空日志，「取消」不做。',
        '维护', 'YesNoCancel', 'Question')
    if ($choice -eq 'Yes') {
        if (Test-Path -LiteralPath $ImportPath) {
            $out = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $ImportPath -CompactLedger 2>&1
            $txtOut.AppendText([Environment]::NewLine + '=== 压缩台账 ===' + [Environment]::NewLine + ($out -join [Environment]::NewLine))
        }
        Refresh-Status
    } elseif ($choice -eq 'No') {
        $n = 0
        foreach ($f in @('watch.log', 'watch.log.1', 'watch.log.2', 'watch.log.3')) {
            $p = Join-Path $ScriptDir $f
            if (Test-Path -LiteralPath $p) { try { [System.IO.File]::Delete($p); $n++ } catch { } }
        }
        $txtOut.AppendText([Environment]::NewLine + ('已清空 ' + $n + ' 个监听日志文件。'))
        Refresh-Status
    }
})

[void]$form.ShowDialog()

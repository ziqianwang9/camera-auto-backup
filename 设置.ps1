<#
.SYNOPSIS
    相机自动备份 —— 图形化设置窗口（双击「设置.bat」打开）。

.DESCRIPTION
    用 Windows 自带的 WinForms 做的配置界面，不需要 Python 或第三方库。
    可以图形化修改：备份目录、目录结构、归档事件名、插卡监测开关、
    WiFi 监测开关，以及 WiFi 拉取范围 / 轮询间隔 / 相机地址。
    开关变动时会同步调用 setup-autostart.ps1 / wifi-import.ps1 安装或
    移除对应的开机自启项与监听进程，不需要手动改 config.json。

.PARAMETER SelfTest
    不显示窗口，仅测试配置读写（原样读回写回，不动自启项），用于验证。
#>
[CmdletBinding()]
param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$ConfigPath = Join-Path $ScriptDir 'config.json'
$SetupPath  = Join-Path $ScriptDir 'setup-autostart.ps1'
$WifiPath   = Join-Path $ScriptDir 'wifi-import.ps1'
$RunKey     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$PsExe      = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Get-RunExists([string]$name) {
    try {
        $v = Get-ItemProperty -Path $RunKey -Name $name -ErrorAction Stop
        return (-not [string]::IsNullOrWhiteSpace([string]$v.$name))
    } catch { return $false }
}

function Read-CfgRaw {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    try { return (Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Write-CfgRaw($obj) {
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($ConfigPath, ($obj | ConvertTo-Json -Depth 8), $enc)
}

# 读取当前全部设置（供界面加载与自豪测试）
function Get-CurrentSettings {
    $o = Read-CfgRaw
    $w = if ($o -and $o.PSObject.Properties['wifi'] -and $o.wifi) { $o.wifi } else { $null }
    $get = [pscustomobject]@{
        DestinationRoot = $(if ($o) { [string]$o.DestinationRoot } else { '' })
        Structure       = $(if ($o -and $o.Structure) { [string]$o.Structure } else { 'Year' })
        EventName       = $(if ($o -and $o.EventName) { [string]$o.EventName } else { '自动导入' })
        Configured      = $(if ($o) { [bool]$o.Configured } else { $false })
        CardEnabled     = (Get-RunExists 'CameraAutoBackup')
        WifiEnabled     = $(if ($w) { [bool]$w.enabled } else { $false })
        WifiRunExists   = (Get-RunExists 'CameraAutoBackupWifi')
        IncludeArw      = $(if ($w -and $w.PSObject.Properties['include_arw']) { [bool]$w.include_arw } else { $true })
        IncludeMp4      = $(if ($w -and $w.PSObject.Properties['include_mp4']) { [bool]$w.include_mp4 } else { $true })
        PollSeconds     = $(if ($w -and $w.PSObject.Properties['poll_seconds']) { [int]$w.poll_seconds } else { 30 })
        CameraUrl       = $(if ($w -and $w.PSObject.Properties['camera_url']) { [string]$w.camera_url } else { '' })
        WifiPort        = $(if ($w -and $w.PSObject.Properties['port']) { [int]$w.port } else { 8080 })
    }
    return $get
}

# 调用同目录的辅助脚本（隐藏控制台、等待完成）
function Invoke-Helper([string]$script, [string]$sw) {
    if (-not (Test-Path -LiteralPath $script)) { throw ('缺少脚本：' + $script) }
    $cmd = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $script)
    if ($sw) { $cmd += $sw }
    & $PsExe @cmd 2>&1 | Out-Null
    return $LASTEXITCODE
}

# 保存全部设置；$changeAutostart=false 时只写配置、不动自启项（SelfTest 用）
function Save-AllSettings($new, $old, [bool]$changeAutostart) {
    if ([string]::IsNullOrWhiteSpace($new.DestinationRoot)) {
        throw '请先选择备份目录'
    }
    $o = Read-CfgRaw
    if (-not $o) {
        $o = [pscustomobject]@{ Version = 2; Configured = $true; DestinationRoot = ''; Structure = 'Year'; EventName = '自动导入'; LastUsed = '' }
    }
    $o.Configured      = $true
    $o.DestinationRoot = $new.DestinationRoot
    $o.Structure       = $new.Structure
    $o.EventName       = $new.EventName

    $w = if ($o.PSObject.Properties['wifi'] -and $o.wifi) { $o.wifi } else { [pscustomobject]@{} }
    $w | Add-Member -NotePropertyName enabled      -NotePropertyValue ([bool]$new.WifiEnabled) -Force
    $w | Add-Member -NotePropertyName include_arw  -NotePropertyValue ([bool]$new.IncludeArw) -Force
    $w | Add-Member -NotePropertyName include_mp4  -NotePropertyValue ([bool]$new.IncludeMp4) -Force
    $w | Add-Member -NotePropertyName poll_seconds -NotePropertyValue ([int]$new.PollSeconds) -Force
    $w | Add-Member -NotePropertyName camera_url   -NotePropertyValue ([string]$new.CameraUrl) -Force
    $port = $new.WifiPort
    $cu = ([string]$new.CameraUrl).Trim()
    if ($cu -match ':(\d+)$') { $port = [int]$Matches[1] }
    $w | Add-Member -NotePropertyName port -NotePropertyValue $port -Force
    $o | Add-Member -NotePropertyName wifi -NotePropertyValue $w -Force
    Write-CfgRaw $o

    $notes = @()
    if ($changeAutostart) {
        if ([bool]$new.CardEnabled -ne [bool]$old.CardEnabled) {
            $sw = if ($new.CardEnabled) { '-Install' } else { '-Uninstall' }
            [void](Invoke-Helper $SetupPath $sw)
            $notes += ('插卡监测已' + $(if ($new.CardEnabled) { '开启' } else { '关闭' }))
        }
        if ([bool]$new.WifiEnabled -ne [bool]$old.WifiEnabled) {
            $sw = if ($new.WifiEnabled) { '-Install' } else { '-Uninstall' }
            [void](Invoke-Helper $WifiPath $sw)
            $notes += ('WiFi 监测已' + $(if ($new.WifiEnabled) { '开启' } else { '关闭' }))
        }
    }
    return $notes
}

if ($SelfTest) {
    $old = Get-CurrentSettings
    $notes = Save-AllSettings $old $old $false
    $now = Get-CurrentSettings
    [pscustomobject]@{
        Configured  = $now.Configured
        DestinationRoot = $now.DestinationRoot
        Structure   = $now.Structure
        EventName   = $now.EventName
        CardEnabled = $now.CardEnabled
        WifiEnabled = $now.WifiEnabled
        PollSeconds = $now.PollSeconds
        Notes       = ($notes -join '; ')
    } | Format-List
    exit 0
}

# ---------------------------------------------------------------- 图形界面
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$old = Get-CurrentSettings

$form = New-Object System.Windows.Forms.Form
$form.Text = '相机自动备份 · 设置'
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.MinimizeBox = $true
$form.ClientSize = New-Object System.Drawing.Size(560, 600)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
$form.ShowInTaskbar = $true
# 打开时强制跳到最前并激活，避免被其它窗口盖住让用户以为没打开
$form.Add_Shown({
    $form.Activate()
    $form.BringToFront()
    $form.TopMost = $true
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 600
    # 用事件自带 $sender 停定时器：事件回调里读不到局部变量 $t，会报 null 并反复弹错
    $t.Add_Tick({ param($sender, $e) $form.TopMost = $false; $sender.Stop(); $sender.Dispose() })
    $t.Start()
})

$fontTitle = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
$fontHint  = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
$colorHint = [System.Drawing.Color]::FromArgb(110, 118, 130)
$colorAcc  = [System.Drawing.Color]::FromArgb(0, 120, 215)

function New-Label([string]$text, $x, $y, $w = 200, $h = 22, $font = $null, $color = $null) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    if ($font) { $l.Font = $font }
    if ($color) { $l.ForeColor = $color }
    $l.AutoSize = $false
    return $l
}
function New-Group([string]$text, $x, $y, $w, $h) {
    $g = New-Object System.Windows.Forms.GroupBox
    $g.Text = $text; $g.Location = New-Object System.Drawing.Point($x, $y)
    $g.Size = New-Object System.Drawing.Size($w, $h)
    $g.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    return $g
}

# 标题
$form.Controls.Add((New-Label '相机自动备份 · 设置' 20 12 400 28 $fontTitle $colorAcc))
$form.Controls.Add((New-Label '改完点「保存」，两个监测开关会立即生效并同步开机自启。' 20 40 520 20 $fontHint $colorHint))

# ---------- 备份位置 ----------
$g1 = New-Group '备份位置' 16 70 528 126
$g1.Controls.Add((New-Label '备份目录（照片、视频、台账都放这里）' 12 24 360 20))
$txtDest = New-Object System.Windows.Forms.TextBox
$txtDest.Location = New-Object System.Drawing.Point(12, 48); $txtDest.Size = New-Object System.Drawing.Size(410, 26)
$txtDest.Text = $old.DestinationRoot
$g1.Controls.Add($txtDest)
$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = '浏览…'; $btnBrowse.Location = New-Object System.Drawing.Point(430, 47); $btnBrowse.Size = New-Object System.Drawing.Size(84, 27)
$g1.Controls.Add($btnBrowse)
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择备份目录（建议选移动硬盘里一个固定文件夹）'
    if ($txtDest.Text -and (Test-Path -LiteralPath $txtDest.Text)) { $dlg.SelectedPath = $txtDest.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtDest.Text = $dlg.SelectedPath }
})

$g1.Controls.Add((New-Label '目录结构' 12 82 80 22))
$cmbStruct = New-Object System.Windows.Forms.ComboBox
$cmbStruct.Location = New-Object System.Drawing.Point(96, 80); $cmbStruct.Size = New-Object System.Drawing.Size(150, 26)
$cmbStruct.DropDownStyle = 'DropDownList'
[void]$cmbStruct.Items.Add('按年份分文件夹（Year）')
[void]$cmbStruct.Items.Add('按日期平铺（Flat）')
$cmbStruct.SelectedIndex = $(if ($old.Structure -eq 'Flat') { 1 } else { 0 })
$g1.Controls.Add($cmbStruct)

$g1.Controls.Add((New-Label '归档事件名' 270 82 80 22))
$txtEvent = New-Object System.Windows.Forms.TextBox
$txtEvent.Location = New-Object System.Drawing.Point(354, 80); $txtEvent.Size = New-Object System.Drawing.Size(160, 26)
$txtEvent.Text = $old.EventName
$g1.Controls.Add($txtEvent)
$form.Controls.Add($g1)

# ---------- 两个监测开关 ----------
$g2 = New-Group '自动监测开关' 16 206 528 106
$chkCard = New-Object System.Windows.Forms.CheckBox
$chkCard.Text = '插卡自动监测（相机插 USB 读卡器时自动备份）'
$chkCard.Location = New-Object System.Drawing.Point(14, 26); $chkCard.Size = New-Object System.Drawing.Size(500, 24)
$chkCard.Checked = [bool]$old.CardEnabled
$g2.Controls.Add($chkCard)
$chkWifi = New-Object System.Windows.Forms.CheckBox
$chkWifi.Text = 'WiFi 自动监测（相机连同一 WiFi 时自动拉取新照片）'
$chkWifi.Location = New-Object System.Drawing.Point(14, 54); $chkWifi.Size = New-Object System.Drawing.Size(500, 24)
$chkWifi.Checked = [bool]$old.WifiEnabled
$g2.Controls.Add($chkWifi)
$g2.Controls.Add((New-Label '关闭任一开关即停掉对应监测与开机自启，不影响已备份的照片。' 14 80 500 20 $fontHint $colorHint))
$form.Controls.Add($g2)

# ---------- WiFi 详细设置 ----------
$g3 = New-Group 'WiFi 详细设置' 16 322 528 196
$chkArw = New-Object System.Windows.Forms.CheckBox
$chkArw.Text = '拉取 RAW（ARW）'; $chkArw.Location = New-Object System.Drawing.Point(14, 26); $chkArw.Size = New-Object System.Drawing.Size(160, 24)
$chkArw.Checked = [bool]$old.IncludeArw
$g3.Controls.Add($chkArw)
$chkMp4 = New-Object System.Windows.Forms.CheckBox
$chkMp4.Text = '拉取视频（MP4）'; $chkMp4.Location = New-Object System.Drawing.Point(180, 26); $chkMp4.Size = New-Object System.Drawing.Size(160, 24)
$chkMp4.Checked = [bool]$old.IncludeMp4
$g3.Controls.Add($chkMp4)

$g3.Controls.Add((New-Label '后台轮询间隔（秒，10~3600，默认 30）' 14 62 280 22))
$numPoll = New-Object System.Windows.Forms.NumericUpDown
$numPoll.Location = New-Object System.Drawing.Point(300, 60); $numPoll.Size = New-Object System.Drawing.Size(100, 26)
$numPoll.Minimum = 10; $numPoll.Maximum = 3600; $numPoll.Value = [Math]::Max(10, [Math]::Min(3600, $old.PollSeconds))
$g3.Controls.Add($numPoll)

$g3.Controls.Add((New-Label '相机固定地址（留空 = 自动扫描局域网）' 14 100 340 22))
$txtCamUrl = New-Object System.Windows.Forms.TextBox
$txtCamUrl.Location = New-Object System.Drawing.Point(14, 126); $txtCamUrl.Size = New-Object System.Drawing.Size(496, 26)
$txtCamUrl.Text = $old.CameraUrl
$g3.Controls.Add($txtCamUrl)
$g3.Controls.Add((New-Label '需要相机装 Nolan 插件并开启「无线文件共享」；自动扫描一般不用填地址。' 14 158 500 30 $fontHint $colorHint))
$form.Controls.Add($g3)

# ---------- 底部按钮 ----------
$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = '保存设置'; $btnSave.Location = New-Object System.Drawing.Point(340, 536); $btnSave.Size = New-Object System.Drawing.Size(100, 34)
$btnSave.BackColor = $colorAcc; $btnSave.ForeColor = [System.Drawing.Color]::White
$btnSave.FlatStyle = 'Flat'
$btnCancel = New-Object System.Windows.Forms.Button
$btnCancel.Text = '取消'; $btnCancel.Location = New-Object System.Drawing.Point(452, 536); $btnCancel.Size = New-Object System.Drawing.Size(90, 34)
$form.Controls.Add($btnSave); $form.Controls.Add($btnCancel)
$btnCancel.Add_Click({ $form.Close() })

$btnSave.Add_Click({
    $new = [pscustomobject]@{
        DestinationRoot = $txtDest.Text.Trim()
        Structure       = $(if ($cmbStruct.SelectedIndex -eq 1) { 'Flat' } else { 'Year' })
        EventName       = $(if ($txtEvent.Text.Trim()) { $txtEvent.Text.Trim() } else { '自动导入' })
        CardEnabled     = [bool]$chkCard.Checked
        WifiEnabled     = [bool]$chkWifi.Checked
        IncludeArw      = [bool]$chkArw.Checked
        IncludeMp4      = [bool]$chkMp4.Checked
        PollSeconds     = [int]$numPoll.Value
        CameraUrl       = $txtCamUrl.Text.Trim()
        WifiPort        = $old.WifiPort
    }
    try {
        $notes = Save-AllSettings $new $old $true
        $msg = '设置已保存。'
        if ($notes.Count -gt 0) { $msg += "`n" + ($notes -join '；') }
        [System.Windows.Forms.MessageBox]::Show($msg, '保存成功', 'OK', 'Information')
        $form.Close()
    } catch {
        [System.Windows.Forms.MessageBox]::Show(('保存失败：' + $_.Exception.Message), '出错', 'OK', 'Error')
    }
})

[void]$form.ShowDialog()

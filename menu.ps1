<#
.SYNOPSIS
    相机卡备份工具 —— 统一入口。新用户从这里开始。

.DESCRIPTION
    第一次用：双击「启动.bat」，它会带你配好备份位置，之后插卡就能自动备份。
    老用户改路径：菜单里选「修改备份位置」，台账会一起搬过去，不会重复导入。

.PARAMETER Reset
    把配置清空成「全新未配置」状态（发布给别人的时候用）。
    台账和已经备份的照片一律不动。

.PARAMETER FirstRun
    只执行首次配置向导，配完直接退出（供图形主界面在首次启动时调用）。
#>

[CmdletBinding()]
param([switch]$Reset, [switch]$FirstRun)

$ErrorActionPreference = 'Continue'

$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$ConfigPath   = Join-Path $ScriptDir 'config.json'
$ImportScript = Join-Path $ScriptDir 'import-camera.ps1'
$WatchScript  = Join-Path $ScriptDir 'watch-camera.ps1'
$SetupScript  = Join-Path $ScriptDir 'setup-autostart.ps1'
$RunKey       = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$ValueName    = 'CameraAutoBackup'

function Format-Size([double]$b) {
    if ($b -ge 1TB) { return ('{0:N2} TB' -f ($b / 1TB)) }
    if ($b -ge 1GB) { return ('{0:N1} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return ('{0:N0} B' -f $b)
}

function Read-Line([string]$prompt, [string]$default = '') {
    $v = Read-Host $prompt
    if ([string]::IsNullOrWhiteSpace($v)) { return $default }
    return $v.Trim()
}

function Write-Rule { Write-Host '  ----------------------------------------------------------------' -ForegroundColor DarkGray }

# ---------------------------------------------------------------- 配置
function Get-Cfg {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    try {
        $o = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $o.PSObject.Properties['Configured']) { return $null }
        if ($o.Configured -ne $true) { return $null }
        if (-not $o.DestinationRoot) { return $null }
        return $o
    } catch { return $null }
}

function Save-Cfg($o) {
    $o.Version = 2
    $o.Configured = $true
    $o.LastUsed = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $json = $o | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($ConfigPath, $json, (New-Object System.Text.UTF8Encoding($true)))
}

function New-BlankConfig {
    $o = [pscustomobject]@{
        Version = 2; Configured = $false
        SourceDrive = ''; SourceLabel = ''
        DestinationRoot = ''; Structure = 'Year'
        EventName = '自动导入'; LastUsed = ''
    }
    [System.IO.File]::WriteAllText($ConfigPath, ($o | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($true)))
}

function Get-AutostartValue {
    try { $v = Get-ItemProperty -Path $RunKey -Name $ValueName -ErrorAction Stop; return [string]$v.$ValueName }
    catch { return '' }
}

# ---------------------------------------------------------------- 磁盘
function Get-AllDisks {
    $out = @()
    $dl = @(Get-CimInstance Win32_LogicalDisk -ErrorAction SilentlyContinue |
            Where-Object { $_.DriveType -eq 2 -or $_.DriveType -eq 3 })
    foreach ($d in $dl) {
        $out += [pscustomobject]@{
            Root  = $d.DeviceID + '\'
            Label = [string]$d.VolumeName
            Free  = [int64]$d.FreeSpace
            Type  = $(if ($d.DriveType -eq 2) { '可移动' } else { '本地' })
        }
    }
    return @($out | Sort-Object Root)
}

function Select-Folder([string]$leaf) {
    $disks = @(Get-AllDisks)
    Write-Host ''
    Write-Host '  可选磁盘：' -ForegroundColor Cyan
    foreach ($d in $disks) {
        $lab = $d.Label
        if (-not $lab) { $lab = '(无卷标)' }
        Write-Host ("   {0}  {1}  可用 {2,10}  {3}" -f $d.Root, $d.Type, (Format-Size $d.Free), $lab)
    }
    $big = ($disks | Sort-Object Free -Descending | Select-Object -First 1)
    $suggest = ''
    if ($big) { $suggest = Join-Path $big.Root $leaf }
    Write-Host ''
    Write-Host ("  建议路径：{0}" -f $suggest) -ForegroundColor White
    $ans = Read-Line '  直接回车用它，或输入完整路径' $suggest
    if (-not $ans) { return '' }
    return $ans.TrimEnd('\')
}

function Test-DestUsable([string]$dest) {
    if (-not $dest) { return $false }
    $q = ''
    try { $q = (Split-Path -Qualifier $dest).TrimEnd(':') } catch { }
    if (-not $q) { Write-Host '  路径不合法，要写成 D:\照片 这样' -ForegroundColor Red; return $false }
    if (-not (Get-PSDrive -Name $q -ErrorAction SilentlyContinue)) {
        Write-Host ("  这台电脑上没有 {0}: 这个盘" -f $q) -ForegroundColor Red
        return $false
    }
    if (-not (Test-Path -LiteralPath $dest)) {
        $go = Read-Line ("  目录还不存在，创建 {0} ？(Y/n)" -f $dest) 'y'
        if ($go -match '^[Nn]') { return $false }
        try { New-Item -ItemType Directory -Path $dest -Force | Out-Null }
        catch { Write-Host ('  创建失败：' + $_.Exception.Message) -ForegroundColor Red; return $false }
    }
    try {
        $probe = Join-Path $dest ('.write-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        'ok' | Out-File -LiteralPath $probe -Encoding ASCII
        [System.IO.File]::Delete($probe)
    } catch {
        Write-Host '  这个目录写不进去（只读 / 权限不足 / 盘已满）' -ForegroundColor Red
        return $false
    }
    return $true
}

function Get-StructureMode([string]$root) {
    if (-not (Test-Path -LiteralPath $root)) { return 'Year' }
    $subs = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
              Where-Object { $_.Name -notmatch '^(\$|System Volume|\.)' })
    $years = @($subs | Where-Object { $_.Name -match '^\d{4}$' })
    if ($years.Count -gt 0) { return 'Year' }
    $dates = @($subs | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}' })
    if ($dates.Count -gt 0) { return 'Flat' }
    return 'Year'
}

# ---------------------------------------------------------------- 首次配置
function Invoke-FirstRun {
    Write-Host ''
    Write-Host '  首次使用 · 配三件事' -ForegroundColor White
    Write-Rule
    Write-Host '  ① 备份到哪个文件夹   ② 目录结构   ③ 要不要开机自启'
    Write-Host ''
    Write-Host '  相机卡现在不用插。以后插上，工具会自己认出它。' -ForegroundColor DarkGray
    Write-Host '  想反悔随时双击「重置为全新状态.bat」，从这一步重来。' -ForegroundColor DarkGray

    $dest = Select-Folder '相机素材备份'
    if (-not $dest) { Write-Host '  已取消' -ForegroundColor Yellow; return $false }
    if (-not (Test-DestUsable $dest)) { return $false }

    $mode = Get-StructureMode $dest
    Write-Host ''
    if ($mode -eq 'Year') {
        Write-Host '  目录结构：年份\日期_事件   （例：2026\2026-11-12_自动导入）' -ForegroundColor Green
    } else {
        Write-Host '  目录结构：日期_事件 直接放根下   （检测到这个目录已经是平铺的）' -ForegroundColor Green
    }

    Write-Host ''
    $auto = Read-Line '  要不要装「插卡自动备份」？(Y/n)' 'y'

    $cfg = [pscustomobject]@{
        Version = 2; Configured = $true
        SourceDrive = ''; SourceLabel = ''
        DestinationRoot = $dest; Structure = $mode
        EventName = '自动导入'; LastUsed = ''
    }
    Save-Cfg $cfg

    Write-Host ''
    Write-Host '  配置完成' -ForegroundColor Green
    Write-Rule
    Write-Host ("   备份到：{0}" -f $dest)
    Write-Host '   相机卡：每次插上自动识别，不用指定盘符'

    if ($auto -match '^[Yy]') {
        Write-Host ''
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SetupScript -Install
    }
    return $true
}

# ---------------------------------------------------------------- 改备份位置
function Invoke-ChangeDest {
    $cfg = Get-Cfg
    if (-not $cfg) { Write-Host '  还没配置过，先走首次配置' -ForegroundColor Yellow; return }
    $old = [string]$cfg.DestinationRoot
    Write-Host ''
    Write-Host ("  当前备份位置：{0}" -f $old) -ForegroundColor White

    $dest = Select-Folder '相机素材备份'
    if (-not $dest) { Write-Host '  已取消' -ForegroundColor Yellow; return }
    if ($dest.TrimEnd('\') -eq $old.TrimEnd('\')) { Write-Host '  跟原来一样，没有改动' -ForegroundColor Yellow; return }
    if (-not (Test-DestUsable $dest)) { return }

    # 台账跟着走，否则新位置没有历史记录，下次插卡会全量重导一遍
    $carry = @('_导入台账.csv', '_导入总表.csv', '_自动导入日志.txt')
    $copied = @()
    $skipped = @()
    foreach ($f in $carry) {
        $s = Join-Path $old $f
        $t = Join-Path $dest $f
        if (-not (Test-Path -LiteralPath $s)) { continue }
        if (Test-Path -LiteralPath $t) { $skipped += $f; continue }
        try { Copy-Item -LiteralPath $s -Destination $t -Force; $copied += $f } catch { }
    }

    $cfg.DestinationRoot = $dest
    $cfg.Structure = Get-StructureMode $dest
    Save-Cfg $cfg

    Write-Host ''
    Write-Host '  已切换备份位置' -ForegroundColor Green
    Write-Rule
    Write-Host ("   新的：{0}" -f $dest)
    if ($copied.Count -gt 0) {
        Write-Host ("   台账已复制过去：{0}" -f ($copied -join '、')) -ForegroundColor Green
        Write-Host '   所以不会把已经导过的照片再导一遍。' -ForegroundColor DarkGray
    }
    if ($skipped.Count -gt 0) {
        Write-Host ("   新位置本来就有，没覆盖：{0}" -f ($skipped -join '、')) -ForegroundColor Yellow
    }
    Write-Host ''
    Write-Host ("   注意：旧位置里的照片不会自动搬。要合并请自己拷过去，") -ForegroundColor Yellow
    Write-Host ("         或者留在 {0} 当归档。" -f $old) -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 维护
function Invoke-Maintenance {
    $cfg = Get-Cfg
    Write-Host ''
    Write-Host '  磁盘占用盘点' -ForegroundColor White
    Write-Rule

    Write-Host '  工具目录：' -ForegroundColor Cyan
    Get-ChildItem -LiteralPath $ScriptDir -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(watch\.log|watch-state\.json|config\.json)' } |
        Sort-Object Name | ForEach-Object {
            Write-Host ("     {0,-22} {1,10}" -f $_.Name, (Format-Size $_.Length))
        }

    if ($cfg) {
        $root = [string]$cfg.DestinationRoot
        Write-Host ("  备份目录：{0}" -f $root) -ForegroundColor Cyan
        foreach ($f in @('_导入台账.csv', '_导入总表.csv', '_自动导入日志.txt')) {
            $p = Join-Path $root $f
            if (Test-Path -LiteralPath $p) {
                $len = (Get-Item -LiteralPath $p).Length
                $n = 0
                if ($f -ne '_自动导入日志.txt') { $n = @(Get-Content -LiteralPath $p -Encoding UTF8).Count }
                if ($n -gt 0) { Write-Host ("     {0,-22} {1,10}   {2} 行" -f $f, (Format-Size $len), $n) }
                else { Write-Host ("     {0,-22} {1,10}" -f $f, (Format-Size $len)) }
            }
        }
        $empty = @(Get-ChildItem -LiteralPath $root -Directory -Recurse -Force -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}' } |
                   Where-Object { @(Get-ChildItem -LiteralPath $_.FullName -Recurse -File -Force -ErrorAction SilentlyContinue |
                                    Where-Object { $_.Name -ne '_导入记录.txt' }).Count -eq 0 })
        if ($empty.Count -gt 0) {
            Write-Host ("     空日期目录：{0} 个（都是导入中途中断留下的，可以直接删）" -f $empty.Count) -ForegroundColor Yellow
            $empty | Select-Object -First 5 | ForEach-Object { Write-Host ('       ' + $_.FullName) -ForegroundColor DarkGray }
        }
    }

    Write-Host ''
    Write-Host '  [1] 压缩台账（去掉重复行）' -ForegroundColor White
    Write-Host '  [2] 清空监听日志' -ForegroundColor White
    Write-Host '  [0] 返回' -ForegroundColor White
    $c = Read-Line '  选哪个？' '0'
    if ($c -eq '1' -and $cfg) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ImportScript -CompactLedger
    } elseif ($c -eq '2') {
        foreach ($f in @('watch.log', 'watch.log.1', 'watch.log.2', 'watch.log.3')) {
            $p = Join-Path $ScriptDir $f
            if (Test-Path -LiteralPath $p) {
                try { [System.IO.File]::Delete($p); Write-Host ("  已删除 {0}" -f $f) -ForegroundColor Green } catch { }
            }
        }
    }
}

# ---------------------------------------------------------------- 界面
function Show-Header {
    $cfg = Get-Cfg
    $auto = Get-AutostartValue
    Clear-Host
    Write-Host ''
    Write-Host '  ================================================================' -ForegroundColor White
    Write-Host '                    相 机 卡 备 份 工 具' -ForegroundColor White
    Write-Host '  ================================================================' -ForegroundColor White
    if ($cfg) {
        $dest = [string]$cfg.DestinationRoot
        $q = ''
        try { $q = (Split-Path -Qualifier $dest).TrimEnd(':') } catch { }
        $ready = [bool](Get-PSDrive -Name $q -ErrorAction SilentlyContinue)
        Write-Host ("   备份到  ：{0}" -f $dest)
        Write-Host ("   相机卡  ：自动识别（不用指定盘符）")
        Write-Host ("   自启动  ：{0}" -f $(if ($auto) { '已安装' } else { '未安装' })) -ForegroundColor $(if ($auto) { 'Green' } else { 'Yellow' })
        if (-not $ready) {
            Write-Host ("   [!] 备份位置所在的 {0}: 盘现在不在。" -f $q) -ForegroundColor Yellow
            Write-Host '       自己的移动硬盘 -> 插上就好；别人给你的配置 -> 用 [2] 改到自己盘上' -ForegroundColor DarkGray
        }
    } else {
        Write-Host '   还没配置过，先走一次首次配置' -ForegroundColor Yellow
    }
    Write-Host ''
}

function Show-Menu {
    Write-Host '  [1] 立即备份一次（卡要插着）'
    Write-Host '  [2] 修改备份位置'
    Write-Host '  [3] 查看运行状态 / 最近日志'
    Write-Host '  [4] 开启开机自启（并立即启动监听）'
    Write-Host '  [5] 关闭开机自启（并停止监听）'
    Write-Host '  [6] 维护（磁盘占用 / 压缩台账 / 清日志）'
    Write-Host '  [7] WiFi 无线备份（相机连同一 WiFi 拉照片）'
    Write-Host '  [8] 图形化设置（窗口里改备份目录、两个监测开关、WiFi 选项）'
    Write-Host '  [0] 退出'
    Write-Host ''
}

# ---------------------------------------------------------------- WiFi 无线备份
$WifiScript = Join-Path $ScriptDir 'wifi-import.ps1'

function Read-WifiRaw {
    $o = $null
    try { $o = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    $w = [ordered]@{ enabled = $false; camera_url = ''; port = 8080; poll_seconds = 30; include_arw = $true; include_mp4 = $true; event_name = '' }
    if ($o -and $o.PSObject.Properties['wifi'] -and $o.wifi) {
        foreach ($k in @($w.Keys)) { if ($o.wifi.PSObject.Properties[$k] -and $null -ne $o.wifi.$k) { $w[$k] = $o.wifi.$k } }
    }
    return $w
}

function Save-WifiRaw($w) {
    $o = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $o.PSObject.Properties['wifi'] -or -not $o.wifi) {
        $o | Add-Member -NotePropertyName wifi -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    foreach ($k in @($w.Keys)) { $o.wifi | Add-Member -NotePropertyName $k -NotePropertyValue $w[$k] -Force }
    [System.IO.File]::WriteAllText($ConfigPath, ($o | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
}

function Invoke-WifiMenu {
    if (-not (Test-Path -LiteralPath $WifiScript)) {
        Write-Host '  缺少 wifi-import.ps1，无法使用 WiFi 功能' -ForegroundColor Red
        $null = Read-Line '  按回车返回菜单' ''
        return
    }
    while ($true) {
        Clear-Host
        Write-Host ''
        Write-Host '  WiFi 无线备份（相机与电脑连同一个家里 WiFi，无需插卡）' -ForegroundColor White
        Write-Host '  需要 Nolan 插件已开启「无线文件共享」，且相机 WiFi 处于 STA（连家里路由器）模式。' -ForegroundColor DarkGray
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WifiScript -Status
        Write-Rule
        Write-Host '  [1] 立即拉取一次新照片（手动测试 / 临时补一次）' -ForegroundColor White
        Write-Host '  [2] 开启 WiFi 自动监听（开机自启 + 现在后台监听）' -ForegroundColor White
        Write-Host '  [3] 关闭 WiFi 自动监听（移除自启并停止监听）' -ForegroundColor White
        Write-Host '  [4] 指定 / 清除相机固定地址（默认自动扫描局域网）' -ForegroundColor White
        Write-Host '  [5] 设置拉取范围（RAW / MP4）与轮询间隔' -ForegroundColor White
        Write-Host '  [0] 返回主菜单' -ForegroundColor White
        Write-Host ''
        $c = Read-Line '  请选择' '0'
        switch ($c) {
            '1' {
                Write-Host ''
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WifiScript -Once
                $null = Read-Line '  按回车返回' ''
            }
            '2' {
                Write-Host ''
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WifiScript -Install
                $null = Read-Line '  按回车返回' ''
            }
            '3' {
                Write-Host ''
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WifiScript -Uninstall
                $null = Read-Line '  按回车返回' ''
            }
            '4' {
                $u = Read-Line '  相机地址（如 http://192.168.1.66:8080），直接回车 = 恢复自动扫描' ''
                $w = Read-WifiRaw
                $w.camera_url = $u.Trim().TrimEnd('/')
                if ($w.camera_url -match ':(\d+)$') { $w.port = [int]$Matches[1] }
                Save-WifiRaw $w
                Write-Host '  已保存。' -ForegroundColor Green
                $null = Read-Line '  按回车继续' ''
            }
            '5' {
                $w = Read-WifiRaw
                $a = Read-Line ("  拉取 RAW(ARW)？当前 {0} (y/n)" -f $(if ($w.include_arw) { '开' } else { '关' })) $(if ($w.include_arw) { 'y' } else { 'n' })
                $m = Read-Line ("  拉取视频 MP4？当前 {0} (y/n)" -f $(if ($w.include_mp4) { '开' } else { '关' })) $(if ($w.include_mp4) { 'y' } else { 'n' })
                $p = Read-Line ("  后台轮询间隔秒数（当前 {0}，建议 30 以上）" -f $w.poll_seconds) ([string]$w.poll_seconds)
                $w.include_arw = ($a -match '^[Yy]')
                $w.include_mp4 = ($m -match '^[Yy]')
                $sec = 30
                if ([int]::TryParse($p, [ref]$sec) -and $sec -ge 10) { $w.poll_seconds = $sec }
                Save-WifiRaw $w
                Write-Host '  已保存（下次后台轮询生效）。' -ForegroundColor Green
                $null = Read-Line '  按回车继续' ''
            }
            '0' { return }
            default { }
        }
    }
}

# ---------------------------------------------------------------- 主流程
if ($Reset) {
    Write-Host ''
    Write-Host '  把配置清空成「全新未配置」状态。' -ForegroundColor Yellow
    Write-Host '  台账和已经备份的照片不会被删。' -ForegroundColor Yellow
    Write-Host ''
    $c = Read-Line '  确认请输入 RESET（大写），其他任何输入都取消' ''
    if ($c -ne 'RESET') { Write-Host '  已取消' -ForegroundColor Yellow; exit 0 }
    New-BlankConfig
    Write-Host '  已重置。现在把这个文件夹整个拷给别人，就是干净的初始状态。' -ForegroundColor Green
    exit 0
}

$cfg = Get-Cfg
if ($FirstRun) {
    if ($cfg) { exit 0 }   # 已配置过，不必重复向导
    Show-Header
    $ok = Invoke-FirstRun
    if (-not $ok) { Write-Host ''; exit 1 }
    exit 0
}
if (-not $cfg) {
    Show-Header
    $ok = Invoke-FirstRun
    if (-not $ok) { Write-Host ''; exit 1 }
    $null = Read-Line '  按回车继续' ''
}

while ($true) {
    Show-Header
    Show-Menu
    $choice = Read-Line '  请选择' '0'

    switch ($choice) {
        '1' {
            Write-Host ''
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ImportScript
            $null = Read-Line '  按回车返回菜单' ''
        }
        '2' { Invoke-ChangeDest; $null = Read-Line '  按回车返回菜单' '' }
        '3' {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WatchScript -Status
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SetupScript -Status
            $null = Read-Line '  按回车返回菜单' ''
        }
        '4' {
            Write-Host ''
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SetupScript -Install
            $null = Read-Line '  按回车返回菜单' ''
        }
        '5' {
            Write-Host ''
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SetupScript -Uninstall
            $null = Read-Line '  按回车返回菜单' ''
        }
        '6' { Invoke-Maintenance; $null = Read-Line '  按回车返回菜单' '' }
        '7' { Invoke-WifiMenu }
        '8' {
            $ui = Join-Path $ScriptDir '设置.ps1'
            if (Test-Path -LiteralPath $ui) {
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ui
            } else {
                Write-Host '  缺少 设置.ps1' -ForegroundColor Red
                $null = Read-Line '  按回车返回菜单' ''
            }
        }
        '0' { exit 0 }
        default { }
    }
}

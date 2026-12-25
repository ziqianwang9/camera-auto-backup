<#
.SYNOPSIS
    相机 WiFi 无线备份（同一 WiFi 从相机拉照片到移动硬盘）。

.DESCRIPTION
    配合 Nolan ZVE10-Plugin 的「无线文件共享（HTTP）」模块使用（相机需处于 STA 模式并开启共享）。
    电脑作为拉取方：自动在局域网内发现相机（也可在配置里固定相机地址），读取卡内文件列表，
    对照现有 _导入台账.csv 只下载没导过的新文件到临时暂存目录（保持 DCIM\ 原相对路径），
    然后调用本工具现成的 import-camera.ps1 完成按日期归档、写台账与气泡通知。

    与插卡自动备份的关系：
      - 完全共用同一本 _导入台账.csv，判重键同为「DCIM 相对路径小写 + 文件大小」，
        因此同一张照片走 WiFi 导过、以后再插读卡器也不会重复导（反之亦然）。
      - 全程只从相机 HTTP 下载读取，不删卡内任何文件。
      - 本脚本使用独立的互斥锁与自启项，与读卡监听器互不冲突、互不影响。

.PARAMETER Once
    立即拉取一轮后退出（手动拉一次 / 菜单里测试用，不要求后台开关已开启）。

.PARAMETER Install
    开启 WiFi 后台自动监听：写入自启项 CameraAutoBackupWifi，并把 wifi.enabled 置 true，立即启动一次监听。

.PARAMETER Uninstall
    关闭 WiFi 后台自动监听：移除自启项、结束本模块的监听进程，并把 wifi.enabled 置 false（不动读卡监听）。

.PARAMETER Status
    只显示 WiFi 监听自启/运行状态与当前配置。

.PARAMETER CameraUrl
    临时指定相机 HTTP 地址（如 http://192.168.1.66:8080），优先于配置与自动扫描。

.EXAMPLE
    .\wifi-import.ps1 -Once
    .\wifi-import.ps1 -Install
    .\wifi-import.ps1 -Status
#>

[CmdletBinding()]
param(
    [switch]$Once,
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Status,
    [string]$CameraUrl = '',
    [string]$ConfigPath = '',
    [switch]$NoBalloon
)

$ErrorActionPreference = 'Continue'

$ScriptDir   = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $ScriptDir 'config.json' }
$ImportPath  = Join-Path $ScriptDir 'import-camera.ps1'
$VbsPath     = Join-Path $ScriptDir '启动WiFi监听.vbs'
$LogPath     = Join-Path $ScriptDir 'wifi.log'
$RunKey      = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$ValueName   = 'CameraAutoBackupWifi'
$MutexName   = 'Local\CameraAutoBackupWifi'

# 监听进程内的运行态（仅常驻模式使用，-Once 不影响）
$script:LastCamUrl = ''
$script:LastScanAt = [datetime]::MinValue
$script:CamOnline  = $false
$script:LastDriveWarnAt = [datetime]::MinValue

# ---------------------------------------------------------------- 日志与气泡
function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg
    try { $line | Out-File -LiteralPath $LogPath -Encoding UTF8 -Append } catch { }
    if ($Once -or $Status -or $Install -or $Uninstall) { Write-Host ('  ' + $msg) }
}

function Show-Balloon([string]$title, [string]$text) {
    if ($NoBalloon) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $ni = New-Object System.Windows.Forms.NotifyIcon
        $ni.Icon = [System.Drawing.SystemIcons]::Information
        $ni.BalloonTipTitle = $title
        $ni.BalloonTipText = $text
        $ni.Visible = $true
        $ni.ShowBalloonTip(6000)
        Start-Sleep -Seconds 6
        $ni.Visible = $false
        $ni.Dispose()
    } catch { }
}

# ---------------------------------------------------------------- 配置
function Get-WifiCfg {
    $cfg = $null
    try {
        if (Test-Path -LiteralPath $ConfigPath) {
            $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        }
    } catch { }
    $w = [pscustomobject]@{
        enabled       = $false
        camera_url    = ''
        port          = 8080
        poll_seconds  = 30
        include_arw   = $true
        include_mp4   = $true
        event_name    = ''
    }
    if ($cfg -and $cfg.PSObject.Properties['wifi'] -and $cfg.wifi) {
        $src = $cfg.wifi
        foreach ($k in @($w.PSObject.Properties.Name)) {
            if ($src.PSObject.Properties[$k] -and $null -ne $src.$k) { $w.$k = $src.$k }
        }
    }
    return [pscustomobject]@{
        Root          = $(if ($cfg) { [string]$cfg.DestinationRoot } else { '' })
        EventName     = $(if ($w.event_name) { [string]$w.event_name } elseif ($cfg -and $cfg.EventName) { [string]$cfg.EventName } else { '自动导入' })
        Wifi          = $w
    }
}

function Set-WifiEnabled([bool]$val) {
    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $raw.PSObject.Properties['wifi'] -or -not $raw.wifi) {
        $raw | Add-Member -NotePropertyName wifi -NotePropertyValue ([pscustomobject]@{ enabled = $val }) -Force
    } else {
        $raw.wifi.enabled = $val
    }
    [System.IO.File]::WriteAllText($ConfigPath, ($raw | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
}

function Set-WifiSetting([string]$key, $value) {
    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $raw.PSObject.Properties['wifi'] -or -not $raw.wifi) {
        $raw | Add-Member -NotePropertyName wifi -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $raw.wifi | Add-Member -NotePropertyName $key -NotePropertyValue $value -Force
    [System.IO.File]::WriteAllText($ConfigPath, ($raw | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
}

function Get-RunValue {
    try { return [string](Get-ItemProperty -Path $RunKey -Name $ValueName -ErrorAction Stop).$ValueName }
    catch { return '' }
}

function Get-WifiProcess {
    return @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
             Where-Object { $_.CommandLine -and $_.CommandLine -match 'wifi-import\.ps1"?\s*$' -and [int]$_.ProcessId -ne $PID })
}

function Test-WifiLock {
    $m = $null
    try {
        $m = New-Object System.Threading.Mutex($false, $MutexName)
        if ($m.WaitOne(0)) { try { $m.ReleaseMutex() } catch { }; return $false }
        return $true
    } catch {
        try { if ($m) { $m.ReleaseMutex() } } catch { }
        return $false
    } finally { if ($m) { try { $m.Dispose() } catch { } } }
}

if ($Status) {
    $c = Get-WifiCfg
    $rv = Get-RunValue
    Write-Host ''
    Write-Host '  WiFi 无线备份 · 状态' -ForegroundColor White
    Write-Host '  --------------------------------------------------'
    Write-Host ("   自动监听开关：{0}" -f $(if ($c.Wifi.enabled) { '已开启' } else { '未开启' })) -ForegroundColor $(if ($c.Wifi.enabled) { 'Green' } else { 'Yellow' })
    Write-Host ("   开机自启项　：{0}" -f $(if ($rv) { '已安装' } else { '未安装' }))
    Write-Host ("   监听进程　　：{0}" -f $(if (Test-WifiLock) { '运行中' } else { '未运行' })) -ForegroundColor $(if (Test-WifiLock) { 'Green' } else { 'Yellow' })
    Write-Host ("   相机地址　　：{0}" -f $(if ($c.Wifi.camera_url) { $c.Wifi.camera_url } else { '自动扫描局域网' }))
    Write-Host ("   拉取范围　　：JPG" + $(if ($c.Wifi.include_arw) { ' + ARW(RAW)' }) + $(if ($c.Wifi.include_mp4) { ' + MP4' }))
    Write-Host ("   归档事件名　：{0}（备份到：{1}）" -f $c.EventName, $c.Root)
    Write-Host ''
    exit 0
}

if ($Uninstall) {
    if (Get-RunValue) {
        Remove-ItemProperty -Path $RunKey -Name $ValueName -ErrorAction SilentlyContinue
        Write-Host '  已移除 WiFi 自启项（读卡备份自启不受影响）' -ForegroundColor Green
    } else {
        Write-Host '  本来就没有 WiFi 自启项' -ForegroundColor Yellow
    }
    $procs = @(Get-WifiProcess)
    foreach ($p in $procs) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; Write-Host ("  已停止 WiFi 监听 PID {0}" -f $p.ProcessId) -ForegroundColor Green } catch { }
    }
    if (Test-Path -LiteralPath $ConfigPath) { Set-WifiEnabled $false }
    Write-Host '  WiFi 自动监听已关闭（菜单里仍可手动「拉取一次」）。' -ForegroundColor Yellow
    exit 0
}

if ($Install) {
    if (-not (Test-Path -LiteralPath $VbsPath)) {
        Write-Host '  缺少「启动WiFi监听.vbs」，无法安装' -ForegroundColor Red
        exit 1
    }
    if (Test-Path -LiteralPath $ConfigPath) { Set-WifiEnabled $true } else { Write-Host '  尚未配置过备份位置，先双击「启动.bat」配置' -ForegroundColor Red; exit 1 }
    $cmd = 'wscript.exe //B "' + $VbsPath + '"'
    if (-not (Test-Path -LiteralPath $RunKey)) { New-Item -Path $RunKey | Out-Null }
    Set-ItemProperty -Path $RunKey -Name $ValueName -Value $cmd -Type String
    Write-Host '  已写入 WiFi 监听自启项：' $cmd -ForegroundColor Green
    # 停掉旧实例再按新配置起一个新实例（用任务计划程序脱离当前会话进程树，确保窗口关闭后仍常驻）
    foreach ($p in @(Get-WifiProcess)) { try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    Start-Sleep -Seconds 1
    try {
        $tn = 'CameraBackupWifi_Start'
        $act = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('//B "' + $VbsPath + '"')
        $pri = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive
        Register-ScheduledTask -TaskName $tn -Action $act -Principal $pri -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $tn -ErrorAction Stop
        Start-Sleep -Seconds 3
        Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
    } catch {
        try { Start-Process -FilePath 'wscript.exe' -ArgumentList ('//B "' + $VbsPath + '"') -WindowStyle Hidden -ErrorAction Stop } catch { }
        Start-Sleep -Seconds 3
    }
    if (Test-WifiLock) {
        Write-Host '  WiFi 自动监听已启动（后台常驻 + 开机自启）。' -ForegroundColor Green
    } else {
        Write-Host '  监听暂未检测到运行，稍等几秒再看状态（或重新开机自启）。' -ForegroundColor Yellow
    }
    exit 0
}

# ---------------------------------------------------------------- HTTP 基础
function Invoke-HttpText([string]$url, [string]$method = 'GET', [string]$body = $null, [int]$timeoutMs = 8000) {
    $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($url)
    $req.Method = $method
    $req.Timeout = $timeoutMs
    $req.ReadWriteTimeout = $timeoutMs
    $req.KeepAlive = $false
    $req.Proxy = $null
    if ($method -ne 'GET' -and $body) {
        $req.ContentType = 'application/json; charset=utf-8'
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
        $req.ContentLength = $bytes.Length
        $st = $req.GetRequestStream()
        $st.Write($bytes, 0, $bytes.Length)
        $st.Close()
    }
    $resp = $req.GetResponse()
    try {
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $resp.Close() }
    return $text
}

# 在局域网 /24 网段并发扫 HTTP 端口，找插件服务（用 /api/config 里的 http_port 字段确认身份）
function Find-CameraUrl {
    param([string]$OverrideUrl, [string]$HintUrl, [string]$ConfiguredUrl, [int]$Port)
    $cands = New-Object System.Collections.ArrayList
    foreach ($u in @($OverrideUrl, $HintUrl, $ConfiguredUrl)) {
        if ($u -and $u.Trim()) { [void]$cands.Add($u.Trim().TrimEnd('/')) }
    }
    foreach ($u in $cands) {
        try {
            $t = Invoke-HttpText ($u + '/api/config') 'GET' $null 2500
            if ($t -match '"http_port"') { return $u }
        } catch { }
    }

    # 整段扫描（/24 并发 254 个请求）比较吵：相机离线时最多每 60 秒扫一次，
    # 其余轮次只用上面几个已知地址快速探活，避免每轮轮询都在局域网里广播。
    if (((Get-Date) - $script:LastScanAt).TotalSeconds -lt 60) { return '' }
    $script:LastScanAt = Get-Date

    $subnets = New-Object System.Collections.ArrayList
    try {
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne 'Up') { continue }
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $ip = $ua.Address.ToString()
                if ($ip.StartsWith('169.254.') -or $ip.StartsWith('127.')) { continue }
                $parts = $ip.Split('.')
                if ($parts.Length -ne 4) { continue }
                $p1 = [int]$parts[0]; $p2 = [int]$parts[1]
                if ($p1 -eq 192 -and $p2 -eq 168 -or $p1 -eq 10 -or ($p1 -eq 172 -and [int]$parts[2] -ge 16 -and [int]$parts[2] -le 31)) {
                    $sub = $parts[0] + '.' + $parts[1] + '.' + $parts[2] + '.'
                    if (-not $subnets.Contains($sub)) { [void]$subnets.Add($sub) }
                }
            }
        }
    } catch { }
    if ($subnets.Count -eq 0) { return '' }

    $reqs = @()
    foreach ($sub in $subnets) {
        for ($h = 1; $h -le 254; $h++) {
            $base = 'http://' + $sub + $h + ':' + $Port
            try {
                $wr = [System.Net.WebRequest]::Create($base + '/api/config')
                $wr.Method = 'GET'; $wr.Timeout = 2000; $wr.ReadWriteTimeout = 2000
                $wr.Proxy = $null
                $as = $wr.BeginGetResponse($null, $null)
                $reqs += [pscustomobject]@{ Req = $wr; Ar = $as; Base = $base }
            } catch { }
        }
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $found = ''
    while ($sw.ElapsedMilliseconds -lt 2600 -and $reqs.Count -gt 0) {
        $remain = @()
        foreach ($r in $reqs) {
            if ($r.Ar.IsCompleted) {
                try {
                    $resp = $r.Req.EndGetResponse($r.Ar)
                    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    $txt = $sr.ReadToEnd()
                    $sr.Dispose(); $resp.Close()
                    if (-not $found -and $txt -match '"http_port"') { $found = $r.Base }
                } catch { }
            } else { $remain += $r }
        }
        $reqs = $remain
        if (-not $found -and $reqs.Count -eq 0) { break }
        if (-not $found) { Start-Sleep -Milliseconds 80 }
    }
    foreach ($r in $reqs) { try { $r.Req.Abort() } catch { } }
    return $found
}

function Get-AllCameraMedia([string]$baseUrl) {
    # 触发一次相机重扫（新拍的照片立即进列表）
    try { [void](Invoke-HttpText ($baseUrl + '/api/scan') 'POST' '{}' 20000) } catch { }
    $all = @()
    $offset = 0
    $pageSize = 50
    for ($page = 0; $page -lt 400; $page++) {
        $u = '{0}/api/media?type=all&limit={1}&offset={2}&rescan=0' -f $baseUrl, $pageSize, $offset
        # 弱信号 WiFi 偶尔会卡一下：单页失败重试最多 3 次，避免整轮白跑
        $t = $null
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try { $t = Invoke-HttpText $u 'GET' $null 20000; break }
            catch {
                if ($attempt -ge 3) { throw }
                Start-Sleep -Milliseconds 1500
            }
        }
        $j = $t | ConvertFrom-Json
        $items = @($j.items)
        $all += $items
        $filtered = [int]$j.filtered
        $offset += $items.Count
        if ($items.Count -eq 0) { break }
        if ($filtered -gt 0 -and $offset -ge $filtered) { break }
        if ($items.Count -lt $pageSize -and ($filtered -le 0)) { break }
    }
    return @($all)
}

# 把相机路径归一为 DCIM\... 相对路径（与插卡导卡时台账 rel 完全一致）
function Get-CamRelPath([string]$apiPath) {
    if (-not $apiPath) { return '' }
    $p = $apiPath -replace '/', '\'
    $p = $p -replace '^[A-Za-z]:\\', ''
    $p = $p.TrimStart('\')
    if ($p.Contains('..')) { return '' }
    return $p
}

function ConvertTo-PhotoTime([string]$dateStr, [string]$timeStr) {
    try {
        $dt = [datetime]::ParseExact(($dateStr + ' ' + $timeStr), 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
        if ($dt.Year -ge 2000) { return $dt }
    } catch { }
    return $null
}

function Save-CameraFile([string]$url, [string]$destPart, [int64]$expectedSize) {
    $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($url)
    $req.Method = 'GET'
    $req.Timeout = 60000
    $req.ReadWriteTimeout = 120000
    $req.KeepAlive = $false
    $req.Proxy = $null
    $resp = $req.GetResponse()
    try {
        $in = $resp.GetResponseStream()
        try {
            $out = [System.IO.File]::Open($destPart, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
            try { $in.CopyTo($out, 65536) } finally { $out.Close() }
        } finally { $in.Dispose() }
    } finally { $resp.Close() }
    $len = (Get-Item -LiteralPath $destPart).Length
    if ($expectedSize -gt 0 -and $len -ne $expectedSize) {
        throw ("下载字节数不符（期望 {0}，实得 {1}）" -f $expectedSize, $len)
    }
}

function Read-LedgerKeys([string]$ledgerPath) {
    $h = @{}
    if (-not (Test-Path -LiteralPath $ledgerPath)) { return $h }
    try {
        foreach ($r in @(Import-Csv -LiteralPath $ledgerPath -Encoding UTF8)) {
            $rel = [string]$r.'相对路径'
            $sz = [string]$r.'大小'
            if ($rel) { $h[($rel.ToLowerInvariant() + '|' + $sz)] = $true }
        }
    } catch { }
    return $h
}

# 返回 $null 表示相机不在线/本轮跳过；否则返回本轮成功下载的文件数
function Invoke-PullOnce([string]$tagOverride) {
    $c = Get-WifiCfg
    if (-not $c.Root) { Write-Log '尚未配置备份目录，跳过 WiFi 拉取'; return $null }
    $destQ = ''
    try { $destQ = (Split-Path -Qualifier $c.Root).TrimEnd(':') } catch { }
    if ($destQ -and -not (Get-PSDrive -Name $destQ -ErrorAction SilentlyContinue)) {
        # 移动硬盘没插时每轮都会走到这里：最多每 10 分钟记一次日志，避免刷屏
        if (((Get-Date) - $script:LastDriveWarnAt).TotalSeconds -ge 600) {
            Write-Log ("备份盘 {0}: 当前不在，跳过本次 WiFi 拉取（插上后自动恢复）" -f $destQ)
            $script:LastDriveWarnAt = Get-Date
        }
        return $null
    }

    $port = [int]$c.Wifi.port
    $url = Find-CameraUrl -OverrideUrl $(if ($CameraUrl) { $CameraUrl } else { '' }) -HintUrl $script:LastCamUrl -ConfiguredUrl $c.Wifi.camera_url -Port $port
    if (-not $url) {
        if ($script:CamOnline) { Write-Log '相机已离线（已断开 WiFi 或休眠），继续等待重新连接…' }
        $script:CamOnline = $false
        return $null   # 相机不在线，常态静默
    }
    $isNewConn = (-not $script:CamOnline)
    if ($isNewConn) { Write-Log ("检测到相机已连接：{0}" -f $url) }
    $script:CamOnline = $true
    $script:LastCamUrl = $url

    try {
        $media = @(Get-AllCameraMedia $url)
    } catch {
        Write-Log ("读取相机文件列表失败：" + $_.Exception.Message)
        return $null
    }

    $ledgerPath = Join-Path $c.Root '_导入台账.csv'
    $ledger = Read-LedgerKeys $ledgerPath

    $todo = @()
    foreach ($it in $media) {
        $kind = ([string]$it.kind).ToLowerInvariant()
        if ($kind -eq 'arw' -and -not [bool]$c.Wifi.include_arw) { continue }
        if ($kind -eq 'mp4' -and -not [bool]$c.Wifi.include_mp4) { continue }
        $rel = Get-CamRelPath ([string]$it.path)
        if (-not $rel -or -not $rel.StartsWith('DCIM\', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $size = [int64]$it.size
        if ($size -le 0) { continue }
        $key = $rel.ToLowerInvariant() + '|' + $size
        if ($ledger.ContainsKey($key)) { continue }
        $todo += [pscustomobject]@{ Item = $it; Rel = $rel; Size = $size }
    }

    $okCount = 0
    if ($todo.Count -gt 0) {
        Write-Log ("WiFi 发现相机 {0}，待拉新文件 {1} 个（卡上共 {2} 个）" -f $url, $todo.Count, $media.Count)
        $stageBase = Join-Path $env:TEMP ('CameraBackupWifiStage\' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            New-Item -ItemType Directory -Path $stageBase -Force | Out-Null
            foreach ($t in $todo) {
                $dest = Join-Path $stageBase $t.Rel
                $dir = Split-Path -Parent $dest
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                $part = $dest + '.part'
                try {
                    $encPath = [uri]::EscapeDataString([string]$t.Item.path).Replace('%2F', '/')
                    Save-CameraFile ($url + '/api/file?path=' + $encPath + '&dl=1') $part $t.Size
                    Move-Item -LiteralPath $part -Destination $dest -Force
                    $pt = ConvertTo-PhotoTime ([string]$t.Item.date) ([string]$t.Item.time)
                    if ($pt) { [System.IO.File]::SetLastWriteTime($dest, $pt) }
                    $okCount++
                } catch {
                    Write-Log ("下载失败 {0}：{1}" -f $t.Item.name, $_.Exception.Message)
                    try { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue } catch { }
                }
            }

            if ($okCount -gt 0 -and (Test-Path -LiteralPath (Join-Path $stageBase 'DCIM'))) {
                Write-Log ("已下载 {0} 个，交给导入引擎归档到 {1}..." -f $okCount, $c.Root)
                $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $out = & $psExe -NoProfile -ExecutionPolicy Bypass -File $ImportPath `
                    -SourceDrive $stageBase -DestinationRoot $c.Root `
                    -EventName $c.EventName -Auto -NoPause 2>&1 | Out-String
                $rc = $LASTEXITCODE
                foreach ($l in ($out -split "`r?`n")) {
                    if ($l.Trim()) { try { $l.Trim() | Out-File -LiteralPath $LogPath -Encoding UTF8 -Append } catch { } }
                }
                if ($rc -eq 0) {
                    Write-Log ("WiFi 拉取导入完成：本轮下载 {0} 个（归档详情见 _导入台账.csv 与备份目录）" -f $okCount)
                    if (-not $NoBalloon) {
                        Show-Balloon 'WiFi 自动备份完成' ("已从相机拉取 {0} 个新文件到 {1}" -f $okCount, $c.Root)
                    }
                } else {
                    Write-Log ("导入引擎返回非零退出码 {0}（暂存文件已清理，已成功写入台账的下次不会重导）" -f $rc)
                }
            }
        } catch {
            Write-Log ("WiFi 拉取本轮异常：" + $_.Exception.Message)
        } finally {
            try { if (Test-Path -LiteralPath $stageBase) { Remove-Item -LiteralPath $stageBase -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
        }
    } elseif ($isNewConn) {
        Write-Log ("相机在线，卡上 {0} 个文件均已备份，等待新拍摄…" -f $media.Count)
    }
    return $okCount
}

# ---------------------------------------------------------------- 入口
if ($Once) {
    Write-Host ''
    Write-Host '  正在查找同一 WiFi 下的相机并拉取新照片...' -ForegroundColor Cyan
    $n = Invoke-PullOnce
    if ($null -eq $n) {
        Write-Host ''
        Write-Host '  没有找到开启无线共享的相机（或未读到列表）。请检查：' -ForegroundColor Yellow
        Write-Host '   1. 相机已开机，插件「无线文件共享」已开启'
        Write-Host '   2. 相机 WiFi 模式为 STA，已与电脑连同一个家里 WiFi（不是相机热点）'
        Write-Host '   3. 或菜单里手动填写相机 IP（相机屏幕上显示的 IP:端口）'
        Write-Host ''
        exit 1
    }
    Write-Host ''
    Write-Host ("  本轮拉取完成（新拉 {0} 个；已导过的会自动跳过）" -f $n) -ForegroundColor Green
    Write-Host ''
    exit 0
}

# 常驻监听模式（由「启动WiFi监听.vbs」拉起，带互斥防重复实例）
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($false, $MutexName)
    if (-not $mutex.WaitOne(0)) {
        Write-Log '已有另一个 WiFi 监听器在运行，本次启动放弃'
        exit 0
    }
} catch { }

try {
    Write-Log ("WiFi 监听启动  轮询间隔={0}s（常驻后台，自动发现开启共享的相机）" -f (Get-WifiCfg).Wifi.poll_seconds)
    $lastBeat = Get-Date
    $wasEnabled = $true
    while ($true) {
        try {
            $cur = Get-WifiCfg
            $secs = [int]$cur.Wifi.poll_seconds
            if ($secs -lt 10) { $secs = 10 }
            if (-not [bool]$cur.Wifi.enabled) {
                # config.json 的 wifi.enabled 是 WiFi 监测总开关：关掉就待命、不拉文件，
                # 改回 true 自动恢复，无需重启进程（手动 -Once 不受此开关影响）。
                if ($wasEnabled) {
                    Write-Log 'WiFi 监测开关已关闭（config.json 中 wifi.enabled=false），暂停自动拉取；改回 true 自动恢复'
                    $wasEnabled = $false
                }
                if (((Get-Date) - $lastBeat).TotalMinutes -ge 30) {
                    Write-Log '心跳  WiFi 监听存活中（开关关闭，待命中）'
                    $lastBeat = Get-Date
                }
            } else {
                if (-not $wasEnabled) {
                    Write-Log 'WiFi 监测开关已打开（config.json 中 wifi.enabled=true），恢复自动拉取'
                    $wasEnabled = $true
                }
                $null = Invoke-PullOnce
                if (((Get-Date) - $lastBeat).TotalMinutes -ge 30) {
                    Write-Log '心跳  WiFi 监听存活中'
                    $lastBeat = Get-Date
                }
            }
        } catch {
            Write-Log ("监听轮询异常（已忽略，继续运行）：" + $_.Exception.Message)
            $secs = [int](Get-WifiCfg).Wifi.poll_seconds
            if ($secs -lt 10) { $secs = 10 }
        }
        Start-Sleep -Seconds $secs
    }
} finally {
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
}

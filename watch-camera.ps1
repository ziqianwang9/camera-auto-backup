<#
.SYNOPSIS
    相机卡插入监听器 —— 插上就自动备份，不用点任何东西。

.DESCRIPTION
    常驻在后台，每隔几秒看一眼有没有「带 DCIM 的可移动盘」插进来。
    发现新的卡就静默调用 import-camera.ps1 -Auto，导完写日志、弹一个气泡。
    同一张卡在一次插入周期里只处理一次；拔掉再插才会重新处理。

    设计约束：
      1. 绝不删卡 —— 自动模式下脚本本身就拒绝清卡。
      2. 备份盘没插就不动，绝不到处乱写。
      3. 单实例运行 —— 重复启动会自动退出。
      4. 任何一次异常都不会让监听器退出，只会记日志。

.PARAMETER PollSeconds
    轮询间隔，默认 4 秒。

.PARAMETER Once
    只扫描一轮就退出，用于手工测试。

.PARAMETER Status
    打印当前状态和最近日志后退出。

.PARAMETER IncludeFixed
    连固定磁盘也一起检查（默认只看可移动盘，避免误抓内置硬盘里的 DCIM）。

.EXAMPLE
    .\watch-camera.ps1 -Once
    .\watch-camera.ps1 -Status
    .\watch-camera.ps1
#>

[CmdletBinding()]
param(
    [int]$PollSeconds = 4,
    [switch]$Once,
    [switch]$Status,
    [switch]$IncludeFixed,
    [string]$ConfigPath = ''
)

$ErrorActionPreference = 'Continue'

$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$ImportScript = Join-Path $ScriptDir 'import-camera.ps1'
$StatePath    = Join-Path $ScriptDir 'watch-state.json'
$LogPath      = Join-Path $ScriptDir 'watch.log'
$MaxLogBytes  = 512KB

# ---------------------------------------------------------------- 日志
function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg
    try {
        if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt $MaxLogBytes)) {
            # 保留 3 代：watch.log / .1 / .2 / .3，最老的自动被覆盖，磁盘占用封顶 4×512KB
            $o1 = $LogPath + '.1'; $o2 = $LogPath + '.2'; $o3 = $LogPath + '.3'
            if (Test-Path -LiteralPath $o2) { Move-Item -LiteralPath $o2 -Destination $o3 -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $o1) { Move-Item -LiteralPath $o1 -Destination $o2 -Force -ErrorAction SilentlyContinue }
            Move-Item -LiteralPath $LogPath -Destination $o1 -Force -ErrorAction SilentlyContinue
        }
        $line | Out-File -LiteralPath $LogPath -Encoding UTF8 -Append
    } catch { }
}

# ---------------------------------------------------------------- 状态
function Get-State {
    $s = @{ LastProcessed = $null; LastRun = $null; LastResult = $null }
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $o = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($o.LastProcessed) { $s.LastProcessed = [string]$o.LastProcessed }
            if ($o.LastRun)       { $s.LastRun = [string]$o.LastRun }
            if ($o.LastResult)    { $s.LastResult = [string]$o.LastResult }
        } catch { }
    }
    return $s
}

function Save-State($s) {
    try {
        $json = $s | ConvertTo-Json -Depth 3
        [System.IO.File]::WriteAllText($StatePath, $json, (New-Object System.Text.UTF8Encoding($true)))
    } catch { }
}

# ---------------------------------------------------------------- 气泡通知
function Show-Balloon([string]$title, [string]$text) {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $ni = New-Object System.Windows.Forms.NotifyIcon
        $ni.Icon = [System.Drawing.SystemIcons]::Information
        $ni.BalloonTipTitle = $title
        $ni.BalloonTipText = $text
        $ni.Visible = $true
        $ni.ShowBalloonTip(8000)
        Start-Sleep -Seconds 8
        $ni.Visible = $false
        $ni.Dispose()
    } catch {
        Write-Log ("气泡通知失败（不影响备份）：" + $_.Exception.Message)
    }
}

# ---------------------------------------------------------------- 配置
function Get-DestinationRoot {
    $p = $ConfigPath
    if (-not $p) { $p = Join-Path $ScriptDir 'config.json' }
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    try {
        $o = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $o.PSObject.Properties['Configured']) { return '' }
        if ($o.Configured -ne $true) { return '' }
        return [string]$o.DestinationRoot
    } catch { return '' }
}

# ---------------------------------------------------------------- 找卡
# 热循环每 4 秒跑一次，必须极轻。
# 实测：DriveInfo 拿盘符列表 2 ms，CIM + DCIM 探测 60~100 ms。
# 所以只在「新出现的盘符」上做一次完整探测，判定结果缓存起来。
function Get-RemovableRoots {
    $out = @()
    try {
        foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
            if (-not $d.IsReady) { continue }
            $t = $d.DriveType
            if ($t -eq [System.IO.DriveType]::Removable) { $out += ($d.Name.TrimEnd('\') + '\') }
            elseif ($IncludeFixed -and $t -eq [System.IO.DriveType]::Fixed) { $out += ($d.Name.TrimEnd('\') + '\') }
        }
    } catch { }
    return @($out)
}

function Get-CardDetail([string]$root) {
    if (-not (Test-Path -LiteralPath (Join-Path $root 'DCIM'))) { return $null }
    $letter = $root.TrimEnd('\')
    $serial = ''; $label = ''; $free = [int64]0
    try {
        $d = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='$letter'") -ErrorAction SilentlyContinue
        if ($d) {
            $serial = [string]$d.VolumeSerialNumber
            $label  = [string]$d.VolumeName
            $free   = [int64]$d.FreeSpace
        }
    } catch { }
    return [pscustomobject]@{ Root = $root; Letter = $letter; Serial = $serial; Label = $label; Free = $free }
}

# 所有已就绪的盘根（内置 + 可移动），给「盘符漂移」时找备份盘用
function Get-AllRoots {
    $out = @()
    try {
        foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
            if ($d.IsReady -and $d.DriveType -ne [System.IO.DriveType]::NoRootDirectory) {
                $out += ($d.Name.TrimEnd('\') + '\')
            }
        }
    } catch { }
    return @($out)
}

# 移动硬盘拔下来再插回去，盘符可能变（换 USB 口、别的盘先占了字母）。
# 配置里存的是完整路径，盘符一变就全废。这里按「去掉盘符的相对路径」找一次。
function Resolve-DestRoot([string]$conf) {
    if (-not $conf) { return '' }
    $q = ''
    try { $q = (Split-Path -Qualifier $conf).TrimEnd(':') } catch { }
    # 光有盘符不够：目录被改名/挪走/删掉时也得重新找，不能因为盘还在就死认老路径
    if ($q -and (Get-PSDrive -Name $q -ErrorAction SilentlyContinue) -and
        (Test-Path -LiteralPath $conf -PathType Container)) { return $conf }

    $rel = $conf.Substring(2).TrimStart('\')      # 去掉 "X:\"
    $hits = @()
    foreach ($r in @(Get-AllRoots)) {
        $cand = $r + $rel
        if (Test-Path -LiteralPath $cand -PathType Container) { $hits += $cand }
    }
    if ($hits.Count -eq 1) {
        Write-Log ("备份盘盘符变了：{0}  ->  {1}，已自动跟随" -f $conf, $hits[0])
        return $hits[0]
    }
    if ($hits.Count -gt 1) {
        Write-Log ("备份位置找到 {0} 个候选，无法确定用哪个，请用「启动.bat」→[2] 重新指定" -f $hits.Count)
    }
    return ''
}

function Test-DestReady([string]$destRoot) {
    if (-not $destRoot) { return $false }
    $q = ''
    try { $q = (Split-Path -Qualifier $destRoot).TrimEnd(':') } catch { }
    if (-not $q) { return $false }
    if (-not (Get-PSDrive -Name $q -ErrorAction SilentlyContinue)) { return $false }
    # 目录本身也必须还在。只判断盘符会出这种事：备份目录被挪走以后，
    # 监听器还拿着老路径，下次插卡就在老位置重新建一个同名目录再导一遍。
    return [bool](Test-Path -LiteralPath $destRoot -PathType Container)
}

# ---------------------------------------------------------------- 状态查询
if ($Status) {
    $destRoot = Get-DestinationRoot
    $st = Get-State
    Write-Host ''
    Write-Host '  相机卡自动备份 · 状态' -ForegroundColor White
    Write-Host '  --------------------------------------------------'
    Write-Host ("   备份到　　：{0}" -f $(if ($destRoot) { $destRoot } else { '(未配置)' }))
    Write-Host ("   备份盘　　：{0}" -f $(if (Test-DestReady $destRoot) { '已就绪' } else { '未插入' }))
    Write-Host ("   上次处理　：{0}" -f $(if ($st.LastProcessed) { $st.LastProcessed } else { '(无)' }))
    Write-Host ("   上次结果　：{0}" -f $(if ($st.LastResult) { $st.LastResult } else { '(无)' }))
    Write-Host ''
    Write-Host ("   当前插着的卡：")
    $cards = @()
    foreach ($r in @(Get-RemovableRoots)) {
        $c = Get-CardDetail $r
        if ($c) { $cards += $c }
    }
    if ($cards.Count -eq 0) { Write-Host '     (没有检测到带 DCIM 的可移动盘)' -ForegroundColor DarkGray }
    foreach ($c in $cards) {
        Write-Host ("     {0}  序列号 {1}  可用 {2:N1} GB" -f $c.Letter, $c.Serial, ($c.Free / 1GB))
    }
    Write-Host ''
    if (Test-Path -LiteralPath $LogPath) {
        Write-Host '   最近 12 条日志：' -ForegroundColor DarkGray
        Get-Content -LiteralPath $LogPath -Tail 12 -Encoding UTF8 | ForEach-Object { Write-Host ('     ' + $_) -ForegroundColor DarkGray }
    } else {
        Write-Host '   (还没有日志)' -ForegroundColor DarkGray
    }
    Write-Host ''
    exit 0
}

# ---------------------------------------------------------------- 单实例
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\CameraAutoBackupWatch')
    if (-not $mutex.WaitOne(0)) {
        Write-Log '已有另一个监听器在运行，本次启动放弃'
        exit 0
    }
} catch { }

if (-not (Test-Path -LiteralPath $ImportScript)) {
    Write-Log "找不到导入脚本：$ImportScript"
    exit 1
}

$destRootConf = Get-DestinationRoot
if (-not $destRootConf) {
    Write-Log '还没配置备份位置，监听器无法工作。请先双击「启动.bat」完成首次配置'
    exit 1
}
$destRoot = Resolve-DestRoot $destRootConf
if ($destRoot) {
    Write-Log ("监听启动  目标={0}  轮询={1}s" -f $destRoot, $PollSeconds)
} else {
    Write-Log ("监听启动  目标={0}（备份盘当前不在，等它插上）  轮询={1}s" -f $destRootConf, $PollSeconds)
}
$state = Get-State
$noticeKey = ''
$notCard = @{}   # 本次插入周期内已判定「不是相机卡」的盘符，避免每轮重复探测
$triesOf = @{}   # 本次插入周期内每个盘的导入尝试次数，失败重试用
$tick = 0        # 轮询计数，用来给「找备份盘」限频

# 配置可能在「启动.bat」里被改过（换路径、改结构、重置）。记下文件时间，变了就重读，
# 否则监听器会一直拿着启动时那份老配置干活——备份目录被挪走以后，它还会在老位置
# 重新建一个同名目录再导一遍。
$cfgFile = $ConfigPath
if (-not $cfgFile) { $cfgFile = Join-Path $ScriptDir 'config.json' }
$cfgStamp = ''
try { $cfgStamp = (Get-Item -LiteralPath $cfgFile -Force).LastWriteTime.Ticks } catch { }

try {
    while ($true) {
        $tick++
        $roots = @(Get-RemovableRoots)
        $letters = @($roots | ForEach-Object { $_.TrimEnd('\') })

        # 拔掉的盘：清掉判定缓存，下次插上重新探测
        foreach ($k in @($notCard.Keys)) {
            if ($letters -notcontains $k) { $notCard.Remove($k) }
        }
        foreach ($k in @($triesOf.Keys)) {
            $lk = ([string]$k).Split('|')[0]
            if ($letters -notcontains $lk) { $triesOf.Remove($k) }
        }

        # 已经拔掉的卡，清掉「处理过」标记，下次插上能重新处理
        if ($state.LastProcessed) {
            $lastLetter = ([string]$state.LastProcessed).Split('|')[0]
            if ($letters -notcontains $lastLetter) {
                Write-Log ("{0} 已拔出，标记重置" -f $lastLetter)
                $state.LastProcessed = $null
                Save-State $state
            }
        }

        # 每 60 秒对一次配置文件的修改时间，变了就重读
        if (($tick % 15) -eq 0) {
            $newStamp = ''
            try { $newStamp = (Get-Item -LiteralPath $cfgFile -Force).LastWriteTime.Ticks } catch { }
            if ($newStamp -ne $cfgStamp) {
                $cfgStamp = $newStamp
                $newConf = Get-DestinationRoot
                if (-not $newConf) {
                    if ($destRootConf) {
                        Write-Log '备份位置被清空（配置已重置），监听器暂停，等重新配置后再插卡'
                        $destRootConf = ''
                        $destRoot = ''
                    }
                } elseif ($newConf -ne $destRootConf) {
                    $destRootConf = $newConf
                    $destRoot = Resolve-DestRoot $destRootConf
                    if ($destRoot) {
                        Write-Log ("备份位置已更新：{0}" -f $destRoot)
                    } else {
                        Write-Log ("备份位置已更新为 {0}，但该目录当前不在，等它出现" -f $destRootConf)
                    }
                }
            }
        }

        # 备份盘被拔走、或插回来时盘符变了（移动硬盘常见），每 60 秒重找一次
        if (-not $destRoot -or -not (Test-DestReady $destRoot)) {
            if (($tick % 15) -eq 1) { $destRoot = Resolve-DestRoot $destRootConf }
        }
        $destReady = [bool]$destRoot -and (Test-DestReady $destRoot)

        # 每 30 分钟写一行心跳。
        # 没有心跳的话，「活着但没插卡」和「进程已经死了」在日志里长得一模一样。
        if (($tick % 450) -eq 0) {
            Write-Log ("心跳  已轮询 {0} 次  备份盘{1}" -f $tick, $(if ($destReady) { '在线' } else { '不在' }))
        }

        foreach ($root in $roots) {
            $letter = $root.TrimEnd('\')

            # 先做最便宜的排除，避免任何昂贵调用
            if ($state.LastProcessed -and ([string]$state.LastProcessed).StartsWith($letter + '|')) { continue }
            if ($notCard.ContainsKey($letter)) { continue }

            if (-not $destReady) {
                if ($noticeKey -ne 'nodest') {
                    Write-Log ("检测到可移动盘 {0}，但备份盘未就绪，等待插入备份盘" -f $letter)
                    $noticeKey = 'nodest'
                }
                continue
            }
            $noticeKey = ''

            # 到这里才做一次完整探测（约 60~100 ms），结果进缓存
            $c = Get-CardDetail $root
            if (-not $c) { $notCard[$letter] = 1; continue }

            $key = $c.Letter + '|' + $c.Serial
            if ($state.LastProcessed -eq $key) { continue }

            Write-Log ("发现相机卡 {0}（序列号 {1}），开始自动备份" -f $c.Letter, $c.Serial)
            $state.LastRun = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Save-State $state

            Start-Sleep -Milliseconds 1500

            $out = @()
            try {
                $out = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ImportScript -SourceDrive $c.Root -DestinationRoot $destRoot -Auto 2>&1)
            } catch {
                $out = @("启动导入脚本失败：" + $_.Exception.Message)
            }
            $code = $LASTEXITCODE

            foreach ($l in ($out | Select-Object -Last 25)) { Write-Log ('   | ' + [string]$l) }

            if ($code -eq 3) {
                Write-Log ("备份盘未就绪（退出码 3），{0} 保持待处理状态" -f $c.Letter)
                continue
            }

            if ($code -eq 0) {
                $state.LastProcessed = $key
                $state.LastResult = ("退出码 0  {0}" -f (Get-Date).ToString('HH:mm:ss'))
                Save-State $state
                Write-Log ("{0} 备份完成" -f $c.Letter)
                Show-Balloon '相机卡已自动备份' ("{0} 盘处理完毕，详见 _自动导入日志.txt" -f $c.Letter)
            } else {
                # 失败不能标记「已处理」——否则这张卡在本次插入期间就再也不会重试了，
                # 用户以为备份了，其实没有。给 3 次机会，还不行才放弃并留日志。
                $tries = 1
                if ($triesOf.ContainsKey($key)) { $tries = $triesOf[$key] + 1 }
                $triesOf[$key] = $tries
                $state.LastResult = ("退出码 {0}（第 {1} 次失败）  {2}" -f $code, $tries, (Get-Date).ToString('HH:mm:ss'))
                if ($tries -ge 3) {
                    $state.LastProcessed = $key
                    Write-Log ("{0} 备份连续失败 {1} 次，本次插入不再重试；拔插一次卡或看 watch.log" -f $c.Letter, $tries)
                    Show-Balloon '相机卡备份失败' ("{0} 盘连续失败，请查看 watch.log" -f $c.Letter)
                } else {
                    Write-Log ("{0} 备份失败（退出码 {1}），第 {2}/3 次，下次轮询重试" -f $c.Letter, $code, $tries)
                }
                Save-State $state
            }
        }

        if ($Once) { break }
        Start-Sleep -Seconds $PollSeconds
    }
} finally {
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
    Write-Log '监听退出'
}

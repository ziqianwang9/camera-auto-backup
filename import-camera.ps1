<#
.SYNOPSIS
    相机卡导入工具 —— 把相机卡里的照片和视频原样备份到移动硬盘，逐文件记账，不重复导入。

.DESCRIPTION
    首次运行会引导你指定「哪个是相机盘」「哪个是备份盘」「备份到哪个文件夹」，
    并自动识别备份盘上已有的目录习惯（年份\日期 还是 平铺），之后沿用。

    设计原则：
      1. 逐文件台账 —— 导入过的文件记进 _导入台账.csv，下次同一张卡只导新增的。
      2. 绝不覆盖已有数据 —— 目标已存在同名文件一律跳过，不覆盖。
      3. 绝不删除卡上内容 —— 是否清卡由人决定。
      4. 目录结构跟随备份盘上已有的习惯，不硬塞一套。

.PARAMETER ResetConfig
    重新走一遍配置向导（换电脑、换硬盘、换卡时用）。

.PARAMETER Force
    忽略台账，重新检查所有文件（仍然不会覆盖已有文件）。
    用于台账被删、或确实要重新导入的场景。

.PARAMETER DryRun
    演练模式：只显示将要做什么，不复制任何文件、不写台账。

.EXAMPLE
    .\import-camera.ps1
    .\import-camera.ps1 -DryRun
    .\import-camera.ps1 -ResetConfig
#>

[CmdletBinding()]
param(
    [string]$ConfigPath      = '',
    [string]$SourceDrive     = '',
    [string]$DestinationRoot = '',
    [string]$EventName       = '',
    [string]$DateOverride    = '',
    [switch]$DryRun,
    [switch]$NoPause,
    [switch]$ResetConfig,
    [switch]$Force,
    [switch]$RebuildLedger,
    [switch]$Auto,
    [switch]$AllFiles,
    [switch]$CompactLedger
)

$ErrorActionPreference = 'Stop'

# 自动模式：全程零交互、绝不删卡、出错只写日志不等人
if ($Auto) { $NoPause = $true }

if (-not $ConfigPath) {
    if ($PSScriptRoot) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
    else { $ConfigPath = Join-Path (Get-Location).Path 'config.json' }
}

$SkipDirs = @('System Volume Information', '$RECYCLE.BIN', '.Trashes', '.Spotlight-V100', '.fseventsd', 'found.000')

# 相机约定的顶层目录。默认只备份这些，避免把手机卡里的 Android / 音乐 / 铃声
# 一起搬进相机备份。要整卡原样备份就加 -AllFiles。
#
# 为什么不含 AVF_INFO：里面是 XAVC 片段的索引数据库（.BNP/.INP 各 32MB），
# 相机会自己重建，对归档毫无用处，每张卡白占 70MB。视频本身在 PRIVATE\M4ROOT\CLIP
# 里，配套的 C0001M01.XML 也在同一层，删掉 AVF_INFO 不影响视频可用性。
# 真要它，加 -AllFiles 整卡备份。
# ZVP 是 Nolan 插件目录：只收 DOUBLE 合成图（DE_*.JPG），
# 里面的 filter_log.csv 由下面专门的滤镜日志合并逻辑处理，不重复平铺。
$CameraDirs = @('DCIM', 'PRIVATE', 'ZVC', 'MISC', 'ZVP')

# ---------------------------------------------------------------- 输出
function Write-Step([string]$m) { Write-Host ''; Write-Host "== $m" -ForegroundColor Cyan }
function Write-Ok([string]$m)   { Write-Host "   [OK] $m" -ForegroundColor Green }
function Write-Warn2([string]$m){ Write-Host "   [!]  $m" -ForegroundColor Yellow }
function Write-Err2([string]$m) { Write-Host "   [X]  $m" -ForegroundColor Red }
function Write-Info([string]$m) { Write-Host "        $m" -ForegroundColor Gray }

function Format-Size([double]$b) {
    if ($b -ge 1TB) { return ('{0:N2} TB' -f ($b / 1TB)) }
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    return ('{0:N0} KB' -f ($b / 1KB))
}

function Test-Skipped([string]$path) {
    foreach ($s in $SkipDirs) {
        if ($path -like ('*\' + $s + '\*') -or $path -like ('*\' + $s)) { return $true }
    }
    return $false
}

# 列出目录下所有数据文件（带相对路径）
function Get-FileList([string]$root, [switch]$CameraOnly) {
    $rootFull = (Get-Item -LiteralPath $root).FullName
    if (-not $rootFull.EndsWith('\')) { $rootFull = $rootFull + '\' }
    $out = @()
    $foreign = 0
    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue |
               Where-Object { -not (Test-Skipped $_.FullName) })
    foreach ($f in $files) {
        $rel = $f.FullName
        if ($rel.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $rel.Substring($rootFull.Length)
        }
        if ($CameraOnly) {
            $top = ($rel -split '\\')[0]
            if ($CameraDirs -notcontains $top) { $foreign++; continue }
            if ($top -eq 'ZVP' -and
                ($rel -notmatch '^ZVP\\DOUBLE\\' -or $f.Extension -notmatch '^\.(jpg|jpeg|png|webp|arw|mp4)$')) {
                $foreign++; continue
            }
        }
        $out += [pscustomobject]@{ Rel = $rel; Full = $f.FullName; Size = [int64]$f.Length; Time = $f.LastWriteTime }
    }
    if ($foreign -gt 0) {
        Write-Info ("已跳过非相机目录的文件：{0} 个（含 AVF_INFO 索引；想整卡备份请加 -AllFiles）" -f $foreign)
    }
    return @($out)
}

function Get-DataStats([string]$path) {
    $files = @(Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction SilentlyContinue |
               Where-Object { -not (Test-Skipped $_.FullName) })
    if ($files.Count -eq 0) { return [pscustomobject]@{ Count = 0; Bytes = [int64]0; MinDate = $null; MaxDate = $null } }
    $sum = ($files | Measure-Object -Property Length -Sum).Sum
    if ($null -eq $sum) { $sum = 0 }
    $valid = @($files | Where-Object { $_.LastWriteTime.Year -ge 2000 })
    $minT = $null; $maxT = $null
    if ($valid.Count -gt 0) {
        $minT = ($valid | Measure-Object -Property LastWriteTime -Minimum).Minimum
        $maxT = ($valid | Measure-Object -Property LastWriteTime -Maximum).Maximum
    }
    [pscustomobject]@{ Count = $files.Count; Bytes = [int64]$sum; MinDate = $minT; MaxDate = $maxT }
}

function Clean-Name([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { return '' }
    $out = $name.Trim()
    foreach ($c in [System.IO.Path]::GetInvalidFileNameChars()) { $out = $out.Replace([string]$c, '') }
    $out = $out.Replace('\', '').Replace('/', '').Replace(':', '').Trim()
    if ($out.Length -gt 40) { $out = $out.Substring(0, 40) }
    return $out.Trim()
}

function Read-Choice([string]$prompt, [string]$default) {
    $v = Read-Host $prompt
    if ([string]::IsNullOrWhiteSpace($v)) { return $default }
    return $v.Trim()
}

# ---------------------------------------------------------------- 台账
function Get-LedgerKey([string]$rel, [int64]$size) { return ($rel.ToLowerInvariant() + '|' + $size) }

function Load-Ledger([string]$path) {
    $h = @{}
    if (-not (Test-Path -LiteralPath $path)) { return $h }
    try {
        $rows = @(Import-Csv -LiteralPath $path -Encoding UTF8)
        foreach ($r in $rows) {
            $rel = $r.'相对路径'
            $sz = $r.'大小'
            if (-not $rel) { continue }
            $szv = 0
            [int64]::TryParse($sz, [ref]$szv) | Out-Null
            $k = Get-LedgerKey $rel $szv
            if (-not $h.ContainsKey($k)) { $h[$k] = $r }
        }
    } catch { }
    return $h
}

function Add-LedgerRows([string]$path, $rows) {
    if ($rows.Count -eq 0) { return }
    $isNew = -not (Test-Path -LiteralPath $path)
    if ($isNew) {
        '相对路径,大小,首次导入时间,目标目录,来源卷标' | Out-File -LiteralPath $path -Encoding UTF8
    }
    $lines = @()
    foreach ($r in $rows) {
        $lines += ('"{0}","{1}","{2}","{3}","{4}"' -f $r.Rel, $r.Size, $r.When, $r.Target, $r.Label)
    }
    $lines | Out-File -LiteralPath $path -Encoding UTF8 -Append
}

# 从已有备份目录反推台账（用于手动拷过、或旧版本没有台账的情况）
function Get-DateFolders([string]$root) {
    $out = @()
    if (-not (Test-Path -LiteralPath $root)) { return @($out) }
    $years = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -match '^\d{4}$' })
    foreach ($y in $years) {
        $ds = @(Get-ChildItem -LiteralPath $y.FullName -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}' })
        foreach ($d in $ds) { $out += $d.FullName }
    }
    $ds2 = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}' })
    foreach ($d in $ds2) { $out += $d.FullName }
    return @($out)
}

function Rebuild-Ledger([string]$root, [string]$ledgerPath) {
    $folders = @(Get-DateFolders $root)
    if ($folders.Count -eq 0) { return 0 }
    $rows = @()
    $now = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    foreach ($df in $folders) {
        $files = @(Get-ChildItem -LiteralPath $df -Recurse -File -Force -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name -ne '_导入记录.txt' })
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($df.Length).TrimStart('\')
            if ($rel -match '^(DCIM|PRIVATE|AVF_INFO|ZVC)\\') {
                $rows += [pscustomobject]@{ Rel = $rel; Size = [int64]$f.Length; When = $now; Target = $df; Label = '(重建)' }
            }
        }
    }
    if ($rows.Count -gt 0) { Add-LedgerRows $ledgerPath $rows }
    return $rows.Count
}

# ---------------------------------------------------------------- 磁盘
function Get-Disks {
    $list = @()
    try {
        $dl = Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop
        foreach ($d in $dl) {
            if ($d.DriveType -ne 2 -and $d.DriveType -ne 3) { continue }
            $root = $d.DeviceID + '\'
            $hasDcim = Test-Path -LiteralPath (Join-Path $root 'DCIM')
            $free = 0;  if ($null -ne $d.FreeSpace) { $free = [int64]$d.FreeSpace }
            $size = 0;  if ($null -ne $d.Size)      { $size = [int64]$d.Size }
            $type = '本地'
            if ($d.DriveType -eq 2) { $type = '可移动' }
            $label = ''
            if ($d.VolumeName) { $label = $d.VolumeName }
            $list += [pscustomobject]@{
                Root = $root; Letter = $d.DeviceID; Label = $label
                Size = $size; Free = $free; Type = $type; HasDCIM = $hasDcim
            }
        }
    } catch { }
    return @($list)
}

function Show-DiskTable($disks) {
    Write-Host '       序号  盘符  类型     可用 / 总量          卷标              备注'
    for ($i = 0; $i -lt $disks.Count; $i++) {
        $d = $disks[$i]
        $mark = ''
        if ($d.HasDCIM) { $mark = '<-- 有 DCIM' }
        $labelText = $d.Label
        if (-not $labelText) { $labelText = '(无)' }
        Write-Host ("       [{0}]   {1}   {2}   {3,-18}  {4,-16}  {5}" -f `
            ($i + 1), $d.Letter, $d.Type, ((Format-Size $d.Free) + ' / ' + (Format-Size $d.Size)), $labelText, $mark)
    }
}

# ---------------------------------------------------------------- 结构识别
function Get-StructureInfo([string]$root) {
    $subs = @()
    if (Test-Path -LiteralPath $root) {
        $subs = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -notmatch '^(\$|System Volume|\.)' })
    }
    $years = @($subs | Where-Object { $_.Name -match '^\d{4}$' })
    $dates = @($subs | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}' })
    $info = [pscustomobject]@{
        Total = $subs.Count; YearCount = $years.Count; DateCount = $dates.Count
        Mode = 'New'; Sample = ''; LatestYear = ''
    }
    if ($years.Count -gt 0) {
        $info.Mode = 'Year'
        $info.LatestYear = ($years | Sort-Object Name | Select-Object -Last 1).Name
        $inner = @(Get-ChildItem -LiteralPath (Join-Path $root $info.LatestYear) -Directory -Force -ErrorAction SilentlyContinue)
        if ($inner.Count -gt 0) {
            $d2 = @($inner | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}' })
            if ($d2.Count -gt 0) { $info.Sample = ($d2 | Sort-Object Name | Select-Object -Last 1).Name }
            else { $info.Sample = $inner[0].Name }
        }
    } elseif ($dates.Count -gt 0) {
        $info.Mode = 'Flat'
        $info.Sample = ($dates | Sort-Object Name | Select-Object -Last 1).Name
    }
    return $info
}

# ---------------------------------------------------------------- 选目录（支持任意层级）
function Get-SuggestedFolderName([string]$parent) {
    # 只看名字"以"照片/相机类词开头的，避免把 200ultra图片视频备份 这种误判成照片库
    $subs = @(Get-ChildItem -LiteralPath $parent -Directory -Force -ErrorAction SilentlyContinue |
              Where-Object { $_.Name -notmatch '^(\$|System Volume|\.)' })
    $hit = @($subs | Where-Object { $_.Name -match '^(相机|照片|相册|影像|Photo|Photos|Camera)' })
    if ($hit.Count -gt 0) { return ($hit | Sort-Object Name | Select-Object -Last 1).Name }
    return '相机素材'
}

function Select-BackupFolder([string]$driveRoot, [string]$preset) {
    $current = $driveRoot
    if ($preset -and (Test-Path -LiteralPath $preset)) {
        $current = (Get-Item -LiteralPath $preset).FullName
    }
    Write-Info '可以一层层进去选，也可以直接输入带反斜杠的路径（如 影像\相机\2026）。'

    while ($true) {
        Write-Host ''
        Write-Host ("   当前位置：{0}" -f $current) -ForegroundColor White
        $subs = @(Get-ChildItem -LiteralPath $current -Directory -Force -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -notmatch '^(\$|System Volume|\.)' } | Sort-Object Name)
        if ($subs.Count -eq 0) {
            Write-Info '（这里没有子文件夹）'
        } else {
            $max = $subs.Count
            if ($max -gt 30) { $max = 30 }
            for ($i = 0; $i -lt $max; $i++) {
                Write-Host ("       [{0}]  {1}" -f ($i + 1), $subs[$i].Name)
            }
            if ($subs.Count -gt 30) { Write-Host ("       ...（还有 {0} 个，可直接输名字）" -f ($subs.Count - 30)) }
        }
        Write-Host '       [N]  在这里新建文件夹'
        if ($current.TrimEnd('\') -ne $driveRoot.TrimEnd('\')) { Write-Host '       [..] 返回上一层' }
        Write-Host '       [回车] 就用当前位置作为备份根目录'

        $inp = Read-Host '   >'
        if ([string]::IsNullOrWhiteSpace($inp)) { return $current }

        if ($inp -eq '..') {
            if ($current.TrimEnd('\') -ne $driveRoot.TrimEnd('\')) {
                $parent = Split-Path -Parent $current
                if ($parent) {
                    if ($parent.Length -eq 2) { $parent = $parent + '\' }
                    $current = $parent
                }
            }
            continue
        }

        if ($inp -match '^[Nn]$') {
            $suggest = Get-SuggestedFolderName $current
            Write-Info ("默认名：{0}（直接回车就用它）" -f $suggest)
            $nm = Read-Choice '   新文件夹叫什么？' $suggest
            $nm = Clean-Name $nm
            if (-not $nm) { $nm = $suggest }
            $np = Join-Path $current $nm
            if (Test-Path -LiteralPath $np) {
                Write-Ok ("已存在，直接进入：{0}" -f $np)
            } else {
                if (-not $DryRun) { New-Item -ItemType Directory -Path $np -Force | Out-Null }
                Write-Ok ("已创建：{0}" -f $np)
            }
            $current = $np
            continue
        }

        $n = 0
        if ([int]::TryParse($inp, [ref]$n) -and $n -ge 1 -and $n -le $subs.Count) {
            $current = $subs[$n - 1].FullName
            continue
        }

        # 直接输入名字或相对路径
        $cand = $null
        try { $cand = Join-Path $current $inp } catch { $cand = $null }
        if (-not $cand) { Write-Warn2 '路径无效，请重新输入'; continue }

        if (Test-Path -LiteralPath $cand) {
            $current = (Get-Item -LiteralPath $cand).FullName
            continue
        }
        $go = Read-Choice ("   不存在，要新建 {0} 吗？(Y/n)" -f $cand) 'y'
        if ($go -match '^[Yy]') {
            if (-not $DryRun) { New-Item -ItemType Directory -Path $cand -Force | Out-Null }
            $current = $cand
            continue
        }
    }
}

# ---------------------------------------------------------------- 配置
function New-DefaultConfig {
    [pscustomobject]@{
        Version         = 2
        Configured      = $false
        SourceDrive     = ''
        SourceLabel     = ''
        DestinationRoot = ''
        Structure       = 'Year'
        EventName       = '自动导入'
        LastUsed        = ''
    }
}

function Load-Config {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    try {
        $o = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        # 只有明确标记 Configured=true 才算配置过。
        # 不再靠「路径存不存在」来猜——那样新用户会被带进别人的路径里。
        if (-not $o.PSObject.Properties['Configured']) { return $null }
        if ($o.Configured -ne $true) { return $null }
        if (-not $o.DestinationRoot) { return $null }
        return $o
    } catch { return $null }
}

function Save-Config($cfg) {
    $cfg.LastUsed = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $json = $cfg | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($ConfigPath, $json, (New-Object System.Text.UTF8Encoding($true)))
}

# ---------------------------------------------------------------- 向导
function Invoke-SetupWizard {
    $cfg = New-DefaultConfig
    $disks = @(Get-Disks)
    if ($disks.Count -eq 0) { Write-Err2 '没有检测到任何磁盘'; return $null }

    # --- 1. 相机盘
    Write-Step '第 1 步：哪个是相机盘？'
    Write-Info '相机卡插上后，里面会有一个 DCIM 文件夹。'
    Show-DiskTable $disks

    $cardCands = @($disks | Where-Object { $_.HasDCIM })
    $defIdx = 1
    if ($cardCands.Count -eq 1) {
        for ($i = 0; $i -lt $disks.Count; $i++) { if ($disks[$i].Root -eq $cardCands[0].Root) { $defIdx = $i + 1 } }
        Write-Info ("检测到 1 个带 DCIM 的盘：{0}" -f $cardCands[0].Root)
    } elseif ($cardCands.Count -eq 0) {
        Write-Warn2 '没有检测到带 DCIM 的盘，请确认卡插好了。'
    } else {
        Write-Info ("检测到 {0} 个带 DCIM 的盘，请选择。" -f $cardCands.Count)
    }

    $sel = Read-Choice ("   输入序号（回车 = [{0}]）" -f $defIdx) ([string]$defIdx)
    $idx = 0
    if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $disks.Count) {
        Write-Err2 '序号无效'; return $null
    }
    $srcDisk = $disks[$idx - 1]
    if (-not (Test-Path -LiteralPath (Join-Path $srcDisk.Root 'DCIM'))) {
        $go = Read-Choice '   这个盘里没有 DCIM，确定还是用它？(y/N)' 'n'
        if ($go -notmatch '^[Yy]') { return $null }
    }
    $cfg.SourceDrive = $srcDisk.Root
    $cfg.SourceLabel = $srcDisk.Label
    Write-Ok ("相机盘：{0}  {1}" -f $srcDisk.Root, $srcDisk.Label)

    # --- 2. 备份盘
    Write-Step '第 2 步：备份到哪个盘？'
    $destCands = @($disks | Where-Object { $_.Root -ne $srcDisk.Root })
    if ($destCands.Count -eq 0) { Write-Err2 '除了相机盘，没有别的盘可用'; return $null }
    Show-DiskTable $destCands

    $defIdx2 = 1
    for ($i = 0; $i -lt $destCands.Count; $i++) {
        if ($destCands[$i].Free -gt $destCands[$defIdx2 - 1].Free) { $defIdx2 = $i + 1 }
    }
    Write-Info ("默认选可用空间最大的：[{0}] {1}" -f $defIdx2, $destCands[$defIdx2 - 1].Root)

    $sel2 = Read-Choice ("   输入序号（回车 = [{0}]）" -f $defIdx2) ([string]$defIdx2)
    $idx2 = 0
    if (-not [int]::TryParse($sel2, [ref]$idx2) -or $idx2 -lt 1 -or $idx2 -gt $destCands.Count) {
        Write-Err2 '序号无效'; return $null
    }
    $dstDisk = $destCands[$idx2 - 1]
    Write-Ok ("备份盘：{0}  {1}  可用 {2}" -f $dstDisk.Root, $dstDisk.Label, (Format-Size $dstDisk.Free))

    # --- 3. 备份到哪个文件夹（支持任意层级）
    Write-Step '第 3 步：备份到哪个文件夹？'
    $rootPath = Select-BackupFolder $dstDisk.Root $null
    if (-not $rootPath) { return $null }
    Write-Ok ("备份根目录：{0}" -f $rootPath)
    $cfg.DestinationRoot = $rootPath

    # --- 4. 结构识别
    Write-Step '第 4 步：确认目录结构'
    $si = Get-StructureInfo $rootPath
    if ($si.Mode -eq 'Year') {
        Write-Ok ("检测到已有结构：按年份分目录（{0} 个年份，最近的是 {1}）" -f $si.YearCount, $si.LatestYear)
        if ($si.Sample) { Write-Info ("最近的一个拍摄目录：{0}" -f $si.Sample) }
        Write-Info ("将沿用：{0}\{1}\2026-12-07_事件名" -f $rootPath, $si.LatestYear)
        $cfg.Structure = 'Year'
    } elseif ($si.Mode -eq 'Flat') {
        Write-Ok ("检测到已有结构：日期目录直接放在根下（{0} 个）" -f $si.DateCount)
        if ($si.Sample) { Write-Info ("最近的一个：{0}" -f $si.Sample) }
        Write-Info ("将沿用：{0}\2026-12-07_事件名" -f $rootPath)
        $cfg.Structure = 'Flat'
    } else {
        if ($si.Total -gt 0) {
            Write-Warn2 ("这个文件夹里已有 {0} 个项目，但不像照片库的日期结构" -f $si.Total)
            Write-Info '新素材会放在 年份\日期_事件 子目录里，不会动已有内容。'
        } else {
            Write-Info '这是个空文件夹，将按 年份\日期_事件 建立结构。'
        }
        $cfg.Structure = 'Year'
    }

    if (-not $DryRun) {
        $keep = Read-Choice '   按这个结构继续？(Y/n)' 'y'
        if ($keep -match '^[Nn]') {
            Write-Info '改为平铺结构（日期目录直接放根下）'
            $cfg.Structure = 'Flat'
        }
    }

    return $cfg
}

# ---------------------------------------------------------------- 主流程
Write-Host ''
Write-Host '  ==================================================' -ForegroundColor White
Write-Host '     相机卡导入工具   只读卡 · 不删卡 · 不覆盖 · 不重复' -ForegroundColor White
Write-Host '  ==================================================' -ForegroundColor White
if ($DryRun) { Write-Host '  *** 演练模式：不会复制文件，也不会写台账 ***' -ForegroundColor Magenta }

$cfg = $null

if ($SourceDrive -and $DestinationRoot) {
    $cfg = New-DefaultConfig
    $cfg.SourceDrive = $SourceDrive
    if ($cfg.SourceDrive -notmatch '\\$') { $cfg.SourceDrive += '\' }
    $cfg.DestinationRoot = $DestinationRoot
    if (Test-Path -LiteralPath $DestinationRoot) {
        $si0 = Get-StructureInfo $DestinationRoot
        if ($si0.Mode -eq 'Flat') { $cfg.Structure = 'Flat' }
    }
    if ($DryRun) { Write-Info '（命令行已指定源和目标，跳过向导）' }
}

if (-not $cfg -and $Auto) {
    $lc = Load-Config
    if (-not $lc) {
        Write-Err2 '自动模式：config.json 无效或不存在，无法确定备份位置'
        exit 2
    }
    $cfg = $lc
    if ($SourceDrive) {
        $cfg.SourceDrive = $SourceDrive
        if ($cfg.SourceDrive -notmatch '\\$') { $cfg.SourceDrive += '\' }
    }
    $srcText = $cfg.SourceDrive
    if ([string]::IsNullOrWhiteSpace($srcText)) { $srcText = '自动识别' }
    Write-Info ("自动模式：{0}  ->  {1}" -f $srcText, $cfg.DestinationRoot)
}

if (-not $cfg) {
    $loaded = $null
    if (-not $ResetConfig) { $loaded = Load-Config }

    if ($loaded) {
        # 配置是否有效，只看「备份位置所在的盘在不在」。
        # 卡没插不算配置失效——那是本次运行的问题，不是配置的问题。
        $destQual = ''
        try { $destQual = (Split-Path -Qualifier $loaded.DestinationRoot).TrimEnd(':') } catch { }
        $destOk = $false
        if ($destQual) { if (Get-PSDrive -Name $destQual -ErrorAction SilentlyContinue) { $destOk = $true } }

        if (-not $destOk) {
            Write-Step '备份位置所在的盘不在'
            Write-Warn2 ("找不到：{0}" -f $loaded.DestinationRoot)
            Write-Info '插上备份盘再跑。要换位置请用「启动.bat」→「修改备份位置」。'
            if (-not $NoPause) { Read-Host '   按回车退出' }
            exit 3
        }
    }

    if ($loaded) {
        Write-Step '沿用上次的设置'
        Write-Host ("   相机盘　：{0}  {1}" -f $loaded.SourceDrive, $loaded.SourceLabel)
        Write-Host ("   备份到　：{0}" -f $loaded.DestinationRoot)
        $structText = '年份\日期_事件'
        if ($loaded.Structure -eq 'Flat') { $structText = '日期_事件（平铺）' }
        Write-Host ("   结构　　：{0}" -f $structText)
        Write-Info '回车 = 直接用它；输 n = 重新设置'
        $ans = 'y'
        if (-not $Auto) { $ans = Read-Choice '   还是用这个路径吗？(Y/n)' 'y' }
        if ($ans -match '^[Yy]') {
            $cfg = $loaded
        } else {
            $cfg = Invoke-SetupWizard
            if ($cfg -and -not $DryRun) { Save-Config $cfg }
        }
    } else {
        $cfg = Invoke-SetupWizard
        if ($cfg -and -not $DryRun) { Save-Config $cfg }
    }
}

if (-not $cfg) {
    Write-Err2 '配置未完成，已退出'
    if (-not $NoPause) { Read-Host '按回车退出' }
    exit 1
}

$source = [string]$cfg.SourceDrive
$DestinationRoot = $cfg.DestinationRoot

# --- 台账压缩：去掉 -Force 反复导入留下的重复行（不需要插卡）
if ($CompactLedger) {
    $lp = Join-Path $DestinationRoot '_导入台账.csv'
    if (-not (Test-Path -LiteralPath $lp)) {
        Write-Warn2 "没有台账：$lp"
        exit 0
    }
    $rows = @(Import-Csv -LiteralPath $lp -Encoding UTF8)
    $seen = @{}
    $kept = @()
    foreach ($r in $rows) {
        $k = ($r.'相对路径'.ToLowerInvariant() + '|' + $r.'大小')
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = 1
        $kept += $r
    }
    if ($kept.Count -lt $rows.Count) {
        $out = @('相对路径,大小,首次导入时间,目标目录,来源卷标')
        foreach ($r in $kept) {
            $out += ('"{0}","{1}","{2}","{3}","{4}"' -f $r.'相对路径', $r.'大小', $r.'首次导入时间', $r.'目标目录', $r.'来源卷标')
        }
        Copy-Item -LiteralPath $lp -Destination ($lp + '.bak') -Force
        $out | Out-File -LiteralPath $lp -Encoding UTF8
        Write-Ok ("台账已压缩：{0} 行 -> {1} 行（原文件备份为 _导入台账.csv.bak）" -f $rows.Count, $kept.Count)
    } else {
        Write-Ok ("台账无重复：{0} 行，不需要压缩" -f $rows.Count)
    }
    exit 0
}

# 源盘留空 = 每次自动识别。
# 这样「卡没插」只影响本次运行，不会把整个配置判成失效、把人赶回向导。
if ([string]::IsNullOrWhiteSpace($source)) {
    $destQ = ''
    try { $destQ = (Split-Path -Qualifier $DestinationRoot).TrimEnd(':') } catch { }
    $cands = @(Get-Disks | Where-Object { $_.HasDCIM -and ($_.Root.TrimEnd('\') -ne ($destQ + ':')) })
    if ($cands.Count -eq 1) {
        $source = $cands[0].Root
        Write-Ok ("自动识别相机卡：{0}  {1}" -f $source, $cands[0].Label)
    } elseif ($cands.Count -eq 0) {
        Write-Err2 '没有找到插着的相机卡（需要有 DCIM 目录的盘）'
        Write-Info '插上卡再跑。建议用读卡器；相机 USB 直连若是 MTP 模式不会有盘符。'
        if (-not $NoPause) { Read-Host '   按回车退出' }
        exit 3
    } else {
        Write-Warn2 ("检测到 {0} 张卡，请选择" -f $cands.Count)
        for ($i = 0; $i -lt $cands.Count; $i++) {
            Write-Host ("       [{0}]  {1}  {2}" -f ($i + 1), $cands[$i].Root, $cands[$i].Label)
        }
        $pick = '1'
        if (-not $NoPause) { $pick = Read-Choice '   用哪个？' '1' }
        $pi = 0
        if ([int]::TryParse($pick, [ref]$pi) -and $pi -ge 1 -and $pi -le $cands.Count) { $source = $cands[$pi - 1].Root }
        else { $source = $cands[0].Root }
        Write-Ok ("使用相机卡：{0}" -f $source)
    }
}
if ($source -notmatch '\\$') { $source += '\' }

# --- 目标盘检查
Write-Step '检查目标位置'
# 备份盘整个没插时不要去创建目录，直接退出 3，交给监听器下次重试
$preQual = ''
try { $preQual = (Split-Path -Qualifier $DestinationRoot).TrimEnd(':') } catch { }
if ($preQual -and -not (Get-PSDrive -Name $preQual -ErrorAction SilentlyContinue)) {
    Write-Err2 ("备份盘 {0}: 未就绪，本次跳过（退出码 3）" -f $preQual)
    exit 3
}
if (-not (Test-Path -LiteralPath $DestinationRoot)) {
    if ($DryRun) {
        Write-Warn2 "目标目录不存在（演练模式，不创建）：$DestinationRoot"
    } elseif ($Auto) {
        New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null
        Write-Ok "已创建目标目录：$DestinationRoot"
    } else {
        $ans = Read-Choice ("目标目录不存在：{0}，现在创建？(Y/n)" -f $DestinationRoot) 'y'
        if ($ans -match '^[Nn]') { Write-Err2 '已取消'; if (-not $NoPause) { Read-Host '按回车退出' }; exit 1 }
        New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null
    }
}
Write-Ok "目标目录：$DestinationRoot"

$destQualifier = ''
try { $destQualifier = (Split-Path -Qualifier $DestinationRoot).TrimEnd(':') } catch { }
$destFree = [int64]0
if ($destQualifier) {
    $dp = Get-PSDrive -Name $destQualifier -ErrorAction SilentlyContinue
    if ($dp) { $destFree = [int64]$dp.Free; Write-Ok ("剩余空间：{0}" -f (Format-Size $destFree)) }
    else { Write-Err2 "目标盘 $destQualifier`: 不可用"; if (-not $NoPause) { Read-Host '按回车退出' }; exit 3 }
}

if ($destQualifier -and ($source.TrimEnd('\') -eq ($destQualifier + ':'))) {
    Write-Err2 '目标盘和源盘是同一个盘，拒绝执行'
    if (-not $NoPause) { Read-Host '按回车退出' }; exit 1
}

if (-not (Test-Path -LiteralPath (Join-Path $source 'DCIM'))) {
    Write-Err2 "源盘 $source 里没有 DCIM 目录，可能不是相机卡"
    Write-Info '用 -ResetConfig 重新指定'
    if (-not $NoPause) { Read-Host '按回车退出' }; exit 1
}

$volName = ''
try { $volName = (Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='" + $source.TrimEnd('\') + "'")).VolumeName } catch { }
Write-Ok ("源盘：{0}  卷标：{1}" -f $source, $(if ($volName) { $volName } else { '(无)' }))

# --- 读取卡内容
Write-Step '读取卡内容'
$srcFiles = @(Get-FileList $source -CameraOnly:(-not $AllFiles))
if ($srcFiles.Count -eq 0) {
    Write-Err2 '卡里没有找到任何文件，可能卡是空的'
    if (-not $NoPause) { Read-Host '按回车退出' }; exit 1
}
$srcBytes = [int64]0
foreach ($f in $srcFiles) { $srcBytes += $f.Size }
$validTimes = @($srcFiles | Where-Object { $_.Time.Year -ge 2000 })
$minT = $null; $maxT = $null
if ($validTimes.Count -gt 0) {
    $minT = ($validTimes | Measure-Object -Property Time -Minimum).Minimum
    $maxT = ($validTimes | Measure-Object -Property Time -Maximum).Maximum
}
Write-Ok ("文件数：{0}" -f $srcFiles.Count)
Write-Ok ("总大小：{0}" -f (Format-Size $srcBytes))
if ($minT) { Write-Ok ("拍摄时间范围：{0:yyyy-MM-dd HH:mm} ~ {1:yyyy-MM-dd HH:mm}" -f $minT, $maxT) }
else { Write-Warn2 '文件时间戳全部异常，无法推断拍摄日期，将使用今天' }

# --- 台账比对：只挑出没导入过的
Write-Step '比对导入台账'
$ledgerPath = Join-Path $DestinationRoot '_导入台账.csv'
$ledger = @{}
if ($Force) {
    Write-Warn2 '已指定 -Force，忽略台账，全部重新检查（仍然不覆盖已有文件）'
} else {
    $ledger = Load-Ledger $ledgerPath
    Write-Ok ("台账记录：{0} 个文件" -f $ledger.Count)

    # 台账为空、但备份里已经有东西 → 先重建，否则会重复导入
    $needRebuild = $false
    if ($RebuildLedger) { $needRebuild = $true }
    elseif ($ledger.Count -eq 0) {
        $dfs0 = @(Get-DateFolders $DestinationRoot)
        if ($dfs0.Count -gt 0) { $needRebuild = $true }
    }

    if ($needRebuild) {
        $dfs = @(Get-DateFolders $DestinationRoot)
        if ($dfs.Count -gt 0) {
            Write-Warn2 ("发现已有备份目录 {0} 个，但台账里没有它们的记录" -f $dfs.Count)
            Write-Info '不重建的话，这些已经备份过的照片会被当成新文件再拷一遍。'
            $doIt = 'y'
            if (-not $DryRun -and -not $RebuildLedger -and -not $Auto) {
                $doIt = Read-Choice '   扫描已有备份并建立台账？(Y/n)' 'y'
            }
            if ($doIt -match '^[Yy]') {
                if ($DryRun) {
                    Write-Info '（演练模式：不写台账，实际运行时会自动重建）'
                } else {
                    $rbCount = Rebuild-Ledger $DestinationRoot $ledgerPath
                    Write-Ok ("台账已重建：{0} 条记录" -f $rbCount)
                    $ledger = Load-Ledger $ledgerPath
                }
            }
        }
    }
}

$newFiles = @()
$knownCount = 0
foreach ($f in $srcFiles) {
    if (-not $Force) {
        $k = Get-LedgerKey $f.Rel $f.Size
        if ($ledger.ContainsKey($k)) { $knownCount++; continue }
    }
    $newFiles += $f
}
$newBytes = [int64]0
foreach ($f in $newFiles) { $newBytes += $f.Size }

# 拍摄日期取「本次新增文件」的最早时间，而不是整张卡的最早时间。
# 默认用法是不清卡，若按整张卡算，第二次导入会被卡上的老照片带回旧日期目录。
$newMinT = $null
$newMaxT = $null
$newTimes = @($newFiles | Where-Object { $_.Time.Year -ge 2000 })
if ($newTimes.Count -gt 0) {
    $newMinT = ($newTimes | Measure-Object -Property Time -Minimum).Minimum
    $newMaxT = ($newTimes | Measure-Object -Property Time -Maximum).Maximum
}

Write-Ok ("已导入过：{0} 个" -f $knownCount)
Write-Ok ("待导入新文件：{0} 个 / {1}" -f $newFiles.Count, (Format-Size $newBytes))

# --- 备份滤镜日志（Nolan 插件「滤镜记录」：SD 卡 ZVP\filter_log.csv，记录 文件名→滤镜名）
# 合并追加到备份根目录 _滤镜日志.csv（去重），卡格式化后滤镜映射也不丢；水印工具会按文件名读它显示滤镜名。
if (-not $DryRun) {
    $flogSrc = Join-Path $source 'ZVP\filter_log.csv'
    if (Test-Path -LiteralPath $flogSrc) {
        try {
            $flogDst = Join-Path $DestinationRoot '_滤镜日志.csv'
            $srcLines = @(Get-Content -LiteralPath $flogSrc -Encoding UTF8 -ErrorAction Stop | Where-Object { $_.Trim() -ne '' })
            if ($srcLines.Count -ge 2) {
                $existing = @{}
                if (Test-Path -LiteralPath $flogDst) {
                    foreach ($l in @(Get-Content -LiteralPath $flogDst -Encoding UTF8)) {
                        if ($l -and $l.Trim() -ne '') { $existing[$l.Trim()] = $true }
                    }
                } else {
                    $srcLines[0] | Out-File -LiteralPath $flogDst -Encoding UTF8
                }
                $flogAdded = 0
                foreach ($r in $srcLines[1..($srcLines.Count - 1)]) {
                    $key = $r.Trim()
                    if ($existing.ContainsKey($key)) { continue }
                    $r | Out-File -LiteralPath $flogDst -Encoding UTF8 -Append
                    $existing[$key] = $true
                    $flogAdded++
                }
                if ($flogAdded -gt 0) { Write-Ok ("滤镜日志：新增 {0} 条 -> _滤镜日志.csv" -f $flogAdded) }
            }
        } catch {
            Write-Warn2 ("滤镜日志合并失败（不影响照片导入）：" + $_.Exception.Message)
        }
    }
}

if ($newFiles.Count -eq 0) {
    Write-Host ''
    Write-Host '  ==================================================' -ForegroundColor Green
    Write-Host '   这张卡的内容已经全部导入过了，没有新文件' -ForegroundColor Green
    Write-Host '  ==================================================' -ForegroundColor Green
    Write-Host ("   备份位置：{0}" -f $DestinationRoot)
    Write-Host '   台账里都有记录，不会重复占用空间。' -ForegroundColor Yellow
    Write-Host '   如果确实要重新导入（比如备份被删了），加 -Force 参数。' -ForegroundColor Gray
    if (-not $NoPause) { Read-Host '   按回车退出' }
    exit 0
}

# --- 日期
$shootDate = $null
if ($DateOverride) {
    try { $shootDate = [datetime]::ParseExact($DateOverride, 'yyyy-MM-dd', $null) }
    catch { Write-Err2 "日期格式不对：$DateOverride（应为 2026-12-07）"; if (-not $NoPause) { Read-Host '按回车退出' }; exit 1 }
} else {
    if ($newMinT) { $shootDate = $newMinT.Date }
    elseif ($minT) { $shootDate = $minT.Date }
    else { $shootDate = (Get-Date).Date }
    if (-not $DryRun -and -not $Auto) {
        Write-Warn2 ("日期取自本次新增文件的最早时间：{0:yyyy-MM-dd}" -f $shootDate)
        Write-Info '如果相机时间设错了，或跨夜拍摄要归到后一天，请输入正确日期（回车跳过）'
        $dAns = Read-Choice '   日期 yyyy-MM-dd' ''
        if ($dAns) {
            try { $shootDate = [datetime]::ParseExact($dAns, 'yyyy-MM-dd', $null) }
            catch { Write-Warn2 '格式不对，沿用自动识别的日期' }
        }
    }
}

# --- 事件名
if ([string]::IsNullOrWhiteSpace($EventName)) {
    if ($Auto) {
        $EventName = '自动导入'
    } elseif (-not $DryRun) {
        Write-Step '事件名（可留空）'
        Write-Info '例：校园活动、女儿生日、家庭聚会。想不出来直接回车，以后可以改名。'
        $EventName = Read-Host '   事件名'
    }
}
$EventName = Clean-Name $EventName

# --- 目标路径：按拍摄日期分组，一天一个目录
# 自动备份往往一次补上好几天的素材，全塞进最早那天的目录会让归档错乱
$plan = @()
if ($DateOverride) {
    $plan = @([pscustomobject]@{ Date = $shootDate; Files = @($newFiles) })
} else {
    foreach ($gg in ($newFiles | Group-Object { $_.Time.ToString('yyyy-MM-dd') } | Sort-Object Name)) {
        $plan += [pscustomobject]@{
            Date  = [datetime]::ParseExact($gg.Name, 'yyyy-MM-dd', $null)
            Files = @($gg.Group)
        }
    }
}

$targetOf  = @{}
$groupInfo = @()
foreach ($p in $plan) {
    $d = $p.Date
    if ($cfg.Structure -eq 'Year') { $yearDir = Join-Path $DestinationRoot ('{0:yyyy}' -f $d) }
    else { $yearDir = $DestinationRoot }
    $baseName = '{0:yyyy-MM-dd}' -f $d
    if ($EventName) { $baseName = $baseName + '_' + $EventName }

    if (-not $DryRun -and -not (Test-Path -LiteralPath $yearDir)) {
        New-Item -ItemType Directory -Path $yearDir -Force | Out-Null
    }

    $fp = Join-Path $yearDir $baseName
    $seq = 2
    if (Test-Path -LiteralPath $fp) {
        $ex = Get-DataStats $fp
        if ($ex.Count -eq 0) {
            Write-Warn2 ("目录已存在但为空，直接使用：{0}" -f (Split-Path -Leaf $fp))
        } else {
            Write-Warn2 ("同一天已有目录：{0}" -f (Split-Path -Leaf $fp))
            Write-Info ("里面已有 {0} 个文件 / {1}" -f $ex.Count, (Format-Size $ex.Bytes))
            $choice = '1'
            if (-not $DryRun -and -not $Auto) {
                Write-Host '       [1] 合并进去（只补新文件，同名一律跳过，绝不覆盖）'
                Write-Host '       [2] 另建一个 _2 目录'
                $choice = Read-Choice '   选哪个？(1/2)' '1'
            } else {
                Write-Info '（自动/演练模式：合并进去）'
            }
            if ($choice -ne '1') {
                while (Test-Path -LiteralPath $fp) {
                    $fp = Join-Path $yearDir ($baseName + '_' + $seq)
                    $seq++
                }
            }
        }
    }

    foreach ($f in $p.Files) { $targetOf[$f.Rel] = $fp }
    $groupInfo += [pscustomobject]@{ Date = $d; Folder = $fp; Count = $p.Files.Count }
}

# --- 目标文件名：平铺进日期目录，不再套一层 DCIM\101MSDCF
# 卡里的 DCIM\xxxMSDCF 只是相机的存储约定，对翻照片毫无意义，白多两次点击。
# 但不同子目录确实可能撞名（自己导出的多个修图版本，同名不同内容），
# 所以撞名时把后来者放进 _重名文件\<卡内相对目录>\，保证不覆盖、不丢文件。
# 取名顺序按「路径深度 -> 路径名」，让相机原片优先占平铺位，子目录里的变体靠后。
$dstPathOf    = @{}
$claimed      = @{}
$conflictDirs = @{}
$ordered      = @($newFiles | Sort-Object -Property @{ Expression = { @($_.Rel -split '\\').Count } }, @{ Expression = { $_.Rel } })
foreach ($f in $ordered) {
    $folder = $targetOf[$f.Rel]
    $leaf   = Split-Path -Leaf $f.Rel
    $p      = Join-Path $folder $leaf
    $needAlt = $false

    if ($claimed.ContainsKey($p.ToLowerInvariant())) {
        # 本次导入内部就撞了：两个不同卡目录里的同名文件
        $needAlt = $true
    } elseif (Test-Path -LiteralPath $p) {
        $len = (Get-Item -LiteralPath $p -Force).Length
        # 比源大 = 真正的同名异内容，让位；比源小 = 上次中断的半截文件，原地重拷
        if ($len -gt $f.Size) { $needAlt = $true }
    }

    if ($needAlt) {
        $relDir = Split-Path -Parent $f.Rel
        $altDir = Join-Path $folder '_重名文件'
        if ($relDir) { $altDir = Join-Path $altDir $relDir }
        $p = Join-Path $altDir $leaf
        $conflictDirs[$altDir] = 1
    }

    $claimed[$p.ToLowerInvariant()] = 1
    $dstPathOf[$f.Rel] = $p
}

# --- 空间
$need = [int64]($newBytes * 1.02)
if ($destFree -gt 0 -and $destFree -lt $need) {
    Write-Err2 ("空间不够：需要约 {0}，剩余 {1}" -f (Format-Size $need), (Format-Size $destFree))
    if (-not $NoPause) { Read-Host '按回车退出' }; exit 1
}

Write-Step '本次导入计划'
Write-Host ("   源　　：{0}" -f $source)
foreach ($gi in $groupInfo) {
    Write-Host ("   目标　：{0}   ({1} 个)" -f $gi.Folder, $gi.Count)
}
Write-Host ("   新文件：{0} 个 / {1}" -f $newFiles.Count, (Format-Size $newBytes))
if ($knownCount -gt 0) { Write-Host ("   跳过　：{0} 个（台账里已有记录）" -f $knownCount) -ForegroundColor DarkGray }

if ($DryRun) {
    Write-Host ''
    Write-Ok '演练结束，未复制任何文件、未写台账'
    if (-not $NoPause) { Read-Host '按回车退出' }
    exit 0
}

$confirm = 'y'
if (-not $Auto) { $confirm = Read-Choice '   确认开始？(Y/n)' 'y' }
if ($confirm -match '^[Nn]') { Write-Warn2 '已取消'; if (-not $NoPause) { Read-Host '按回车退出' }; exit 1 }

# --- 逐文件复制
Write-Step '正在复制（只拷新文件，别拔线）'
$copied = 0
$skippedExist = 0
$repaired = @()
$failed = @()
$conflicts = @()
$ledgerRows = @()
$now = Get-Date
$idx = 0

foreach ($f in $newFiles) {
    $idx++
    $dst = $dstPathOf[$f.Rel]
    $dstDir = Split-Path -Parent $dst

    # 目标已存在时，分三种情况处理：
    #   大小相同            -> 上次已拷好，记账跳过
    #   目标比源小（截断）  -> 上次复制中途被打断（拔线/断电），是半截文件，必须重拷
    #   目标比源大          -> 真正的同名异内容，保守跳过，绝不覆盖
    $overwrite = $false
    if (Test-Path -LiteralPath $dst) {
        $dstLen = (Get-Item -LiteralPath $dst -Force).Length
        if ($dstLen -eq $f.Size) {
            # 目标已有同内容文件（可能是上次中断留下的），记账但不重拷
            $skippedExist++
            $ledgerRows += [pscustomobject]@{ Rel = $f.Rel; Size = $f.Size; When = $now.ToString('yyyy-MM-dd HH:mm:ss'); Target = $targetOf[$f.Rel]; Label = $volName }
            continue
        } elseif ($dstLen -lt $f.Size) {
            # 半截文件：不重拷的话它会一直卡在这里，因为它的「名字+大小」永远对不上
            # 台账里的记录，每次插卡都会被当成新文件再撞一次墙，坏文件永久留存。
            $repaired += $f.Rel
            $overwrite = $true
        } else {
            $conflicts += $f.Rel
            continue
        }
    }

    if (-not (Test-Path -LiteralPath $dstDir)) {
        New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
    }

    $ok = $false
    for ($try = 1; $try -le 3; $try++) {
        try {
            [System.IO.File]::Copy($f.Full, $dst, $overwrite)
            [System.IO.File]::SetLastWriteTime($dst, $f.Time)
            $ok = $true
            break
        } catch {
            Start-Sleep -Milliseconds 400
        }
    }

    if ($ok) {
        if ($overwrite) {
            Write-Info ("   已修复半截文件：{0}" -f $f.Rel)
        } else {
            $copied++
        }
        $ledgerRows += [pscustomobject]@{ Rel = $f.Rel; Size = $f.Size; When = $now.ToString('yyyy-MM-dd HH:mm:ss'); Target = $targetOf[$f.Rel]; Label = $volName }
    } else {
        $failed += $f.Rel
    }

    if (($idx % 20) -eq 0) {
        Write-Host ("       进度 {0}/{1}" -f $idx, $newFiles.Count) -ForegroundColor DarkGray
    }
}

Write-Ok ("已复制：{0} 个" -f ($copied + $repaired.Count))
if ($skippedExist -gt 0) { Write-Warn2 ("目标已有同内容文件，跳过：{0} 个" -f $skippedExist) }
if ($repaired.Count -gt 0) {
    Write-Warn2 ("其中 {0} 个是上次复制中断留下的半截文件，已重新拷贝覆盖" -f $repaired.Count)
    $repaired | Select-Object -First 5 | ForEach-Object { Write-Info ("   " + $_) }
}
if ($conflicts.Count -gt 0) {
    Write-Warn2 ("目标存在同名但更大的文件，已跳过不覆盖：{0} 个" -f $conflicts.Count)
    $conflicts | Select-Object -First 5 | ForEach-Object { Write-Info ("   " + $_) }
}
if ($failed.Count -gt 0) {
    Write-Err2 ("复制失败：{0} 个" -f $failed.Count)
    $failed | Select-Object -First 5 | ForEach-Object { Write-Info ("   " + $_) }
    Write-Info '失败的文件不会记入台账，下次插卡会自动重试'
}

# --- 重名兜底目录：留一张说明，免得下次自己看到一头雾水
if (-not $DryRun) {
    foreach ($cd in @($conflictDirs.Keys)) {
        if (-not (Test-Path -LiteralPath $cd)) { continue }
        $note = Join-Path $cd '_说明.txt'
        if (Test-Path -LiteralPath $note) { continue }
        $noteLines = @(
            '这个目录里的文件，是从卡内子目录搬过来的「重名备份」。'
            ''
            '为什么会重名：'
            '  同一个日期目录里出现了文件名相同、内容却不同的文件。'
            '  常见于自己导出的多个修图版本（比如 RAW、清透人像、未命名导出），'
            '  它们的文件名都还叫 DSC01234.jpg，平铺时没法并存。'
            ''
            '为什么放在这里：'
            '  平铺时先到的占住日期目录最外层，后来者放进来，'
            '  目录名就是它在卡里的原始位置。谁都不会被覆盖、改名或删除。'
            ''
            '要不要处理：'
            '  平时不用管。如果想清理，确认哪一版是你要的，删掉其余的即可。'
        )
        $noteLines | Out-File -LiteralPath $note -Encoding UTF8
    }
}

# --- 逐文件校验
Write-Step '校验完整性'
$verifyFail = @()
foreach ($f in $newFiles) {
    if ($conflicts -contains $f.Rel) { continue }
    if ($failed -contains $f.Rel) { continue }
    $dst = $dstPathOf[$f.Rel]
    if (-not (Test-Path -LiteralPath $dst)) { $verifyFail += $f.Rel; continue }
    $dstLen = (Get-Item -LiteralPath $dst -Force).Length
    if ($dstLen -ne $f.Size) { $verifyFail += $f.Rel }
}

$okCount = $copied + $skippedExist + $repaired.Count
if ($verifyFail.Count -gt 0) {
    Write-Err2 ("校验不通过：{0} 个文件大小对不上" -f $verifyFail.Count)
    $verifyFail | Select-Object -First 5 | ForEach-Object { Write-Info ("   " + $_) }
    Write-Info '不要删卡！检查线/USB口后重跑，台账里没记的会自动重试'
} elseif ($failed.Count -gt 0) {
    Write-Warn2 ("校验：{0} 个通过，{1} 个复制失败（未入台账，下次插卡自动重试）" -f $okCount, $failed.Count)
} elseif ($okCount -eq 0) {
    Write-Warn2 '本次没有拷进新文件，无需校验'
} else {
    Write-Ok ("校验通过：{0} 个文件大小全部一致" -f $okCount)
}

# --- 写台账（只记「复制成功 + 校验通过」的）
# 之前这里是原样写 $ledgerRows，导致校验没过的残缺文件也被记账，
# 下次插卡被台账挡掉、永远不重试。现在先把异常文件剔掉。
$badRel = @{}
foreach ($r in (@($conflicts) + @($failed) + @($verifyFail))) {
    if ($r) { $badRel[$r.ToLowerInvariant()] = 1 }
}
$goodRows = @($ledgerRows | Where-Object { -not $badRel.ContainsKey($_.Rel.ToLowerInvariant()) })
$badCount = $ledgerRows.Count - $goodRows.Count
if ($badCount -gt 0) { Write-Warn2 ("未入台账（复制或校验未通过）：{0} 个" -f $badCount) }
if ($goodRows.Count -gt 0) {
    Add-LedgerRows $ledgerPath $goodRows
    Write-Ok ("台账已更新：+{0} 条" -f $goodRows.Count)
}

# --- 可选：清理相机卡（两次确认，默认不删）
$deletedCount = 0
if ($verifyFail.Count -eq 0 -and $failed.Count -eq 0 -and $newFiles.Count -gt 0 -and -not $NoPause -and -not $Auto) {
    Write-Step '是否清理相机卡？'
    Write-Info '这次导入的文件已经全部校验通过，可以从卡上删掉腾空间。'
    Write-Info '默认不删。想保留就一路回车。'
    $d1 = Read-Choice '   删除卡上这些文件吗？(y/N)' 'n'
    if ($d1 -match '^[Yy]') {
        Write-Host ''
        Write-Warn2 ("即将从 {0} 永久删除 {1} 个文件，删掉后无法恢复。" -f $source, ($newFiles.Count - $conflicts.Count))
        Write-Info '请先确认备份里的文件是完整的，再决定删。'
        $d2 = Read-Choice '   确认请输入 DELETE（大写英文），其他任何输入都取消' ''
        if ($d2 -eq 'DELETE' -or $d2 -eq 'delete') {
            foreach ($f in $newFiles) {
                if ($conflicts -contains $f.Rel) { continue }
                $dst = $dstPathOf[$f.Rel]
                if (-not (Test-Path -LiteralPath $dst)) { continue }
                if ((Get-Item -LiteralPath $dst -Force).Length -ne $f.Size) { continue }
                try { [System.IO.File]::Delete($f.Full); $deletedCount++ } catch { }
            }
            Write-Ok ("已从卡上删除 {0} 个文件" -f $deletedCount)
            Write-Info '卡上的文件夹结构保留着，相机下次会继续沿用。'
        } else {
            Write-Info '已取消，卡上文件全部保留'
        }
    } else {
        Write-Info '卡上文件全部保留'
    }
}

# --- 导入记录 + 总表：按日期目录分别写
$csvPath = Join-Path $DestinationRoot '_导入总表.csv'
$isNewCsv = -not (Test-Path -LiteralPath $csvPath)
if ($isNewCsv) {
    '日期,事件,来源盘,卷标,本次新增,跳过已导入,新增字节,目标路径,导入时间,新增大小' | Out-File -LiteralPath $csvPath -Encoding UTF8
}
$failLower = @($failed | ForEach-Object { $_.ToLowerInvariant() })
$confLower = @($conflicts | ForEach-Object { $_.ToLowerInvariant() })
$folderOk = @{}
$gIdx = 0

foreach ($gi in $groupInfo) {
    $folder = $gi.Folder
    $gf = @($newFiles | Where-Object { $targetOf[$_.Rel] -eq $folder })
    $gOk = @($gf | Where-Object { -not $badRel.ContainsKey($_.Rel.ToLowerInvariant()) })
    $gFail = @($gf | Where-Object { $failLower -contains $_.Rel.ToLowerInvariant() })
    $gConf = @($gf | Where-Object { $confLower -contains $_.Rel.ToLowerInvariant() })
    $folderOk[$folder] = $gOk.Count

    $gBytes = [int64]0
    foreach ($x in $gOk) { $gBytes += $x.Size }
    $gMin = $null; $gMax = $null
    $gt = @($gf | Where-Object { $_.Time.Year -ge 2000 })
    if ($gt.Count -gt 0) {
        $gMin = ($gt | Measure-Object -Property Time -Minimum).Minimum
        $gMax = ($gt | Measure-Object -Property Time -Maximum).Maximum
    }
    $rangeText = '(时间戳异常，无法判断)'
    if ($gMin) { $rangeText = ('{0:yyyy-MM-dd HH:mm} ~ {1:yyyy-MM-dd HH:mm}' -f $gMin, $gMax) }

    $recordPath = Join-Path $folder '_导入记录.txt'
    $lines = @(
        ("导入时间：{0:yyyy-MM-dd HH:mm:ss}" -f $now)
        "来源盘　：$source"
        "卷　　标：$(if ($volName) { $volName } else { '(无)' })"
        ("拍摄日期：{0:yyyy-MM-dd}" -f $gi.Date)
        "事件名称：$(if ($EventName) { $EventName } else { '(未命名)' })"
        "卡上总数：$($srcFiles.Count) 个 / $(Format-Size $srcBytes)"
        "本次新增：$($gOk.Count) 个 / $(Format-Size $gBytes)"
        "跳过台账：$knownCount 个（整卡统计，不分目录）"
        "同名冲突：$($gConf.Count) 个"
        "半截修复：$(@($repaired | Where-Object { $targetOf[$_] -eq $folder }).Count) 个"
        "复制失败：$($gFail.Count) 个"
        "卡清理　：$deletedCount 个"
        "时间范围：$rangeText"
        "导入工具：import-camera.ps1"
        ""
        "提示：日期取自卡内文件时间。若相机时间不准，请手动改目录名。"
    )
    if (Test-Path -LiteralPath $recordPath) {
        '' | Out-File -LiteralPath $recordPath -Encoding UTF8 -Append
        ('--- 再次导入 ' + $now.ToString('yyyy-MM-dd HH:mm:ss') + ' ---') | Out-File -LiteralPath $recordPath -Encoding UTF8 -Append
        $lines | Out-File -LiteralPath $recordPath -Encoding UTF8 -Append
    } else {
        $lines | Out-File -LiteralPath $recordPath -Encoding UTF8
    }

    $skipCol = 0
    if ($gIdx -eq 0) { $skipCol = $knownCount }
    $row = '"{0:yyyy-MM-dd}","{1}","{2}","{3}","{4}","{5}","{6}","{7}","{8:yyyy-MM-dd HH:mm}","{9}"' -f `
        $gi.Date, $EventName, $source, $volName, $gOk.Count, $skipCol, $gBytes, $folder, $now, (Format-Size $gBytes)
    $row | Out-File -LiteralPath $csvPath -Encoding UTF8 -Append
    $gIdx++
}

# --- 自动模式：追加一行机器可读的日志，供监听器/事后核对
if ($Auto) {
    $autoLog = Join-Path $DestinationRoot '_自动导入日志.txt'
    $dirs = (($groupInfo | ForEach-Object { Split-Path -Leaf $_.Folder }) -join ' + ')
    $line = '{0} | 源 {1} | 新增 {2} 个 / {3} | 跳过 {4} 失败 {5} 校验失败 {6} | 目录 {7}' -f `
        (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $source, $copied, (Format-Size $newBytes), `
        $knownCount, $failed.Count, $verifyFail.Count, $dirs
    $line | Out-File -LiteralPath $autoLog -Encoding UTF8 -Append
}

# --- 完成
Write-Host ''
Write-Host '  ==================================================' -ForegroundColor Green
Write-Host '   导入完成' -ForegroundColor Green
Write-Host '  ==================================================' -ForegroundColor Green
foreach ($gi in $groupInfo) {
    $n = 0
    if ($folderOk.ContainsKey($gi.Folder)) { $n = $folderOk[$gi.Folder] }
    Write-Host ("   位置：{0}   ({1} 个)" -f $gi.Folder, $n)
}
Write-Host ("   新增：{0} 个文件" -f ($copied + $repaired.Count))
if ($repaired.Count -gt 0) {
    Write-Host ("   其中修复上次中断的半截文件：{0} 个" -f $repaired.Count) -ForegroundColor Yellow
}
Write-Host ''
if ($deletedCount -gt 0) {
    Write-Host ("   卡上已清理：{0} 个文件（文件夹结构保留）" -f $deletedCount) -ForegroundColor Yellow
} else {
    Write-Host '   卡上内容没有动。' -ForegroundColor Yellow
}
Write-Host '   即使忘了清卡，下次插上也不会重复导入。' -ForegroundColor Yellow
Write-Host '   重要素材建议再往云上放一份（3-2-1 原则）。' -ForegroundColor Yellow

if (-not $NoPause) {
    $open = Read-Choice '   现在打开目标文件夹？(Y/n)' 'y'
    if ($open -notmatch '^[Nn]') {
        if ($groupInfo.Count -eq 1) { Start-Process explorer.exe $groupInfo[0].Folder }
        else { Start-Process explorer.exe $DestinationRoot }
    }
    Read-Host '   按回车退出'
}

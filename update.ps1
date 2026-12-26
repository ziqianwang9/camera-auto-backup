# =====================================================================
#  检查更新（仅双击「检查更新.bat」时运行，平时绝不联网）
#
#  规则：
#   1. 先查 Gitee 最新 Release，失败回退 GitHub；两个都不通就提示手动下载。
#   2. 只覆盖程序文件；update.json 的 keep 列表里列出的配置、台账、日志、
#      签名、素材目录一律不碰。
#   3. 覆盖前结束本工具旧进程；绝不删除原目录里的任何文件。
# =====================================================================
param([switch]$CheckOnly, [switch]$Yes)

$ErrorActionPreference = "Stop"
$global:ProgressPreference = "SilentlyContinue"
$root = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$cfgPath = Join-Path $root "update.json"
if (-not (Test-Path -LiteralPath $cfgPath)) {
    Write-Host "缺少 update.json，无法检查更新。" -ForegroundColor Red
    exit 1
}
$cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$verFile = Join-Path $root "version.txt"
$localVer = if (Test-Path -LiteralPath $verFile) { (Get-Content -LiteralPath $verFile -Raw -Encoding UTF8).Trim() } else { "v0.0.0" }

function To-Version([string]$s) {
    $n = ($s -replace '^v', '').Trim()
    try { return [version]$n } catch { return [version]"0.0.0.0" }
}

function Get-LatestTag([string]$api) {
    try {
        $r = Invoke-RestMethod -Uri $api -TimeoutSec 8 -Headers @{ "User-Agent" = "WorkBuddyUpdater" } -ErrorAction Stop
        if ($r -and $r.tag_name) { return $r.tag_name.Trim() }
    } catch { }
    return $null
}

Write-Host ""
Write-Host "=============================================" -ForegroundColor Cyan
Write-Host (" {0} · 检查更新" -f $cfg.name) -ForegroundColor Cyan
Write-Host "=============================================" -ForegroundColor Cyan
Write-Host ("当前版本 : {0}" -f $localVer)
Write-Host "正在查询最新版本（仅本次检查联网）…" -ForegroundColor DarkGray

$tag = $null
$source = ""
if ($cfg.gitee) {
    $tag = Get-LatestTag ("https://gitee.com/api/v5/repos/{0}/releases/latest" -f $cfg.gitee)
    if ($tag) { $source = "Gitee" }
}
if (-not $tag -and $cfg.github) {
    $tag = Get-LatestTag ("https://api.github.com/repos/{0}/releases/latest" -f $cfg.github)
    if ($tag) { $source = "GitHub" }
}
if (-not $tag) {
    Write-Host ""
    Write-Host "暂时连不上 Gitee / GitHub，无法检查更新。" -ForegroundColor Yellow
    Write-Host ("可手动到 https://gitee.com/{0}/releases 或 https://github.com/{0}/releases 查看。" -f $cfg.gitee)
    exit 0
}

Write-Host ("最新版本 : {0}（来源：{1}）" -f $tag, $source)
if ((To-Version $tag) -le (To-Version $localVer)) {
    Write-Host ""
    Write-Host "已是最新版本，无需更新。" -ForegroundColor Green
    exit 0
}
if ($CheckOnly) { exit 0 }

if (-not $Yes) {
    $ans = Read-Host ("发现新版本 {0}，是否现在更新？[y/N]" -f $tag)
    if ($ans.Trim().ToLower() -notin @("y", "yes")) {
        Write-Host "已取消，未改动任何文件。"
        exit 0
    }
}

$urls = @()
if ($cfg.gitee)  { $urls += "https://gitee.com/{0}/repository/archive/{1}.zip" -f $cfg.gitee, $tag }
if ($cfg.github) { $urls += "https://github.com/{0}/archive/refs/tags/{1}.zip" -f $cfg.github, $tag }
$tmpZip = Join-Path $env:TEMP ("wbupd_{0}_{1}.zip" -f $cfg.repo, $tag)
$tmpDir = Join-Path $env:TEMP ("wbupd_{0}_{1}" -f $cfg.repo, $tag)
try {
    $downloaded = $false
    foreach ($u in $urls) {
        $which = if ($u -match "github.com") { "GitHub" } else { "Gitee" }
        try {
            Write-Host ("正在下载新版本（{0}）…" -f $which) -ForegroundColor DarkGray
            Invoke-WebRequest -Uri $u -OutFile $tmpZip -TimeoutSec 180 -UseBasicParsing -ErrorAction Stop
            $head = [IO.File]::ReadAllBytes($tmpZip)
            if ($head.Length -lt 2 -or $head[0] -ne 0x50 -or $head[1] -ne 0x4B) {
                throw "返回的不是 zip 压缩包"
            }
            $downloaded = $true
            break
        } catch {
            Write-Host ("  {0} 下载不可用，自动换另一个源…" -f $which) -ForegroundColor DarkGray
        }
    }
    if (-not $downloaded) { throw "Gitee 与 GitHub 均无法下载版本包，请手动下载 ZIP 解压覆盖" }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
    Expand-Archive -LiteralPath $tmpZip -DestinationPath $tmpDir -Force
    $srcRoot = $tmpDir
    $sub = @(Get-ChildItem -LiteralPath $tmpDir -Directory -ErrorAction SilentlyContinue)
    if ($sub.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $sub[0].FullName "update.json"))) {
        $srcRoot = $sub[0].FullName
    }
    if (-not (Test-Path -LiteralPath (Join-Path $srcRoot "update.json"))) {
        throw "压缩包结构异常（找不到 update.json）"
    }

    # 结束本工具旧进程（只处理本工具，不动其它程序）
    foreach ($pname in @($cfg.stopProcess)) {
        if ([string]::IsNullOrWhiteSpace($pname)) { continue }
        Get-Process -Name $pname -ErrorAction SilentlyContinue | ForEach-Object {
            try { Stop-Process -Id $_.Id -Force -ErrorAction Stop; Write-Host ("已关闭旧进程：{0}" -f $pname) -ForegroundColor DarkGray } catch { }
        }
    }
    foreach ($pat in @($cfg.stopCommandLine)) {
        if ([string]::IsNullOrWhiteSpace($pat)) { continue }
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -match [regex]::Escape($pat) } |
            ForEach-Object {
                try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop; Write-Host ("已关闭旧监听：{0}" -f $pat) -ForegroundColor DarkGray } catch { }
            }
    }

    $keep = @($cfg.keep)
    $copied = 0
    $skipped = 0
    Get-ChildItem -LiteralPath $srcRoot -Recurse -File -Force | ForEach-Object {
        $rel = $_.FullName.Substring($srcRoot.Length).TrimStart('\', '/')
        if ($rel -match '(^|[\\/])\.git([\\/]|$)' -or $rel -like '*\.git\*') { return }
        $protected = $false
        foreach ($k in $keep) {
            $kk = ($k -replace '/', '\').TrimEnd('\')
            if ($rel -eq $kk -or $rel.StartsWith($kk + '\', [StringComparison]::OrdinalIgnoreCase) -or $rel -like $kk) { $protected = $true; break }
        }
        if ($protected) { $skipped++; return }
        $dst = Join-Path $root $rel
        $dstDir = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
        Copy-Item -LiteralPath $_.FullName -Destination $dst -Force -ErrorAction Stop
        $copied++
    }
    [IO.File]::WriteAllText($verFile, $tag, (New-Object System.Text.UTF8Encoding($false)))

    Write-Host ""
    Write-Host ("更新完成：覆盖 {0} 个程序文件，保护 {1} 个配置/数据文件。" -f $copied, $skipped) -ForegroundColor Green
    if ($cfg.restartCommand) {
        try {
            Invoke-Expression $cfg.restartCommand
            Write-Host "已重新启动后台监听。" -ForegroundColor Green
        } catch {
            Write-Host ("重启监听失败，可双击「启动.bat」恢复：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    Write-Host ("当前版本：{0}。右键菜单和开机自启无需重装。" -f $tag) -ForegroundColor Green
} catch {
    Write-Host ("更新失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host "原文件未被删除，可重新下载完整压缩包解压覆盖。"
    exit 1
} finally {
    foreach ($p in @($tmpZip, $tmpDir)) {
        if (Test-Path -LiteralPath $p) { try { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
    }
}

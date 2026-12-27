<#
.SYNOPSIS
    相机卡备份工具 —— 生成一份可以直接发给别人的干净副本。

.DESCRIPTION
    你正在用的这一套配置（备份路径、台账、日志）不会被动。
    脚本另建一个目录，只放程序文件，config.json 写成「全新未配置」状态。

    接收人拿到后双击「启动.bat」，首次配置里会问「要不要装插卡自动备份」，
    回车就装好了，不需要管理员权限。

.PARAMETER OutDir
    发布包输出目录，默认 D:\相机备份工具_发布

.EXAMPLE
    .\准备发布.ps1
    .\准备发布.ps1 -OutDir 'D:\给别人'
#>

[CmdletBinding()]
param([string]$OutDir = 'D:\相机备份工具_发布')

$ErrorActionPreference = 'Stop'

$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }

$Target = Join-Path $OutDir '相机备份工具'

# 只带这些文件走。台账、日志、运行状态、迁移备份一律不带。
$Files = @(
    'import-camera.ps1'
    'watch-camera.ps1'
    'menu.ps1'
    'setup-autostart.ps1'
    'wifi-import.ps1'
    '主界面.ps1'
    '设置.ps1'
    '设置.bat'
    '启动.bat'
    '启动监听.vbs'
    '启动WiFi监听.vbs'
    '安装自动备份.bat'
    '卸载自动备份.bat'
    '重置为全新状态.bat'
    '相机卡导入.bat'
    'WiFi 拉取一次.bat'
    '检查更新.bat'
    'update.ps1'
    'update.json'
    'version.txt'
    'config.template.json'
    'README.md'
    '使用说明.md'
)

Write-Host ''
Write-Host '  生成发布包' -ForegroundColor White
Write-Host '  ------------------------------------------------------------' -ForegroundColor DarkGray

# 先核对源文件齐不齐，缺一个就停
$missing = @($Files | Where-Object { -not (Test-Path -LiteralPath (Join-Path $ScriptDir $_)) })
if ($missing.Count -gt 0) {
    Write-Host '  缺少文件，没有生成：' -ForegroundColor Red
    $missing | ForEach-Object { Write-Host ('    ' + $_) -ForegroundColor Red }
    exit 1
}

if (Test-Path -LiteralPath $Target) {
    Write-Host ("  目标已存在，先清掉：{0}" -f $Target) -ForegroundColor Yellow
    Remove-Item -LiteralPath $Target -Recurse -Force
}
New-Item -ItemType Directory -Path $Target -Force | Out-Null

foreach ($f in $Files) {
    Copy-Item -LiteralPath (Join-Path $ScriptDir $f) -Destination (Join-Path $Target $f) -Force
}
Write-Host ("  已复制 {0} 个程序文件" -f $Files.Count) -ForegroundColor Green

# 空白配置：接收人打开就是首次向导
$blank = [pscustomobject]@{
    Version = 2; Configured = $false
    SourceDrive = ''; SourceLabel = ''
    DestinationRoot = ''; Structure = 'Year'
    EventName = '自动导入'; LastUsed = ''
}
$enc = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText((Join-Path $Target 'config.json'), ($blank | ConvertTo-Json -Depth 4), $enc)
Write-Host '  config.json 已重置为未配置状态' -ForegroundColor Green

# 给接收人的一页纸
$readme = @'
相机卡备份工具 —— 怎么开始

一、先解压到一个固定的地方
   建议 D:\相机备份工具
   不要放在桌面或下载文件夹里，以后清理容易被删。
   也不要放在移动硬盘上——硬盘一拔，开机自启就失效了。

二、双击「启动.bat」
   会问你三件事：
     1) 备份到哪个文件夹   -> 直接回车用建议路径，或输入你自己的路径
     2) 目录结构           -> 自动判断，不用管
     3) 要不要装插卡自动备份 -> 直接回车，装

   装完就已经设置好开机自启了，不需要再做别的。
   全程不需要管理员权限。

三、验证
   插上相机卡（或用读卡器），几秒后右下角会弹出「相机卡已自动备份」。
   想确认状态：双击「启动.bat」打开图形主界面，能看到插卡监测与 WiFi 监测状态。
   以后想更新：双击「检查更新.bat」，有新版会先问你是否更新。

四、常见问题
   Q: 弹窗提示「备份位置 X: 在这台电脑上不存在」
   A: 说明这个文件夹是从别人那里直接拷来的，还留着对方的配置。
      双击「打开设置.bat」重新选备份目录，再双击「安装自动备份.bat」。

   Q: 双击 .bat 没反应 / 提示被拦截
   A: 文件是网上下载的，Windows 会加个「来自网络」的标记。
      右键 .bat -> 属性 -> 勾「解除锁定」-> 确定，再双击。

   Q: 杀毒软件报毒
   A: 这个工具会写一条开机启动项，还会用隐藏窗口跑 PowerShell，
      行为特征跟某些恶意软件相似，可能被误报。
      放行即可，所有源码都是 .ps1 纯文本，可以自己打开看。

   Q: 相机插上没反应
   A: 先确认相机是不是「MTP 模式」连接的。这套工具只能识别有盘符的设备
      （相机设置里选「大容量存储」/「USB 存储」，或直接用读卡器）。
      手机也一样，要开 U 盘模式才认。

   Q: 已经备份过的照片会不会重复导入
   A: 不会。备份目录里的 _导入台账.csv 逐文件记账，导过的直接跳过。
      这个文件别删。

五、卸载
   双击「卸载自动备份.bat」，确认输入 Y —— 一键彻底卸载：
   移除开机启动项、停掉监听进程、删除整个工具文件夹。
   已经备份的照片、视频和台账（_导入台账.csv）一张不动。
   只想临时关掉插卡自启不删程序：双击「打开设置.bat」取消勾选「插卡自动监测」。
'@
[System.IO.File]::WriteAllText((Join-Path $Target '先看这里.txt'), $readme, $enc)
Write-Host '  已生成「先看这里.txt」' -ForegroundColor Green

# 顺手打个 zip，发微信/邮件方便
$zip = Join-Path $OutDir '相机备份工具.zip'
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
try {
    Compress-Archive -Path (Join-Path $Target '*') -DestinationPath $zip -CompressionLevel Optimal
    $zipSize = (Get-Item -LiteralPath $zip).Length
} catch {
    $zipSize = 0
}

Write-Host ''
Write-Host '  完成' -ForegroundColor Green
Write-Host '  ------------------------------------------------------------' -ForegroundColor DarkGray
Write-Host ("   发布目录：{0}" -f $Target)
if ($zipSize -gt 0) {
    Write-Host ("   压缩包　：{0}  ({1:N0} KB)" -f $zip, ($zipSize / 1KB))
}
Write-Host ''
Write-Host '   接收人操作：解压 -> 双击「启动.bat」-> 首次配置第 3 问回车' -ForegroundColor White
Write-Host ''
Write-Host '   你当前正在用的这套配置没有被改动。' -ForegroundColor DarkGray
Write-Host ''

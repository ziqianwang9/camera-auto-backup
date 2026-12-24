@echo off
title Camera Backup Uninstall
cd /d "%TEMP%"
echo.
echo  ================================================
echo   相机卡备份工具 —— 一键卸载
echo  ================================================
echo.
echo  此操作会删除以下内容，且无法撤销：
echo    1. 开机自启动项（CameraAutoBackup）
echo    2. 正在运行的监听进程
echo    3. 整个工具文件夹及其中所有文件（含脚本、config.json、日志）
echo.
echo  不会删除：已经备份的照片和视频，以及备份目录里的 _导入台账.csv 等台账。
echo.
echo  提示：请先关闭打开着本文件夹的资源管理器窗口，否则可能删不掉。
echo.
set "CONFIRM="
set /p CONFIRM="  确定要彻底卸载吗？输入 Y 回车继续，其余任意键取消："
if /i not "%CONFIRM%"=="Y" (
  echo.
  echo  已取消，未做任何改动。
  pause
  exit /b 0
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-autostart.ps1" -UninstallAll & exit
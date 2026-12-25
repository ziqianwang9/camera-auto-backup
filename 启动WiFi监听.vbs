' Camera auto backup - WiFi pull watcher hidden launcher
' Starts wifi-import.ps1 without showing a console window.
' Self-locating: works no matter where the tool folder is moved to.
Option Explicit
Dim fso, sh, dir, ps
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")

dir = fso.GetParentFolderName(WScript.ScriptFullName)
ps  = dir & "\wifi-import.ps1"

If Not fso.FileExists(ps) Then
    MsgBox "wifi-import.ps1 not found:" & vbCrLf & ps, 16, "Camera Auto Backup"
    WScript.Quit 1
End If

sh.CurrentDirectory = dir
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps & """", 0, False

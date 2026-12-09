' Starts switch.ps1 (next to this file) with no console window: the Scheduled Task runs
' wscript.exe on this file every minute.
Dim fso, home, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
home = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & home & "\switch.ps1"""
CreateObject("WScript.Shell").Run cmd, 0, True

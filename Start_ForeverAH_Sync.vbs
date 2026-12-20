' ForeverAH Sync - Windowless System Tray Launcher (Uses Signed Python)
' Double-click this file to launch ForeverAH Sync silently in the Windows System Tray
' with zero console window and full Windows Smart App Control compatibility.

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

baseDir   = fso.GetParentFolderName(WScript.ScriptFullName)
parentDir = fso.GetParentFolderName(baseDir)

pythonw = baseDir & "\.venv\Scripts\pythonw.exe"
If Not fso.FileExists(pythonw) Then
    pythonw = parentDir & "\.venv\Scripts\pythonw.exe"
End If

script  = baseDir & "\companion\sync_agent.py"
cfgFile = baseDir & "\foreverah_config.json"
stFile  = baseDir & "\foreverah_agent_state.json"

cmd = """" & pythonw & """ """ & script & """ --config """ & cfgFile & """ --state-file """ & stFile & """"
shell.CurrentDirectory = baseDir
shell.Run cmd, 0, False

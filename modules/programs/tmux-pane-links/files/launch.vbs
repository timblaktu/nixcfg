' Hidden launcher for Open-TmuxPane.ps1 (avoids the PowerShell console flash).
' Registered as: wscript.exe //B //Nologo "<dir>\launch.vbs" "%1"
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
logDir = dir & "\log"
If Not fso.FolderExists(logDir) Then fso.CreateFolder(logDir)
Set lf = fso.OpenTextFile(logDir & "\launch.log", 8, True)
args = ""
For i = 0 To WScript.Arguments.Count - 1 : args = args & "[" & WScript.Arguments(i) & "]" : Next
lf.WriteLine Now & " vbs argc=" & WScript.Arguments.Count & " " & args
lf.Close
If WScript.Arguments.Count <> 1 Then WScript.Quit 2
uri = WScript.Arguments(0)
' The handler validates strictly; here just refuse quotes so the command line cannot be broken.
If InStr(uri, """") > 0 Then WScript.Quit 2
' Absolute paths: Edge launches protocol handlers with a minimal PATH (no System32\WindowsPowerShell).
sysDir = CreateObject("WScript.Shell").ExpandEnvironmentStrings("%SystemRoot%") & "\System32"
cmd = """" & sysDir & "\WindowsPowerShell\v1.0\powershell.exe"" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File """ & dir & "\Open-TmuxPane.ps1"" """ & uri & """"
' Wait (True): Edge launches handlers in a job that kills children when this process exits.
rc = CreateObject("WScript.Shell").Run(cmd, 0, True)
Set lf = fso.OpenTextFile(logDir & "\launch.log", 8, True)
lf.WriteLine Now & " vbs ps1 rc=" & rc
lf.Close

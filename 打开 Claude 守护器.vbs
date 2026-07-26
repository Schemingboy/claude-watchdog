' 静默启动 Claude 守护器面板：无任何 CMD / powershell 控制台闪现或常驻。
' 双击 .cmd 会先弹一个 cmd 控制台；.vbs 用 WScript.Shell.Run(..,0,..) 起隐藏 powershell，
' 由它再起 WinForms GUI —— GUI 正常显示，宿主控制台全程不可见。
Dim shell, scriptDir, target
Set shell = CreateObject("WScript.Shell")
scriptDir = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
target = scriptDir & "ClaudeGuard.ps1"
' 第二参数 0 = 隐藏窗口；第三参数 False = 不等待返回。
shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & target & """", 0, False

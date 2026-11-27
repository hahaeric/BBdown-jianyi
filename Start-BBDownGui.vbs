Set sh = CreateObject("WScript.Shell")
sh.CurrentDirectory = "D:\BBDown\gui"
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""D:\BBDown\gui\Launch-BBDownGui.ps1"""
sh.Run cmd, 0, False

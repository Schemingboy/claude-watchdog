@echo off
rem 首选入口是「打开 Claude 守护器.vbs」（双击零控制台）。本 .cmd 作为兜底保留。
rem chcp 65001：本文件是 UTF-8，含中文文件名——GBK 代码页下 %~dp0 拼出的路径会乱码找不到 .vbs。
chcp 65001 >nul
rem 委托给 .vbs，由 WScript 起隐藏 powershell 再拉 GUI —— cmd 自身只一闪而过，不留常驻控制台。
start "" wscript.exe "%~dp0打开 Claude 守护器.vbs"
exit /b 0

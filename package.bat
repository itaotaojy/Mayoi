@echo off
rem Local package for Mayoi: go tool mygo build + collect dist + zip
rem Default platform: windows/amd64. Override with e.g. -Platform linux/amd64
rem For one-click commit + push + tag + GitHub Release, use -Publish
rem Usage: double-click this file; CLI options see package.ps1 (e.g. -SkipBuild -NoOpen -Publish)
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0package.ps1" %*
set EC=%ERRORLEVEL%
rem pause only when launched by double-click, not from an open terminal
if /i "%cmdcmdline:~0,6%"=="cmd /c" pause
exit /b %EC%

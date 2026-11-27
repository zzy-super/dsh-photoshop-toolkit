@echo off
REM Drive Photoshop through the DSH toolkit (no execution-policy hassle).
REM
REM   ps.cmd state
REM   ps.cmd new  width=1080 height=1080 name=card
REM   ps.cmd text contents=HELLO size=120 x=90 y=620 hex=FFFFFF
REM   ps.cmd preview path=C:\tmp\p.png maxSize=560
REM
REM Tokens are key=value pairs; numbers and true/false are converted automatically.
REM For values containing spaces use ps.ps1 -Params / -ArgsJson instead.
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ps.ps1" -ToolkitDir "%~dp0." -Set "%*"
endlocal

@echo off
if exist "%~dp0..\..\python\python.exe" (
  "%~dp0..\..\python\python.exe" -u "%~dp0mpv_web_bridge.py" %*
) else (
  python -u "%~dp0mpv_web_bridge.py" %*
)

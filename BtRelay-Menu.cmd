@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0BtRelay-Menu.ps1"
if errorlevel 1 pause

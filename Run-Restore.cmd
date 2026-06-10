@echo off
REM Double-click launcher for Barebones Backup restore wizard.
REM Run this from inside the backup folder on your new machine.
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0Restore-BarebonesBackup.ps1"

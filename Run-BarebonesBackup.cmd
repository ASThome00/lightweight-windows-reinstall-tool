@echo off
REM Double-click launcher for Barebones Backup (opens the GUI).
REM Uses Windows PowerShell (STA) so WinForms works without any setup.
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0BarebonesBackup.ps1"

@echo off
REM Double-click launcher for Windows Reinstall Prep (opens the GUI).
REM Uses Windows PowerShell (STA) so WinForms works without any setup.
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0Backup-ReinstallPrep.ps1"

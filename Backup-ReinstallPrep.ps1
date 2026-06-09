<#
.SYNOPSIS
    Windows Reinstall Prep - entry point. Launches the GUI by default, or the
    console flow with -Console. All logic lives in Backup-Engine.ps1; the GUI in
    Backup-UI.ps1.

.EXAMPLE
    .\Backup-ReinstallPrep.ps1                 # GUI
    .\Backup-ReinstallPrep.ps1 -Console        # text/console flow
    .\Backup-ReinstallPrep.ps1 -Console -DryRun -Destination E:\Backups
#>
[CmdletBinding()]
param(
    [switch]$Console,
    [switch]$DryRun,
    [string]$Destination,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $root 'config\manifest.json' }

# WinForms needs an STA thread; pwsh and some hosts default to MTA. Relaunch in STA.
if (-not $Console) {
    $apartment = [System.Threading.Thread]::CurrentThread.GetApartmentState()
    if ($apartment -ne 'STA') {
        $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not (Test-Path $psExe)) { $psExe = 'powershell.exe' }
        $fwd = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', $PSCommandPath)
        if ($ConfigPath)  { $fwd += @('-ConfigPath', $ConfigPath) }
        if ($Destination) { $fwd += @('-Destination', $Destination) }
        & $psExe @fwd
        return
    }
}

. (Join-Path $root 'Backup-Engine.ps1')
$manifest = Read-Manifest $ConfigPath

if ($Console) {
    Invoke-ConsoleBackup -Manifest $manifest -Destination $Destination -DryRun:$DryRun -ConfigPath $ConfigPath
} else {
    . (Join-Path $root 'Backup-UI.ps1')
    Show-BackupUI -Manifest $manifest -ConfigPath $ConfigPath
}

<#
.SYNOPSIS
    Restore-BarebonesBackup.ps1 - Restore wizard for Barebones Backup.
    Run this from INSIDE the backup folder on a fresh Windows install.
    Double-click Run-Restore.cmd, or: powershell -STA -File .\Restore-BarebonesBackup.ps1
#>

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$script:BackupRoot = $PSScriptRoot

# WinForms needs STA; relaunch if needed.
$apt = [System.Threading.Thread]::CurrentThread.GetApartmentState()
if ($apt -ne 'STA') {
    $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path $psExe)) { $psExe = 'powershell.exe' }
    & $psExe -NoProfile -ExecutionPolicy Bypass -STA -File $PSCommandPath
    return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------------------
# Theme (matches backup tool)
# ---------------------------------------------------------------------------
$T = @{
    Accent     = [Drawing.Color]::FromArgb(0, 120, 215)
    AccentDark = [Drawing.Color]::FromArgb(0, 99, 177)
    OnAccent   = [Drawing.Color]::White
    Panel      = [Drawing.Color]::White
    Text       = [Drawing.Color]::FromArgb(30, 30, 32)
    Muted      = [Drawing.Color]::FromArgb(110, 110, 122)
    Border     = [Drawing.Color]::FromArgb(214, 214, 220)
    Hover      = [Drawing.Color]::FromArgb(236, 236, 240)
    NavBg      = [Drawing.Color]::FromArgb(245, 245, 247)
    NavSel     = [Drawing.Color]::FromArgb(225, 235, 250)
    LogBg      = [Drawing.Color]::FromArgb(20, 20, 24)
    FontBase   = New-Object Drawing.Font('Segoe UI', 9)
    FontHeader = New-Object Drawing.Font('Segoe UI', 13, [Drawing.FontStyle]::Bold)
    FontSub    = New-Object Drawing.Font('Segoe UI', 9)
    FontMono   = New-Object Drawing.Font('Consolas', 9)
    FontBold   = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
}

function Set-Theme($ctrl) {
    foreach ($c in $ctrl.Controls) {
        if ($c -is [Windows.Forms.Button]) {
            $c.FlatStyle = 'Flat'; $c.Font = $T.FontBase; $c.Cursor = 'Hand'
            if ("$($c.Tag)" -eq 'primary') {
                $c.BackColor = $T.Accent; $c.ForeColor = $T.OnAccent
                $c.FlatAppearance.BorderSize = 0
                $c.FlatAppearance.MouseOverBackColor = $T.AccentDark
            } else {
                $c.BackColor = $T.Panel; $c.ForeColor = $T.Text
                $c.FlatAppearance.BorderColor = $T.Border
                $c.FlatAppearance.BorderSize = 1
                $c.FlatAppearance.MouseOverBackColor = $T.Hover
            }
        } elseif ($c -is [Windows.Forms.GroupBox]) {
            $c.ForeColor = $T.Muted
        }
        if ($c.Controls.Count -gt 0) { Set-Theme $c }
    }
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Format-Size([long]$bytes) {
    if ($bytes -lt 1KB) { return "$bytes B" }
    if ($bytes -lt 1MB) { return ('{0:N1} KB' -f ($bytes / 1KB)) }
    if ($bytes -lt 1GB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    return ('{0:N2} GB' -f ($bytes / 1GB))
}

function Get-Prop($obj, [string]$name, $default = $null) {
    if ($obj -and $obj.PSObject.Properties[$name]) { return $obj.$name }
    return $default
}

# Translate an old-machine absolute path to the current machine's equivalent.
function Get-RestorePath([string]$oldPath) {
    if (-not $oldPath) { return $oldPath }
    if ($oldPath -match '^[A-Za-z]:\\Users\\[^\\]+(.*)$') {
        $rest = $Matches[1]
        if ($rest -match '^\\AppData\\Roaming(.*)$') { return $env:APPDATA  + $Matches[1] }
        if ($rest -match '^\\AppData\\Local(.*)$')   { return $env:LOCALAPPDATA + $Matches[1] }
        return $env:USERPROFILE + $rest
    }
    return $oldPath
}

# Given a Dest path from _report.json (absolute path on the OLD machine),
# return the equivalent local path inside $script:BackupRoot.
function Get-LocalDest([string]$reportedDest) {
    $bn = Split-Path $script:BackupRoot -Leaf
    $escaped = [regex]::Escape($bn)
    if ($reportedDest -match "$escaped[\\/](.+)$") {
        return Join-Path $script:BackupRoot $Matches[1]
    }
    if ($reportedDest -match "$escaped$") {
        return $script:BackupRoot
    }
    return $reportedDest  # fallback (different machine, different user - best effort)
}

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]$id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# Append colored text to a RichTextBox
function Append-Log($rtb, [string]$text, [string]$level = 'info') {
    $c = switch ($level) {
        'ok'   { [Drawing.Color]::LimeGreen }
        'warn' { [Drawing.Color]::Goldenrod }
        'err'  { [Drawing.Color]::Tomato }
        'skip' { [Drawing.Color]::Gray }
        'head' { [Drawing.Color]::DeepSkyBlue }
        default { [Drawing.Color]::Gainsboro }
    }
    $rtb.SelectionStart = $rtb.TextLength
    $rtb.SelectionColor = $c
    $rtb.AppendText($text + "`r`n")
    $rtb.SelectionColor = [Drawing.Color]::Gainsboro
    $rtb.ScrollToCaret()
    [Windows.Forms.Application]::DoEvents()
}

# Standard dark log RichTextBox
function New-LogBox($loc, $sz) {
    $rtb = New-Object Windows.Forms.RichTextBox
    $rtb.Location = $loc; $rtb.Size = $sz
    $rtb.ReadOnly = $true; $rtb.BackColor = $T.LogBg; $rtb.ForeColor = [Drawing.Color]::Gainsboro
    $rtb.Font = $T.FontMono; $rtb.ScrollBars = 'Both'; $rtb.WordWrap = $false; $rtb.DetectUrls = $false
    return $rtb
}

# Simple label
function New-Label([string]$text, $loc, [string]$font = 'base') {
    $l = New-Object Windows.Forms.Label
    $l.Text = $text; $l.Location = $loc; $l.AutoSize = $true
    $l.Font = if ($font -eq 'bold') { $T.FontBold } elseif ($font -eq 'muted') { $T.FontSub } else { $T.FontBase }
    if ($font -eq 'muted') { $l.ForeColor = $T.Muted }
    return $l
}

# Primary-styled button
function New-PrimaryButton([string]$text, $loc, $sz) {
    $b = New-Object Windows.Forms.Button; $b.Text = $text; $b.Tag = 'primary'
    $b.Location = $loc; $b.Size = $sz
    return $b
}

# Standard button
function New-StdButton([string]$text, $loc, $sz) {
    $b = New-Object Windows.Forms.Button; $b.Text = $text
    $b.Location = $loc; $b.Size = $sz
    return $b
}

# ---------------------------------------------------------------------------
# Global state
# ---------------------------------------------------------------------------
$script:Report        = $null
$script:CurrentPhase  = 0
$script:PhaseStatus   = @(0..5 | ForEach-Object { 'pending' })  # pending|running|done|partial
$script:SessionLog    = New-Object System.Collections.Generic.List[string]

# ---------------------------------------------------------------------------
# Main UI
# ---------------------------------------------------------------------------
function Show-RestoreUI {

    # -- Load report early so we can show info on phase 1 --
    $reportPath = Join-Path $script:BackupRoot '_report.json'
    try {
        if (Test-Path -LiteralPath $reportPath) {
            $script:Report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
        }
    } catch { }

    # ---- Form ----
    $form = New-Object Windows.Forms.Form
    $form.Text = 'Barebones Backup - Restore Wizard'
    $form.Size = New-Object Drawing.Size(1060, 730)
    $form.MinimumSize = New-Object Drawing.Size(900, 640)
    $form.StartPosition = 'CenterScreen'
    $form.Font = $T.FontBase; $form.BackColor = $T.Panel

    # ---- Header ----
    $hdr = New-Object Windows.Forms.Panel
    $hdr.Dock = 'Top'; $hdr.Height = 62; $hdr.BackColor = $T.Panel
    $hTitle = New-Object Windows.Forms.Label
    $hTitle.Text = 'Barebones Backup - Restore Wizard'
    $hTitle.Font = $T.FontHeader; $hTitle.ForeColor = $T.Text
    $hTitle.Location = '16,10'; $hTitle.AutoSize = $true; $hdr.Controls.Add($hTitle)
    $hSub = New-Object Windows.Forms.Label
    $hSub.Text = 'Work through each phase to restore your data and apps on the new machine.'
    $hSub.Font = $T.FontSub; $hSub.ForeColor = $T.Muted
    $hSub.Location = '18,40'; $hSub.AutoSize = $true; $hdr.Controls.Add($hSub)
    $hRule = New-Object Windows.Forms.Panel
    $hRule.Dock = 'Bottom'; $hRule.Height = 2; $hRule.BackColor = $T.Accent; $hdr.Controls.Add($hRule)

    # ---- Body ----
    $body = New-Object Windows.Forms.Panel; $body.Dock = 'Fill'

    # Left nav
    $nav = New-Object Windows.Forms.Panel
    $nav.Dock = 'Left'; $nav.Width = 210; $nav.BackColor = $T.NavBg
    $navBorder = New-Object Windows.Forms.Panel
    $navBorder.Dock = 'Right'; $navBorder.Width = 1; $navBorder.BackColor = $T.Border
    $nav.Controls.Add($navBorder)

    # Right area: bottom bar + viewport
    $rightWrap = New-Object Windows.Forms.Panel; $rightWrap.Dock = 'Fill'; $rightWrap.BackColor = $T.Panel

    $bottomBar = New-Object Windows.Forms.Panel
    $bottomBar.Dock = 'Bottom'; $bottomBar.Height = 52; $bottomBar.BackColor = $T.Panel
    $bbTop = New-Object Windows.Forms.Panel; $bbTop.Dock = 'Top'; $bbTop.Height = 1; $bbTop.BackColor = $T.Border
    $bottomBar.Controls.Add($bbTop)
    $btnPrev = New-StdButton '< Back'  (New-Object Drawing.Point(20,10))  (New-Object Drawing.Size(100,32))
    $btnNext = New-PrimaryButton 'Next >' (New-Object Drawing.Point(20,10)) (New-Object Drawing.Size(130,32))
    $btnNext.Anchor = 'Top,Right'
    $btnPrev.Enabled = $false
    $bottomBar.Controls.Add($btnPrev); $bottomBar.Controls.Add($btnNext)

    $viewport = New-Object Windows.Forms.Panel; $viewport.Dock = 'Fill'; $viewport.BackColor = $T.Panel

    $rightWrap.Controls.Add($viewport)    # Fill first
    $rightWrap.Controls.Add($bottomBar)   # then Bottom

    $body.Controls.Add($rightWrap)   # Fill
    $body.Controls.Add($nav)         # Left (added after so it doesn't get eaten by Fill)

    $form.Controls.Add($body)
    $form.Controls.Add($hdr)   # Top added last

    # ---- Phase nav buttons ----
    $phaseNames = @('1. Overview','2. Apps','3. Files','4. Portables','5. Dev & System','6. Summary')
    $navBtns = @()
    for ($i = 0; $i -lt $phaseNames.Count; $i++) {
        $nb = New-Object Windows.Forms.Button
        $nb.Text = "  $($phaseNames[$i])"
        $nb.TextAlign = 'MiddleLeft'
        $nb.FlatStyle = 'Flat'; $nb.FlatAppearance.BorderSize = 0
        $nb.BackColor = $T.NavBg; $nb.ForeColor = $T.Text
        $nb.Font = $T.FontBase; $nb.Cursor = 'Hand'
        $nb.Size = New-Object Drawing.Size(209, 40)
        $nb.Location = New-Object Drawing.Point(0, (8 + $i * 42))
        $nb.FlatAppearance.MouseOverBackColor = $T.Hover
        $nb.Tag = $i
        $nav.Controls.Add($nb)
        $navBtns += $nb
    }

    # ---- Phase panels (absolute-positioned, same slot) ----
    $panels = @()
    for ($i = 0; $i -lt $phaseNames.Count; $i++) {
        $pp = New-Object Windows.Forms.Panel
        $pp.Visible = ($i -eq 0); $pp.BackColor = $T.Panel
        $viewport.Controls.Add($pp)
        $panels += $pp
    }

    # Resize all phase panels to fill viewport
    $resizePanels = {
        $w = $viewport.ClientSize.Width; $h = $viewport.ClientSize.Height
        foreach ($pp in $panels) { $pp.Size = New-Object Drawing.Size($w, $h); $pp.Location = '0,0' }
    }
    $viewport.Add_Resize($resizePanels)

    # ================================================================
    # PHASE 1 - Overview
    # ================================================================
    $p1 = $panels[0]
    $p1lbl = New-Label 'Backup information' '16,16' 'bold'; $p1.Controls.Add($p1lbl)

    $p1Info = New-Object Windows.Forms.RichTextBox
    $p1Info.Location = '16,44'; $p1Info.Size = New-Object Drawing.Size(600, 160)
    $p1Info.ReadOnly = $true; $p1Info.BackColor = $T.NavBg; $p1Info.BorderStyle = 'FixedSingle'
    $p1Info.Font = $T.FontBase; $p1Info.ForeColor = $T.Text; $p1Info.DetectUrls = $false
    $p1.Controls.Add($p1Info)

    $p1envLbl = New-Label 'Environment check' '16,220' 'bold'; $p1.Controls.Add($p1envLbl)
    $p1Env = New-Object Windows.Forms.RichTextBox
    $p1Env.Location = '16,248'; $p1Env.Size = New-Object Drawing.Size(600, 140)
    $p1Env.ReadOnly = $true; $p1Env.BackColor = $T.NavBg; $p1Env.BorderStyle = 'FixedSingle'
    $p1Env.Font = $T.FontBase; $p1Env.ForeColor = $T.Text; $p1Env.DetectUrls = $false
    $p1.Controls.Add($p1Env)

    # Populate phase 1
    if ($script:Report) {
        $r = $script:Report
        $startedAt = try { [datetime]::Parse($r.startedAt).ToString('yyyy-MM-dd HH:mm') } catch { $r.startedAt }
        $catCount  = try { @($r.results | Where-Object { $_.Status -eq 'Copied' } | Select-Object -ExpandProperty Category -Unique).Count } catch { '?' }
        $p1Info.Text = @"
Backup folder : $script:BackupRoot
Created       : $startedAt
Total size    : $($r.totalHuman)
Items copied  : $($r.itemsCopied)
Items missing : $($r.itemsMissing)   Errors: $($r.itemsErrored)
Categories    : $catCount
"@
    } else {
        $p1Info.ForeColor = [Drawing.Color]::Tomato
        $p1Info.Text = "WARNING: _report.json not found in this folder.`r`nMake sure you are running this script from inside the backup folder.`r`n`r`nExpected: $reportPath"
    }

    # Environment check
    $envLines = New-Object System.Collections.Generic.List[string]
    $wingetOk  = [bool](Get-Command winget  -ErrorAction SilentlyContinue)
    $chocoOk   = [bool](Get-Command choco   -ErrorAction SilentlyContinue)
    $gitOk     = [bool](Get-Command git     -ErrorAction SilentlyContinue)
    $isAdmin   = Test-Admin
    $psVer     = $PSVersionTable.PSVersion.ToString()
    $envLines.Add("PowerShell   : $psVer")
    $envLines.Add("Current user : $env:USERNAME  (machine: $env:COMPUTERNAME)")
    $envLines.Add("Admin rights : $(if($isAdmin){'YES'}else{'no - some steps (Wi-Fi import) may need elevation'})")
    $envLines.Add("winget       : $(if($wingetOk){'found'}else{'NOT FOUND - install from Microsoft Store (App Installer)'})")
    $envLines.Add("choco        : $(if($chocoOk){'found'}else{'not found (only needed if you had choco packages)'})")
    $envLines.Add("git          : $(if($gitOk){'found'}else{'not found'})")
    $p1Env.Text = $envLines -join "`r`n"

    $p1Tip = New-Label "Click through the phases on the left, or press Next -> to go in order." '16,410' 'muted'
    $p1.Controls.Add($p1Tip)

    # ================================================================
    # PHASE 2 - Apps (winget + choco)
    # ================================================================
    $p2 = $panels[1]

    # winget group
    $grpWinget = New-Object Windows.Forms.GroupBox
    $grpWinget.Text = 'winget packages'; $grpWinget.Location = '16,8'
    $grpWinget.Size = New-Object Drawing.Size(800, 240); $p2.Controls.Add($grpWinget)

    $wingetFile = Join-Path $script:BackupRoot 'AppInventory\winget-packages.json'
    $wingetExists = Test-Path -LiteralPath $wingetFile

    $p2wLbl = New-Label $(if ($wingetExists) { "Import file: $wingetFile" } else { 'winget-packages.json not found in AppInventory\' }) '12,22' 'base'
    $p2wLbl.ForeColor = if ($wingetExists) { $T.Text } else { [Drawing.Color]::Tomato }
    $grpWinget.Controls.Add($p2wLbl)

    $p2wNoWinget = New-Label "winget not found. Install 'App Installer' from the Microsoft Store, then reopen this script." '12,22' 'base'
    $p2wNoWinget.ForeColor = [Drawing.Color]::Tomato; $p2wNoWinget.Visible = (-not $wingetOk)
    $grpWinget.Controls.Add($p2wNoWinget)
    if (-not $wingetOk) { $p2wLbl.Location = '12,48' }

    $p2wLog = New-LogBox '12,52' (New-Object Drawing.Size(776, 130)); $grpWinget.Controls.Add($p2wLog)
    $btnRunWinget = New-PrimaryButton 'Run winget import' '12,192' (New-Object Drawing.Size(160,34))
    $btnRunWinget.Enabled = ($wingetOk -and $wingetExists)
    $grpWinget.Controls.Add($btnRunWinget)

    $btnRunWinget.Add_Click({
        $btnRunWinget.Enabled = $false
        Append-Log $p2wLog 'Running winget import...' 'head'
        try {
            $output = & winget import -i $wingetFile --accept-package-agreements --accept-source-agreements 2>&1
            foreach ($line in $output) { Append-Log $p2wLog ([string]$line) 'info' }
            if ($LASTEXITCODE -eq 0) {
                Append-Log $p2wLog 'winget import complete.' 'ok'
                $script:SessionLog.Add("winget import: done")
            } else {
                Append-Log $p2wLog "winget import finished with exit code $LASTEXITCODE - some packages may have been skipped (check the log above)." 'warn'
                $script:SessionLog.Add("winget import: finished with warnings (exit $LASTEXITCODE)")
            }
        } catch {
            Append-Log $p2wLog "Error: $($_.Exception.Message)" 'err'
            $script:SessionLog.Add("winget import: FAILED - $($_.Exception.Message)")
        }
        $btnRunWinget.Enabled = $true
    })

    # choco group
    $grpChoco = New-Object Windows.Forms.GroupBox
    $grpChoco.Text = 'Chocolatey packages'; $grpChoco.Location = '16,260'
    $grpChoco.Size = New-Object Drawing.Size(800, 220); $p2.Controls.Add($grpChoco)

    $chocoFile = Join-Path $script:BackupRoot 'AppInventory\choco-packages.txt'
    $chocoFileExists = Test-Path -LiteralPath $chocoFile

    $p2cLbl = New-Label $(if ($chocoFileExists) { "Package list: $chocoFile" } else { 'choco-packages.txt not found - choco may not have been installed at backup time.' }) '12,22' 'base'
    $p2cLbl.ForeColor = if ($chocoFileExists) { $T.Text } else { $T.Muted }
    $grpChoco.Controls.Add($p2cLbl)

    $p2cLog = New-LogBox '12,50' (New-Object Drawing.Size(776, 110)); $grpChoco.Controls.Add($p2cLog)
    $btnRunChoco = New-PrimaryButton 'Run choco install' '12,170' (New-Object Drawing.Size(160,34))
    $btnRunChoco.Enabled = ($chocoOk -and $chocoFileExists)

    $chocoInstallTip = New-Label "To install Chocolatey: Set-ExecutionPolicy Bypass -Scope Process; iex ((New-Object Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))" '184,180' 'muted'
    $chocoInstallTip.MaximumSize = New-Object Drawing.Size(590, 0)
    $chocoInstallTip.AutoSize = $true
    $grpChoco.Controls.Add($btnRunChoco); $grpChoco.Controls.Add($chocoInstallTip)

    $btnRunChoco.Add_Click({
        $btnRunChoco.Enabled = $false
        $packages = Get-Content -LiteralPath $chocoFile | Where-Object { $_ -match '\S' }
        Append-Log $p2cLog "Installing $($packages.Count) choco packages..." 'head'
        foreach ($pkg in $packages) {
            $name = ($pkg -split '\|')[0].Trim()
            Append-Log $p2cLog "  choco install $name" 'info'
            try {
                $out = & choco install $name -y 2>&1
                if ($LASTEXITCODE -in 0, 1641, 3010) {   # 1641/3010 = success, reboot involved
                    Append-Log $p2cLog "  -> ok" 'ok'
                    $script:SessionLog.Add("choco: installed $name")
                } else {
                    Append-Log $p2cLog "  -> failed (exit $LASTEXITCODE)" 'err'
                    $script:SessionLog.Add("choco: FAILED $name (exit $LASTEXITCODE)")
                }
            } catch {
                Append-Log $p2cLog "  -> failed: $($_.Exception.Message)" 'err'
                $script:SessionLog.Add("choco: FAILED $name")
            }
        }
        Append-Log $p2cLog 'Choco installs complete.' 'ok'
        $btnRunChoco.Enabled = $true
    })

    # ================================================================
    # PHASE 3 - File Restore
    # ================================================================
    $p3 = $panels[2]
    $p3lbl = New-Label 'Select categories to restore. Files are copied back to their original locations.' '16,12' 'base'
    $p3.Controls.Add($p3lbl)

    $lv3 = New-Object Windows.Forms.ListView
    $lv3.Location = '16,40'; $lv3.Size = New-Object Drawing.Size(800, 300)
    $lv3.View = 'Details'; $lv3.CheckBoxes = $true; $lv3.FullRowSelect = $true
    $lv3.GridLines = $true
    [void]$lv3.Columns.Add('Category', 130)
    [void]$lv3.Columns.Add('Backup subfolder', 220)
    [void]$lv3.Columns.Add('Restore to', 260)
    [void]$lv3.Columns.Add('Size', 90)
    $p3.Controls.Add($lv3)

    # Populate from report
    if ($script:Report) {
        $catGroups = $script:Report.results |
            Where-Object { $_.Status -eq 'Copied' -and $_.Category -notin @('Programs','AppInventory','RestoreScript','WiFi','Credentials') } |
            Group-Object -Property Category
        foreach ($grp in $catGroups) {
            $totalBytes = ($grp.Group | Measure-Object -Property Bytes -Sum).Sum
            # Use first result's Dest to derive the local backup folder
            $firstDest = $grp.Group[0].Dest
            $localDest = Get-LocalDest $firstDest
            # Walk up to get the category-level folder (Dest is the specific source subfolder)
            # The "into" top-level subfolder is the parent of firstDest relative to backup root
            $restorePath = Get-RestorePath ($grp.Group[0].Source)
            if ($grp.Group.Count -gt 1) { $restorePath += "  (+$($grp.Group.Count - 1) more)" }
            $li = New-Object Windows.Forms.ListViewItem($grp.Name)
            $li.Checked = $true
            [void]$li.SubItems.Add($localDest)
            [void]$li.SubItems.Add($restorePath)
            [void]$li.SubItems.Add((Format-Size $totalBytes))
            $li.Tag = $grp.Group   # array of result objects
            [void]$lv3.Items.Add($li)
        }
    } else {
        $noReport = New-Object Windows.Forms.ListViewItem('(no _report.json found)')
        [void]$lv3.Items.Add($noReport)
    }

    $p3Log = New-LogBox '16,352' (New-Object Drawing.Size(800, 130)); $p3.Controls.Add($p3Log)

    $btnRestoreFiles = New-PrimaryButton 'Restore checked' '16,494' (New-Object Drawing.Size(150,34))
    $p3.Controls.Add($btnRestoreFiles)

    $btnRestoreFiles.Add_Click({
        $btnRestoreFiles.Enabled = $false
        $checked = @($lv3.Items | Where-Object { $_.Checked })
        if ($checked.Count -eq 0) { Append-Log $p3Log 'Nothing checked.' 'skip'; $btnRestoreFiles.Enabled = $true; return }
        foreach ($li in $checked) {
            $results = $li.Tag
            if (-not $results) { continue }
            foreach ($res in $results) {
                $localSrc  = Get-LocalDest $res.Dest
                $restoreTo = Get-RestorePath $res.Source
                # Single-FILE sources were copied INTO their Dest folder, so the actual
                # payload is <Dest>\<leaf>. Use the report's Kind when present, else detect.
                $kind = [string](Get-Prop $res 'Kind' '')
                $leaf = Split-Path $res.Source -Leaf
                $isDirItem = $true
                if ($kind -eq 'File' -or
                    ($kind -eq '' -and (Test-Path -LiteralPath (Join-Path $localSrc $leaf) -PathType Leaf))) {
                    $localSrc = Join-Path $localSrc $leaf
                    $isDirItem = $false
                }
                if (-not (Test-Path -LiteralPath $localSrc)) {
                    Append-Log $p3Log "SKIP (not found): $localSrc" 'skip'
                    $script:SessionLog.Add("Files: skipped $localSrc (not found)")
                    continue
                }
                # Conflict check
                $conflict = $false
                if (Test-Path -LiteralPath $restoreTo) {
                    $ans = [Windows.Forms.MessageBox]::Show(
                        "Destination already exists:`n$restoreTo`n`nOverwrite?",
                        'Conflict', 'YesNo', 'Question')
                    if ($ans -ne 'Yes') {
                        Append-Log $p3Log "Skipped (conflict): $restoreTo" 'skip'
                        $script:SessionLog.Add("Files: skipped (conflict) $restoreTo")
                        $conflict = $true
                    }
                }
                if (-not $conflict) {
                    try {
                        $parentDir = Split-Path $restoreTo -Parent
                        if (-not (Test-Path -LiteralPath $parentDir)) {
                            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
                        }
                        if ($isDirItem) {
                            $roboArgs = @($localSrc, $restoreTo, '/E', '/R:1', '/W:1', '/NP', '/NFL', '/NDL', '/NJH')
                            & robocopy @roboArgs | Out-Null
                            if ($LASTEXITCODE -lt 8) {
                                Append-Log $p3Log "Restored: $restoreTo" 'ok'
                                $script:SessionLog.Add("Files: restored $restoreTo")
                            } else {
                                Append-Log $p3Log "Robocopy error ($LASTEXITCODE): $restoreTo" 'err'
                            }
                        } else {
                            Copy-Item -LiteralPath $localSrc -Destination $restoreTo -Force
                            Append-Log $p3Log "Restored: $restoreTo" 'ok'
                            $script:SessionLog.Add("Files: restored $restoreTo")
                        }
                    } catch {
                        Append-Log $p3Log "Error: $($_.Exception.Message)" 'err'
                        $script:SessionLog.Add("Files: FAILED $restoreTo - $($_.Exception.Message)")
                    }
                }
            }
        }
        Append-Log $p3Log 'File restore pass complete.' 'ok'
        $btnRestoreFiles.Enabled = $true
    })

    # ================================================================
    # PHASE 4 - Portables
    # ================================================================
    $p4 = $panels[3]
    $p4lbl = New-Label 'Programs recorded at backup time (portables listed first - they always need a manual reinstall). Mark each as handled.' '16,12' 'base'
    $p4.Controls.Add($p4lbl)

    $lv4 = New-Object Windows.Forms.ListView
    $lv4.Location = '16,40'; $lv4.Size = New-Object Drawing.Size(800, 380)
    $lv4.View = 'Details'; $lv4.CheckBoxes = $true; $lv4.FullRowSelect = $true; $lv4.GridLines = $true
    [void]$lv4.Columns.Add('Name', 240)
    [void]$lv4.Columns.Add('Category', 100)
    [void]$lv4.Columns.Add('Original path', 400)
    $p4.Controls.Add($lv4)

    $p4tip = New-Label 'Check an item to mark it as handled. Unchecked items are added to the final checklist.' '16,432' 'muted'
    $p4.Controls.Add($p4tip)

    # Load portables from installed-programs.json
    $programsFile = Join-Path $script:BackupRoot 'AppInventory\installed-programs.json'
    if (Test-Path -LiteralPath $programsFile) {
        try {
            # Show everything recorded at backup time (winget covers its own packages,
            # but the recorded list is the authoritative "what I had" reference).
            # Portables (Publisher = 'Portable') sort first since they always need manual work.
            $allProgs = @(Get-Content -LiteralPath $programsFile -Raw | ConvertFrom-Json)
            $portables = @($allProgs | Sort-Object @{ e = { if ([string](Get-Prop $_ 'Publisher' '') -eq 'Portable') { 0 } else { 1 } } }, Name)
            foreach ($prog in $portables) {
                $li = New-Object Windows.Forms.ListViewItem([string]$prog.Name)
                $li.Checked = $false
                [void]$li.SubItems.Add([string]$prog.Category)
                [void]$li.SubItems.Add([string](Get-Prop $prog 'Path' ''))
                $li.Tag = $prog
                [void]$lv4.Items.Add($li)
            }
        } catch {
            $errItem = New-Object Windows.Forms.ListViewItem("Error reading installed-programs.json: $($_.Exception.Message)")
            [void]$lv4.Items.Add($errItem)
        }
    } else {
        $miss = New-Object Windows.Forms.ListViewItem('installed-programs.json not found in AppInventory\')
        [void]$lv4.Items.Add($miss)
    }

    # ================================================================
    # PHASE 5 - Dev & System
    # ================================================================
    $p5 = $panels[4]

    # -- Wi-Fi --
    $grpWifi = New-Object Windows.Forms.GroupBox
    $grpWifi.Text = 'Wi-Fi profiles'; $grpWifi.Location = '16,8'
    $grpWifi.Size = New-Object Drawing.Size(800, 150); $p5.Controls.Add($grpWifi)

    $wifiDir = Join-Path $script:BackupRoot 'Credentials\WiFiProfiles'
    $wifiXmls = @()
    if (Test-Path -LiteralPath $wifiDir) {
        $wifiXmls = @(Get-ChildItem -LiteralPath $wifiDir -Filter '*.xml' -File -ErrorAction SilentlyContinue)
    }
    $wifiStatusLbl = New-Label $(if ($wifiXmls.Count -gt 0) { "$($wifiXmls.Count) profile(s) found in Credentials\WiFiProfiles\" } else { 'No Wi-Fi profile XMLs found (Credentials\WiFiProfiles\ is missing or empty).' }) '12,22' 'base'
    $wifiStatusLbl.ForeColor = if ($wifiXmls.Count -gt 0) { $T.Text } else { $T.Muted }
    $grpWifi.Controls.Add($wifiStatusLbl)

    $wifiLog = New-LogBox '12,50' (New-Object Drawing.Size(624, 60)); $grpWifi.Controls.Add($wifiLog)
    $btnWifi = New-PrimaryButton 'Import all profiles' '644,62' (New-Object Drawing.Size(144,34))
    $btnWifi.Enabled = ($wifiXmls.Count -gt 0)
    $grpWifi.Controls.Add($btnWifi)

    $btnWifi.Add_Click({
        $btnWifi.Enabled = $false
        if (-not $isAdmin) {
            Append-Log $wifiLog 'WARNING: not running as admin. Import may fail for some profiles.' 'warn'
        }
        foreach ($xml in $wifiXmls) {
            try {
                $out = & netsh wlan add profile filename="$($xml.FullName)" user=all 2>&1
                if ($LASTEXITCODE -eq 0) {
                    Append-Log $wifiLog "OK: $($xml.BaseName)" 'ok'
                    $script:SessionLog.Add("Wi-Fi: imported $($xml.BaseName)")
                } else {
                    Append-Log $wifiLog "Failed: $($xml.BaseName) - $(($out | Out-String).Trim())" 'err'
                    $script:SessionLog.Add("Wi-Fi: FAILED $($xml.BaseName)")
                }
            } catch {
                Append-Log $wifiLog "Failed: $($xml.BaseName) - $($_.Exception.Message)" 'err'
                $script:SessionLog.Add("Wi-Fi: FAILED $($xml.BaseName)")
            }
        }
        $btnWifi.Enabled = $true
    })

    # -- Credentials --
    $grpCred = New-Object Windows.Forms.GroupBox
    $grpCred.Text = 'Credential Manager'; $grpCred.Location = '16,168'
    $grpCred.Size = New-Object Drawing.Size(800, 120); $p5.Controls.Add($grpCred)

    $credFile = Join-Path $script:BackupRoot 'Credentials\CredentialManager-targets.txt'
    $credLbl = New-Label "Passwords are not recoverable from a backup (DPAPI-encrypted). Re-enter them manually." '12,22' 'base'
    $grpCred.Controls.Add($credLbl)
    if (Test-Path -LiteralPath $credFile) {
        $credLbl2 = New-Label "Target list saved at: $credFile  - open it to see what needs re-entering." '12,48' 'muted'
        $credLbl2.MaximumSize = New-Object Drawing.Size(760,0); $credLbl2.AutoSize = $true
        $grpCred.Controls.Add($credLbl2)
        $btnOpenCred = New-StdButton 'Open file' '12,78' (New-Object Drawing.Size(100,30))
        $btnOpenCred.Add_Click({ Start-Process notepad.exe $credFile })
        $grpCred.Controls.Add($btnOpenCred)
    } else {
        $credLbl2 = New-Label 'Credentials\CredentialManager-targets.txt not found.' '12,48' 'muted'
        $grpCred.Controls.Add($credLbl2)
    }

    # -- SSH / Dev Config --
    $grpSsh = New-Object Windows.Forms.GroupBox
    $grpSsh.Text = 'SSH keys and dev config'; $grpSsh.Location = '16,298'
    $grpSsh.Size = New-Object Drawing.Size(800, 120); $p5.Controls.Add($grpSsh)

    $devConfigDir = Join-Path $script:BackupRoot 'DevConfig'
    $devConfigExists = Test-Path -LiteralPath $devConfigDir
    $sshLbl = New-Label $(if ($devConfigExists) { "DevConfig\ found. Click to copy SSH keys and dev config back to their original locations." } else { 'DevConfig\ not found in backup. Dev config was not captured (or category was disabled).' }) '12,22' 'base'
    $sshLbl.MaximumSize = New-Object Drawing.Size(760,0); $sshLbl.AutoSize = $true
    $grpSsh.Controls.Add($sshLbl)

    $sshLog = New-LogBox '12,52' (New-Object Drawing.Size(624, 40)); $grpSsh.Controls.Add($sshLog)
    $btnSsh = New-PrimaryButton 'Restore dev config' '644,56' (New-Object Drawing.Size(144,34))
    $btnSsh.Enabled = $devConfigExists; $grpSsh.Controls.Add($btnSsh)

    $btnSsh.Add_Click({
        $btnSsh.Enabled = $false
        # Restore SSH
        $sshSrc  = Join-Path $devConfigDir 'ssh'
        $sshDest = Join-Path $env:USERPROFILE '.ssh'
        if (Test-Path -LiteralPath $sshSrc) {
            try {
                $roboArgs = @($sshSrc, $sshDest, '/E', '/R:1', '/W:1', '/NP', '/NFL', '/NDL', '/NJH')
                & robocopy @roboArgs | Out-Null
                Append-Log $sshLog "SSH keys restored to $sshDest" 'ok'
                $script:SessionLog.Add("SSH: restored to $sshDest")
            } catch { Append-Log $sshLog "SSH restore failed: $($_.Exception.Message)" 'err' }
        }
        # Restore .gitconfig
        $gitSrc  = Join-Path $devConfigDir '.gitconfig'
        $gitDest = Join-Path $env:USERPROFILE '.gitconfig'
        if (Test-Path -LiteralPath $gitSrc) {
            try { Copy-Item -LiteralPath $gitSrc -Destination $gitDest -Force; Append-Log $sshLog ".gitconfig restored." 'ok' }
            catch { Append-Log $sshLog ".gitconfig restore failed: $($_.Exception.Message)" 'err' }
        }
        # Restore other dotfiles / VS Code settings
        foreach ($item in (Get-ChildItem -LiteralPath $devConfigDir -Force -ErrorAction SilentlyContinue)) {
            if ($item.Name -in @('ssh','.gitconfig')) { continue }  # already handled
            $destPath = Join-Path $env:USERPROFILE $item.Name
            if ($item.Name -eq 'vscode') {
                $destPath = Join-Path $env:APPDATA 'Code\User'
            }
            try {
                if ($item.PSIsContainer) {
                    $roboArgs = @($item.FullName, $destPath, '/E', '/R:1', '/W:1', '/NP', '/NFL', '/NDL', '/NJH')
                    & robocopy @roboArgs | Out-Null
                } else {
                    Copy-Item -LiteralPath $item.FullName -Destination $destPath -Force
                }
                Append-Log $sshLog "Restored: $($item.Name)" 'ok'
            } catch { Append-Log $sshLog "Failed: $($item.Name) - $($_.Exception.Message)" 'warn' }
        }
        Append-Log $sshLog "Done. Remember to fix SSH key permissions (remove inherited, restrict to your user)." 'warn'
        $script:SessionLog.Add("DevConfig: restore complete")
        $btnSsh.Enabled = $true
    })

    # ================================================================
    # PHASE 6 - Summary
    # ================================================================
    $p6 = $panels[5]
    $p6lbl = New-Label 'Restore complete. Review what was done and save the checklist.' '16,12' 'bold'
    $p6.Controls.Add($p6lbl)

    $p6Log = New-LogBox '16,44' (New-Object Drawing.Size(800, 300)); $p6.Controls.Add($p6Log)

    $btnSaveChecklist = New-PrimaryButton 'Save RESTORE-CHECKLIST.md' '16,360' (New-Object Drawing.Size(220,34))
    $p6.Controls.Add($btnSaveChecklist)

    $p6Status = New-Label '' '252,370' 'muted'; $p6.Controls.Add($p6Status)

    $btnSaveChecklist.Add_Click({
        $clPath = Join-Path $script:BackupRoot 'RESTORE-CHECKLIST.md'
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine("# Restore checklist")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm')")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("## Session log")
        foreach ($e in $script:SessionLog) { [void]$sb.AppendLine("- $e") }
        [void]$sb.AppendLine("")
        $unchecked = @($lv4.Items | Where-Object { -not $_.Checked })
        if ($unchecked.Count -gt 0) {
            [void]$sb.AppendLine("## Portables to reinstall manually")
            foreach ($li in $unchecked) {
                $prog = $li.Tag
                $path = if ($prog) { [string](Get-Prop $prog 'Path' '') } else { '' }
                [void]$sb.AppendLine("- [ ] $($li.Text)$(if($path){" - was at: $path"})")
            }
            [void]$sb.AppendLine("")
        }
        [void]$sb.AppendLine("## Standard reminders")
        @(
            "Sign back into your browser and re-sync bookmarks/extensions.",
            "Re-authenticate your password manager (Bitwarden/1Password/etc.).",
            "Fix SSH key permissions: icacls `"%USERPROFILE%\.ssh`" /inheritance:r then grant only your user.",
            "Re-enter software license keys.",
            "Reconnect cloud drives (OneDrive/Dropbox/Google Drive) and let them sync.",
            "Re-enter Credential Manager passwords (see Credentials\CredentialManager-targets.txt)."
        ) | ForEach-Object { [void]$sb.AppendLine("- [ ] $_") }
        try {
            $sb.ToString() | Out-File -FilePath $clPath -Encoding utf8
            $p6Status.Text = "Saved to: $clPath"
            $script:SessionLog.Add("Checklist written: $clPath")
        } catch {
            $p6Status.Text = "Save failed: $($_.Exception.Message)"
        }
    })

    # ================================================================
    # Initialize and show
    # ================================================================

    # Redefine gotoPhase now that all panels exist, adding summary refresh on phase 5.
    $refreshSummary = {
        $p6Log.Clear()
        Append-Log $p6Log "Session restore log:" 'head'
        if ($script:SessionLog.Count -eq 0) {
            Append-Log $p6Log '  (no actions were run yet)' 'skip'
        } else {
            foreach ($entry in $script:SessionLog) { Append-Log $p6Log "  $entry" 'info' }
        }
        $uncheckedPortables = @($lv4.Items | Where-Object { -not $_.Checked })
        if ($uncheckedPortables.Count -gt 0) {
            Append-Log $p6Log '' 'info'
            Append-Log $p6Log "Portables still to reinstall ($($uncheckedPortables.Count)):" 'warn'
            foreach ($li in $uncheckedPortables) { Append-Log $p6Log "  - $($li.Text)" 'info' }
        }
    }

    $gotoPhase = {
        param($idx)
        $script:CurrentPhase = $idx
        for ($j = 0; $j -lt $panels.Count; $j++) {
            $panels[$j].Visible = ($j -eq $idx)
            $navBtns[$j].BackColor = if ($j -eq $idx) { $T.NavSel } else { $T.NavBg }
            $navBtns[$j].Font     = if ($j -eq $idx) { $T.FontBold } else { $T.FontBase }
        }
        $btnPrev.Enabled = ($idx -gt 0)
        $btnNext.Text = if ($idx -eq ($panels.Count - 1)) { 'Done' } else { 'Next >' }
        if ($idx -eq 5) { & $refreshSummary }
    }
    # Re-wire nav buttons to use updated gotoPhase
    foreach ($nb in $navBtns) {
        $nb.Add_Click({ & $gotoPhase ([int]$this.Tag) })
    }
    $btnPrev.Add_Click({ & $gotoPhase ($script:CurrentPhase - 1) })
    $btnNext.Add_Click({
        if ($script:CurrentPhase -eq ($panels.Count - 1)) { $form.Close() }
        else { & $gotoPhase ($script:CurrentPhase + 1) }
    })

    Set-Theme $form
    & $gotoPhase 0
    & $resizePanels   # set initial panel sizes
    [void]$form.ShowDialog()

    # Write session log on close
    if ($script:SessionLog.Count -gt 0) {
        try {
            $logPath = Join-Path $script:BackupRoot '_restore-log.txt'
            $script:SessionLog | Out-File -FilePath $logPath -Encoding utf8
        } catch { }
    }
}

Show-RestoreUI

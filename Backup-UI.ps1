<#
    Backup-UI.ps1 - rudimentary WinForms front-end for Windows Reinstall Prep.
    Dot-sourced after Backup-Engine.ps1. Exposes Show-BackupUI.

    Every path is editable here and saved back to the manifest:
      - backup destination
      - each category's source paths (Add/Edit/Remove + Browse)
      - interactive "pick from" roots
      - exclude folder/file lists
      - which special tasks to run
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------------------
# Shared theme + helpers - gives every window the program-picker look
# ---------------------------------------------------------------------------
$script:Theme = @{
    Accent     = [System.Drawing.Color]::FromArgb(0, 120, 215)
    AccentDark = [System.Drawing.Color]::FromArgb(0, 99, 177)
    OnAccent   = [System.Drawing.Color]::White
    Panel      = [System.Drawing.Color]::White
    Text       = [System.Drawing.Color]::FromArgb(30, 30, 32)
    Muted      = [System.Drawing.Color]::FromArgb(110, 110, 122)
    Border     = [System.Drawing.Color]::FromArgb(214, 214, 220)
    Hover      = [System.Drawing.Color]::FromArgb(236, 236, 240)
    FontBase   = New-Object System.Drawing.Font('Segoe UI', 9)
    FontHeader = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    FontSub    = New-Object System.Drawing.Font('Segoe UI', 9)
}

# Real Explorer-style icons for any path (folders + file types) via SHGetFileInfo.
if (-not ('Shell32Icons' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public class Shell32Icons {
    [StructLayout(LayoutKind.Sequential)]
    public struct SHFILEINFO {
        public IntPtr hIcon; public int iIcon; public uint dwAttributes;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szDisplayName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)]  public string szTypeName;
    }
    [DllImport("shell32.dll", CharSet = CharSet.Auto)]
    public static extern IntPtr SHGetFileInfo(string pszPath, uint dwFileAttributes, ref SHFILEINFO psfi, uint cbFileInfo, uint uFlags);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
'@
}

function Get-ShellIcon([string]$path) {
    try {
        if ([string]::IsNullOrWhiteSpace($path)) { return $null }
        $info = New-Object Shell32Icons+SHFILEINFO
        $SHGFI_ICON = 0x100; $SHGFI_LARGEICON = 0x0
        [void][Shell32Icons]::SHGetFileInfo($path, 0, [ref]$info, [Runtime.InteropServices.Marshal]::SizeOf($info), [uint32]($SHGFI_ICON -bor $SHGFI_LARGEICON))
        if ($info.hIcon -ne [IntPtr]::Zero) {
            $clone = ([System.Drawing.Icon]::FromHandle($info.hIcon)).Clone()
            [void][Shell32Icons]::DestroyIcon($info.hIcon)
            return ([System.Drawing.Icon]$clone)
        }
    } catch { }
    return $null
}

# Recursively apply the flat theme to buttons + group boxes. Buttons tagged
# 'primary' get the accent fill; the rest get a subtle outlined look.
function Set-Theme($ctrl) {
    foreach ($c in $ctrl.Controls) {
        if ($c -is [System.Windows.Forms.Button]) {
            $c.FlatStyle = 'Flat'; $c.Font = $script:Theme.FontBase; $c.Cursor = 'Hand'
            if ("$($c.Tag)" -eq 'primary') {
                $c.BackColor = $script:Theme.Accent; $c.ForeColor = $script:Theme.OnAccent
                $c.FlatAppearance.BorderSize = 0
                $c.FlatAppearance.MouseOverBackColor = $script:Theme.AccentDark
            } else {
                $c.BackColor = $script:Theme.Panel; $c.ForeColor = $script:Theme.Text
                $c.FlatAppearance.BorderColor = $script:Theme.Border
                $c.FlatAppearance.BorderSize = 1
                $c.FlatAppearance.MouseOverBackColor = $script:Theme.Hover
            }
        } elseif ($c -is [System.Windows.Forms.GroupBox]) {
            $c.ForeColor = $script:Theme.Muted
        }
        if ($c.Controls.Count -gt 0) { Set-Theme $c }
    }
}

# A docked header band: bold title, muted subtitle, accent underline.
function New-HeaderPanel([string]$title, [string]$subtitle) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Dock = 'Top'; $p.Height = 62; $p.BackColor = $script:Theme.Panel
    $t = New-Object System.Windows.Forms.Label
    $t.Text = $title; $t.Font = $script:Theme.FontHeader; $t.ForeColor = $script:Theme.Text
    $t.Location = '16,10'; $t.AutoSize = $true; $p.Controls.Add($t)
    $s = New-Object System.Windows.Forms.Label
    $s.Text = $subtitle; $s.Font = $script:Theme.FontSub; $s.ForeColor = $script:Theme.Muted
    $s.Location = '18,40'; $s.AutoSize = $true; $p.Controls.Add($s)
    $rule = New-Object System.Windows.Forms.Panel
    $rule.Dock = 'Bottom'; $rule.Height = 2; $rule.BackColor = $script:Theme.Accent
    $p.Controls.Add($rule)
    return $p
}

function Set-Prop($obj, [string]$name, $value) {
    if ($obj.PSObject.Properties[$name]) { $obj.$name = $value }
    else { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
}

# --- Modal: edit one source (path + destination subfolder) -----------------
function Show-SourceDialog([string]$Path, [string]$Into, [string]$Title) {
    $f = New-Object Windows.Forms.Form
    $f.Text = $Title; $f.Size = New-Object Drawing.Size(560, 200)
    $f.StartPosition = 'CenterParent'; $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.BackColor = $script:Theme.Panel; $f.Font = $script:Theme.FontBase

    $lp = New-Object Windows.Forms.Label; $lp.Text = 'Path (file or folder):'
    $lp.Location = '12,15'; $lp.AutoSize = $true; $f.Controls.Add($lp)
    $tp = New-Object Windows.Forms.TextBox; $tp.Text = $Path
    $tp.Location = '12,38'; $tp.Size = New-Object Drawing.Size(410, 23); $f.Controls.Add($tp)
    $bFolder = New-Object Windows.Forms.Button; $bFolder.Text = 'Folder...'
    $bFolder.Location = '430,37'; $bFolder.Size = New-Object Drawing.Size(100, 25); $f.Controls.Add($bFolder)
    $bFile = New-Object Windows.Forms.Button; $bFile.Text = 'File...'
    $bFile.Location = '430,66'; $bFile.Size = New-Object Drawing.Size(100, 25); $f.Controls.Add($bFile)

    $li = New-Object Windows.Forms.Label; $li.Text = 'Into subfolder (inside backup):'
    $li.Location = '12,70'; $li.AutoSize = $true; $f.Controls.Add($li)
    $ti = New-Object Windows.Forms.TextBox; $ti.Text = $Into
    $ti.Location = '12,93'; $ti.Size = New-Object Drawing.Size(410, 23); $f.Controls.Add($ti)

    $ok = New-Object Windows.Forms.Button; $ok.Text = 'OK'; $ok.Tag = 'primary'; $ok.Location = '330,130'
    $ok.Size = New-Object Drawing.Size(90, 28); $ok.DialogResult = 'OK'; $f.Controls.Add($ok)
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Cancel'; $cancel.Location = '430,130'
    $cancel.Size = New-Object Drawing.Size(100, 28); $cancel.DialogResult = 'Cancel'; $f.Controls.Add($cancel)
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    $bFolder.Add_Click({
        $d = New-Object Windows.Forms.FolderBrowserDialog
        if ($d.ShowDialog() -eq 'OK') {
            $tp.Text = $d.SelectedPath
            if ([string]::IsNullOrWhiteSpace($ti.Text)) { $ti.Text = Split-Path $d.SelectedPath -Leaf }
        }
    })
    $bFile.Add_Click({
        $d = New-Object Windows.Forms.OpenFileDialog
        if ($d.ShowDialog() -eq 'OK') { $tp.Text = $d.FileName }
    })

    Set-Theme $f
    if ($f.ShowDialog() -eq 'OK' -and -not [string]::IsNullOrWhiteSpace($tp.Text)) {
        return @{ path = $tp.Text.Trim(); into = $ti.Text.Trim() }
    }
    return $null
}

# --- Modal: pick which items to keep (Documents / Downloads) ----------------
# Same style as the program picker: ListView with real icons, Folders/Files
# groups, a filter box, and check/uncheck-shown buttons.
function Show-ItemPickerDialog($Items, [string]$Title) {
    if (-not $Items -or $Items.Count -eq 0) { return @() }
    $f = New-Object Windows.Forms.Form
    $f.Text = $Title; $f.Size = New-Object Drawing.Size(660, 560); $f.StartPosition = 'CenterParent'
    $f.MinimumSize = New-Object Drawing.Size(480, 380); $f.BackColor = $script:Theme.Panel; $f.Font = $script:Theme.FontBase

    $lbl = New-Object Windows.Forms.Label
    $lbl.Text = "Check the items to KEEP.  Found $($Items.Count)."
    $lbl.Location = '12,12'; $lbl.AutoSize = $true; $f.Controls.Add($lbl)
    $lblF = New-Object Windows.Forms.Label; $lblF.Text = 'Filter:'; $lblF.Location = '12,40'; $lblF.AutoSize = $true; $f.Controls.Add($lblF)
    $txtFilter = New-Object Windows.Forms.TextBox; $txtFilter.Location = '58,37'; $txtFilter.Size = New-Object Drawing.Size(320, 23); $f.Controls.Add($txtFilter)

    $img = New-Object Windows.Forms.ImageList; $img.ImageSize = New-Object Drawing.Size(32, 32); $img.ColorDepth = 'Depth32Bit'
    $img.Images.Add('__file', [System.Drawing.SystemIcons]::Application)

    $lv = New-Object Windows.Forms.ListView
    $lv.Location = '12,68'; $lv.Size = New-Object Drawing.Size(632, 400); $lv.Anchor = 'Top,Bottom,Left,Right'
    $lv.View = 'Details'; $lv.CheckBoxes = $true; $lv.FullRowSelect = $true; $lv.GridLines = $true; $lv.SmallImageList = $img
    [void]$lv.Columns.Add('Name', 410); [void]$lv.Columns.Add('Size', 120); $f.Controls.Add($lv)

    $grpFolders = New-Object Windows.Forms.ListViewGroup('Folders')
    $grpFiles   = New-Object Windows.Forms.ListViewGroup('Files')
    [void]$lv.Groups.Add($grpFolders); [void]$lv.Groups.Add($grpFiles); $lv.ShowGroups = $true

    $f.Cursor = 'WaitCursor'
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $ic = Get-ShellIcon $Items[$i].FullName
        if ($ic) { try { $img.Images.Add([string]$i, $ic) } catch { } }
    }
    $f.Cursor = 'Default'

    $state = @{}   # FullName -> checked bool (default off; survives filtering)
    $populate = {
        param($filter)
        $lv.BeginUpdate(); $lv.Items.Clear()
        for ($i = 0; $i -lt $Items.Count; $i++) {
            $it0 = $Items[$i]
            if ($filter -and ($it0.Name -notmatch [regex]::Escape($filter))) { continue }
            $li = New-Object Windows.Forms.ListViewItem($it0.Name)
            $li.ImageKey = if ($img.Images.ContainsKey([string]$i)) { [string]$i } else { '__file' }
            $li.Group = if ($it0.IsDir) { $grpFolders } else { $grpFiles }
            [void]$li.SubItems.Add([string]$it0.SizeText)
            $li.Tag = $i
            if ($state.ContainsKey($it0.FullName) -and $state[$it0.FullName]) { $li.Checked = $true }
            [void]$lv.Items.Add($li)
        }
        $lv.EndUpdate()
    }
    $lv.Add_ItemCheck({ param($s, $e)
        $idx = $lv.Items[$e.Index].Tag
        $state[$Items[$idx].FullName] = ($e.NewValue -eq 'Checked')
    })
    $txtFilter.Add_TextChanged({ & $populate $txtFilter.Text.Trim() })

    $bAll = New-Object Windows.Forms.Button; $bAll.Text = 'Check shown'; $bAll.Location = '12,478'
    $bAll.Size = New-Object Drawing.Size(110, 30); $bAll.Anchor = 'Bottom,Left'; $f.Controls.Add($bAll)
    $bNone = New-Object Windows.Forms.Button; $bNone.Text = 'Uncheck shown'; $bNone.Location = '128,478'
    $bNone.Size = New-Object Drawing.Size(120, 30); $bNone.Anchor = 'Bottom,Left'; $f.Controls.Add($bNone)
    $ok = New-Object Windows.Forms.Button; $ok.Text = 'OK'; $ok.Tag = 'primary'; $ok.Location = '438,478'
    $ok.Size = New-Object Drawing.Size(95, 30); $ok.DialogResult = 'OK'; $ok.Anchor = 'Bottom,Right'; $f.Controls.Add($ok)
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Skip'; $cancel.Location = '541,478'
    $cancel.Size = New-Object Drawing.Size(100, 30); $cancel.DialogResult = 'Cancel'; $cancel.Anchor = 'Bottom,Right'; $f.Controls.Add($cancel)
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $bAll.Add_Click({ foreach ($li in $lv.Items) { $li.Checked = $true } })
    $bNone.Add_Click({ foreach ($li in $lv.Items) { $li.Checked = $false } })

    & $populate ''
    Set-Theme $f
    if ($f.ShowDialog() -eq 'OK') {
        $sel = foreach ($it0 in $Items) { if ($state.ContainsKey($it0.FullName) -and $state[$it0.FullName]) { $it0 } }
        return @($sel)
    }
    return @()
}

# --- Extract a program's icon from its DisplayIcon path ---------------------
function Get-ProgramIcon([string]$iconPath) {
    if ([string]::IsNullOrWhiteSpace($iconPath)) { return $null }
    try {
        $file = $iconPath.Trim()
        if ($file -match '^(.*?),(-?\d+)\s*$') { $file = $matches[1] }   # strip ",index"
        $file = $file.Trim('"').Trim()
        $file = [Environment]::ExpandEnvironmentVariables($file)
        if (-not (Test-Path -LiteralPath $file)) { return $null }
        if ($file.ToLower().EndsWith('.ico')) { return (New-Object System.Drawing.Icon($file)) }
        return [System.Drawing.Icon]::ExtractAssociatedIcon($file)
    } catch { return $null }
}

# --- Modal: pick installed programs to record (name + link, with icons) -----
function Show-ProgramPickerDialog($Programs) {
    $f = New-Object Windows.Forms.Form
    $f.Text = 'Installed programs - pick which to record'
    $f.Size = New-Object Drawing.Size(830, 600); $f.StartPosition = 'CenterParent'
    $f.MinimumSize = New-Object Drawing.Size(560, 400)
    $f.BackColor = $script:Theme.Panel; $f.Font = $script:Theme.FontBase

    $lbl = New-Object Windows.Forms.Label
    $lbl.Text = "Check programs to RECORD (name + link). Grouped by type; everything except System is pre-checked.  Found $($Programs.Count)."
    $lbl.Location = '12,12'; $lbl.AutoSize = $true; $f.Controls.Add($lbl)
    $lblF = New-Object Windows.Forms.Label; $lblF.Text = 'Filter:'; $lblF.Location = '12,40'; $lblF.AutoSize = $true; $f.Controls.Add($lblF)
    $txtFilter = New-Object Windows.Forms.TextBox; $txtFilter.Location = '58,37'
    $txtFilter.Size = New-Object Drawing.Size(320, 23); $f.Controls.Add($txtFilter)

    $img = New-Object Windows.Forms.ImageList
    $img.ImageSize = New-Object Drawing.Size(32, 32); $img.ColorDepth = 'Depth32Bit'
    $img.Images.Add('__default', [System.Drawing.SystemIcons]::Application)

    $lv = New-Object Windows.Forms.ListView
    $lv.Location = '12,68'; $lv.Size = New-Object Drawing.Size(796, 432); $lv.Anchor = 'Top,Bottom,Left,Right'
    $lv.View = 'Details'; $lv.CheckBoxes = $true; $lv.FullRowSelect = $true; $lv.GridLines = $true; $lv.SmallImageList = $img
    [void]$lv.Columns.Add('Program', 270); [void]$lv.Columns.Add('Publisher', 180)
    [void]$lv.Columns.Add('Version', 90); [void]$lv.Columns.Add('Link', 230); $f.Controls.Add($lv)

    $groupOrder = @(
        @('Games', 'Games'),
        @('Productivity', 'Productivity'),
        @('Media', 'Media'),
        @('Development', 'Development'),
        @('Other', 'Other'),
        @('System', 'System  (runtimes, redistributables, drivers - usually skip)')
    )
    $groups = @{}
    foreach ($g in $groupOrder) {
        $lvg = New-Object Windows.Forms.ListViewGroup($g[1])
        $groups[$g[0]] = $lvg
        [void]$lv.Groups.Add($lvg)
    }
    $lv.ShowGroups = $true

    $f.Cursor = 'WaitCursor'
    for ($i = 0; $i -lt $Programs.Count; $i++) {
        $ic = Get-ProgramIcon $Programs[$i].IconPath
        if ($ic) { try { $img.Images.Add([string]$i, $ic) } catch { } }
    }
    $f.Cursor = 'Default'

    $state = @{}   # program Name -> checked bool (survives filtering); System off by default
    foreach ($p in $Programs) { $state[$p.Name] = ($p.Category -ne 'System') }
    $populate = {
        param($filter)
        $lv.BeginUpdate(); $lv.Items.Clear()
        for ($i = 0; $i -lt $Programs.Count; $i++) {
            $p = $Programs[$i]
            if ($filter -and ($p.Name -notmatch [regex]::Escape($filter)) -and ($p.Publisher -notmatch [regex]::Escape($filter))) { continue }
            $it = New-Object Windows.Forms.ListViewItem($p.Name)
            $it.ImageKey = if ($img.Images.ContainsKey([string]$i)) { [string]$i } else { '__default' }
            $g = $groups[$p.Category]; if (-not $g) { $g = $groups['Other'] }
            $it.Group = $g
            [void]$it.SubItems.Add([string]$p.Publisher)
            [void]$it.SubItems.Add([string]$p.Version)
            [void]$it.SubItems.Add([string]$p.Link)
            $it.Tag = $i
            if ($state.ContainsKey($p.Name) -and $state[$p.Name]) { $it.Checked = $true }
            [void]$lv.Items.Add($it)
        }
        $lv.EndUpdate()
    }
    $lv.Add_ItemCheck({ param($s, $e)
        $idx = $lv.Items[$e.Index].Tag
        $state[$Programs[$idx].Name] = ($e.NewValue -eq 'Checked')
    })
    $txtFilter.Add_TextChanged({ & $populate $txtFilter.Text.Trim() })

    $bAll = New-Object Windows.Forms.Button; $bAll.Text = 'Check shown'; $bAll.Location = '12,512'
    $bAll.Size = New-Object Drawing.Size(110, 30); $bAll.Anchor = 'Bottom,Left'; $f.Controls.Add($bAll)
    $bNone = New-Object Windows.Forms.Button; $bNone.Text = 'Uncheck shown'; $bNone.Location = '128,512'
    $bNone.Size = New-Object Drawing.Size(120, 30); $bNone.Anchor = 'Bottom,Left'; $f.Controls.Add($bNone)
    $ok = New-Object Windows.Forms.Button; $ok.Text = 'OK'; $ok.Tag = 'primary'; $ok.Location = '600,512'
    $ok.Size = New-Object Drawing.Size(95, 30); $ok.DialogResult = 'OK'; $ok.Anchor = 'Bottom,Right'; $f.Controls.Add($ok)
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Skip'; $cancel.Location = '703,512'
    $cancel.Size = New-Object Drawing.Size(105, 30); $cancel.DialogResult = 'Cancel'; $cancel.Anchor = 'Bottom,Right'; $f.Controls.Add($cancel)
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $bAll.Add_Click({ foreach ($it in $lv.Items) { $it.Checked = $true } })
    $bNone.Add_Click({ foreach ($it in $lv.Items) { $it.Checked = $false } })

    & $populate ''
    Set-Theme $f
    if ($f.ShowDialog() -eq 'OK') {
        $sel = foreach ($p in $Programs) { if ($state.ContainsKey($p.Name) -and $state[$p.Name]) { $p } }
        return @($sel)
    }
    return @()
}

# --- Modal: manage folders scanned for portable / unregistered apps ----------
function Show-ScanFoldersDialog($Manifest) {
    $f = New-Object Windows.Forms.Form
    $f.Text = 'Scan folders for extra programs'
    $f.Size = New-Object Drawing.Size(560, 360); $f.StartPosition = 'CenterParent'
    $f.MinimumSize = New-Object Drawing.Size(440, 260)
    $f.BackColor = $script:Theme.Panel; $f.Font = $script:Theme.FontBase

    $lbl = New-Object Windows.Forms.Label
    $lbl.Text = "Folders to scan for portable / unregistered apps (e.g. D:\applications)." + [Environment]::NewLine + "One app per subfolder is detected from its main .exe. Saved with your config."
    $lbl.Location = '12,12'; $lbl.AutoSize = $true; $f.Controls.Add($lbl)

    $lst = New-Object Windows.Forms.ListBox
    $lst.Location = '12,58'; $lst.Size = New-Object Drawing.Size(528, 198); $lst.Anchor = 'Top,Bottom,Left,Right'
    $lst.HorizontalScrollbar = $true; $f.Controls.Add($lst)

    $refresh = { $lst.Items.Clear(); foreach ($p in @(Get-Prop $Manifest 'programScanPaths' @())) { [void]$lst.Items.Add([string]$p) } }

    $bAdd = New-Object Windows.Forms.Button; $bAdd.Text = 'Add folder...'; $bAdd.Location = '12,268'
    $bAdd.Size = New-Object Drawing.Size(124, 30); $bAdd.Anchor = 'Bottom,Left'; $f.Controls.Add($bAdd)
    $bRem = New-Object Windows.Forms.Button; $bRem.Text = 'Remove'; $bRem.Location = '142,268'
    $bRem.Size = New-Object Drawing.Size(94, 30); $bRem.Anchor = 'Bottom,Left'; $f.Controls.Add($bRem)
    $bDone = New-Object Windows.Forms.Button; $bDone.Text = 'Done'; $bDone.Tag = 'primary'; $bDone.Location = '446,268'
    $bDone.Size = New-Object Drawing.Size(94, 30); $bDone.DialogResult = 'OK'; $bDone.Anchor = 'Bottom,Right'; $f.Controls.Add($bDone)
    $f.AcceptButton = $bDone

    $bAdd.Add_Click({
        $dlg = New-Object Windows.Forms.FolderBrowserDialog
        if ($dlg.ShowDialog() -eq 'OK') {
            $cur = @(Get-Prop $Manifest 'programScanPaths' @())
            if ($cur -notcontains $dlg.SelectedPath) { Set-Prop $Manifest 'programScanPaths' (@($cur) + $dlg.SelectedPath); & $refresh }
        }
    })
    $bRem.Add_Click({
        if ($lst.SelectedIndex -lt 0) { return }
        $sel = $lst.SelectedItem
        Set-Prop $Manifest 'programScanPaths' @(@(Get-Prop $Manifest 'programScanPaths' @()) | Where-Object { $_ -ne $sel })
        & $refresh
    })
    & $refresh
    Set-Theme $f
    [void]$f.ShowDialog()
}

# --- Main window -----------------------------------------------------------
function Show-BackupUI {
    param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][string]$ConfigPath)

    $script:UISuspend     = $true
    $script:UILastStaging = $null
    $script:UIColors = @{
        ok      = [Drawing.Color]::LimeGreen
        warn    = [Drawing.Color]::Goldenrod
        err     = [Drawing.Color]::Tomato
        section = [Drawing.Color]::DeepSkyBlue
        head    = [Drawing.Color]::Magenta
        skip    = [Drawing.Color]::Gray
        info    = [Drawing.Color]::Gainsboro
    }

    $form = New-Object Windows.Forms.Form
    $form.Text = 'Windows Reinstall Prep'
    $form.Size = New-Object Drawing.Size(1000, 710)
    $form.MinimumSize = New-Object Drawing.Size(920, 700)
    $form.StartPosition = 'CenterScreen'
    $form.Font = $script:Theme.FontBase; $form.BackColor = $script:Theme.Panel

    $tabs = New-Object Windows.Forms.TabControl; $tabs.Dock = 'Fill'
    $tabSetup = New-Object Windows.Forms.TabPage; $tabSetup.Text = 'Setup'; $tabSetup.BackColor = $script:Theme.Panel
    $tabRun   = New-Object Windows.Forms.TabPage; $tabRun.Text = 'Run'; $tabRun.BackColor = $script:Theme.Panel
    $tabs.TabPages.AddRange(@($tabSetup, $tabRun)); $form.Controls.Add($tabs)

    # ---- Setup tab ----
    $setupBody = New-Object Windows.Forms.Panel; $setupBody.Dock = 'Fill'; $setupBody.BackColor = $script:Theme.Panel
    # Give the panel a realistic size BEFORE adding children, so right-anchored
    # controls compute their width correctly instead of overflowing off-screen.
    $setupBody.Size = New-Object Drawing.Size(952, 560)
    $tabSetup.Controls.Add($setupBody)                                                            # added first -> fills
    $tabSetup.Controls.Add((New-HeaderPanel 'Set up your backup' 'Choose where it goes, pick what to include, and edit any path - then Save.'))  # added last -> top

    $lblDest = New-Object Windows.Forms.Label; $lblDest.Text = 'Backup destination:'
    $lblDest.Location = '14,18'; $lblDest.AutoSize = $true; $setupBody.Controls.Add($lblDest)
    $txtDest = New-Object Windows.Forms.TextBox; $txtDest.Location = '150,15'
    $txtDest.Size = New-Object Drawing.Size(686, 23); $txtDest.Anchor = 'Top,Left,Right'
    $txtDest.Text = [string](Get-Prop $Manifest 'defaultDestination' ''); $setupBody.Controls.Add($txtDest)
    $btnBrowseDest = New-Object Windows.Forms.Button; $btnBrowseDest.Text = 'Browse...'
    $btnBrowseDest.Location = '846,14'; $btnBrowseDest.Size = New-Object Drawing.Size(92, 25)
    $btnBrowseDest.Anchor = 'Top,Right'; $setupBody.Controls.Add($btnBrowseDest)

    $grpCats = New-Object Windows.Forms.GroupBox; $grpCats.Text = 'Categories  (check = included)'
    $grpCats.Location = '14,52'; $grpCats.Size = New-Object Drawing.Size(300, 360)
    $grpCats.Anchor = 'Top,Left,Bottom'; $setupBody.Controls.Add($grpCats)
    $lstCat = New-Object Windows.Forms.CheckedListBox; $lstCat.Location = '12,24'
    $lstCat.Size = New-Object Drawing.Size(276, 328); $lstCat.Anchor = 'Top,Left,Right,Bottom'
    $lstCat.CheckOnClick = $false; $lstCat.IntegralHeight = $false; $lstCat.HorizontalScrollbar = $true
    $grpCats.Controls.Add($lstCat)

    $grpDetail = New-Object Windows.Forms.GroupBox; $grpDetail.Text = 'Paths and options'
    $grpDetail.Location = '326,52'; $grpDetail.Size = New-Object Drawing.Size(612, 360)
    $grpDetail.Anchor = 'Top,Left,Right,Bottom'; $setupBody.Controls.Add($grpDetail)

    $lblCatInfo = New-Object Windows.Forms.Label; $lblCatInfo.Location = '14,22'
    $lblCatInfo.AutoSize = $true; $lblCatInfo.ForeColor = $script:Theme.Muted; $grpDetail.Controls.Add($lblCatInfo)

    # sources view (auto / custom)
    $lblSrc = New-Object Windows.Forms.Label; $lblSrc.Text = 'Source paths  (path  ->  into):'
    $lblSrc.Location = '14,46'; $lblSrc.AutoSize = $true; $grpDetail.Controls.Add($lblSrc)
    $lstSrc = New-Object Windows.Forms.ListBox; $lstSrc.Location = '14,68'
    $lstSrc.Size = New-Object Drawing.Size(584, 130); $lstSrc.Anchor = 'Top,Left,Right'
    $lstSrc.HorizontalScrollbar = $true; $grpDetail.Controls.Add($lstSrc)
    $btnAddFolder = New-Object Windows.Forms.Button; $btnAddFolder.Text = 'Add folder'
    $btnAddFolder.Location = '14,206'; $btnAddFolder.Size = New-Object Drawing.Size(104, 28); $grpDetail.Controls.Add($btnAddFolder)
    $btnAddFile = New-Object Windows.Forms.Button; $btnAddFile.Text = 'Add file'
    $btnAddFile.Location = '124,206'; $btnAddFile.Size = New-Object Drawing.Size(94, 28); $grpDetail.Controls.Add($btnAddFile)
    $btnEditSrc = New-Object Windows.Forms.Button; $btnEditSrc.Text = 'Edit'
    $btnEditSrc.Location = '224,206'; $btnEditSrc.Size = New-Object Drawing.Size(82, 28); $grpDetail.Controls.Add($btnEditSrc)
    $btnRemoveSrc = New-Object Windows.Forms.Button; $btnRemoveSrc.Text = 'Remove'
    $btnRemoveSrc.Location = '312,206'; $btnRemoveSrc.Size = New-Object Drawing.Size(94, 28); $grpDetail.Controls.Add($btnRemoveSrc)

    # interactive root view
    $lblRoot = New-Object Windows.Forms.Label; $lblRoot.Text = 'Folder to pick from:'
    $lblRoot.Location = '14,46'; $lblRoot.AutoSize = $true; $grpDetail.Controls.Add($lblRoot)
    $txtRoot = New-Object Windows.Forms.TextBox; $txtRoot.Location = '14,68'
    $txtRoot.Size = New-Object Drawing.Size(486, 23); $txtRoot.Anchor = 'Top,Left,Right'; $grpDetail.Controls.Add($txtRoot)
    $btnBrowseRoot = New-Object Windows.Forms.Button; $btnBrowseRoot.Text = 'Browse...'
    $btnBrowseRoot.Location = '506,67'; $btnBrowseRoot.Size = New-Object Drawing.Size(92, 25)
    $btnBrowseRoot.Anchor = 'Top,Right'; $grpDetail.Controls.Add($btnBrowseRoot)

    # excludes
    $lblExclD = New-Object Windows.Forms.Label; $lblExclD.Text = 'Exclude folders (comma-separated):'
    $lblExclD.Location = '14,246'; $lblExclD.AutoSize = $true; $grpDetail.Controls.Add($lblExclD)
    $txtExclD = New-Object Windows.Forms.TextBox; $txtExclD.Location = '14,268'
    $txtExclD.Size = New-Object Drawing.Size(584, 23); $txtExclD.Anchor = 'Top,Left,Right'; $grpDetail.Controls.Add($txtExclD)
    $lblExclF = New-Object Windows.Forms.Label; $lblExclF.Text = 'Exclude files (comma-separated wildcards):'
    $lblExclF.Location = '14,294'; $lblExclF.AutoSize = $true; $grpDetail.Controls.Add($lblExclF)
    $txtExclF = New-Object Windows.Forms.TextBox; $txtExclF.Location = '14,316'
    $txtExclF.Size = New-Object Drawing.Size(584, 23); $txtExclF.Anchor = 'Top,Left,Right'; $grpDetail.Controls.Add($txtExclF)

    # special tasks + extra program folders to scan
    $grpSpecial = New-Object Windows.Forms.GroupBox; $grpSpecial.Text = 'Also capture'
    $grpSpecial.Location = '14,420'; $grpSpecial.Size = New-Object Drawing.Size(924, 96)
    $grpSpecial.Anchor = 'Bottom,Left,Right'; $setupBody.Controls.Add($grpSpecial)
    $chkWifi = New-Object Windows.Forms.CheckBox; $chkWifi.Text = 'Wi-Fi profiles'
    $chkWifi.Location = '16,26'; $chkWifi.AutoSize = $true; $grpSpecial.Controls.Add($chkWifi)
    $chkCred = New-Object Windows.Forms.CheckBox; $chkCred.Text = 'Credential list'
    $chkCred.Location = '152,26'; $chkCred.AutoSize = $true; $grpSpecial.Controls.Add($chkCred)
    $chkWinget = New-Object Windows.Forms.CheckBox; $chkWinget.Text = 'winget app list'
    $chkWinget.Location = '292,26'; $chkWinget.AutoSize = $true; $grpSpecial.Controls.Add($chkWinget)
    $chkChoco = New-Object Windows.Forms.CheckBox; $chkChoco.Text = 'choco app list'
    $chkChoco.Location = '432,26'; $chkChoco.AutoSize = $true; $grpSpecial.Controls.Add($chkChoco)
    $chkBrowser = New-Object Windows.Forms.CheckBox; $chkBrowser.Text = 'Browser reminder'
    $chkBrowser.Location = '562,26'; $chkBrowser.AutoSize = $true; $grpSpecial.Controls.Add($chkBrowser)
    $chkPrograms = New-Object Windows.Forms.CheckBox; $chkPrograms.Text = 'Installed programs (pick)'
    $chkPrograms.Location = '700,26'; $chkPrograms.AutoSize = $true; $grpSpecial.Controls.Add($chkPrograms)
    $lblScan = New-Object Windows.Forms.Label; $lblScan.Text = 'Scan folders for portable apps:'
    $lblScan.Location = '16,60'; $lblScan.AutoSize = $true; $grpSpecial.Controls.Add($lblScan)
    $txtScan = New-Object Windows.Forms.TextBox; $txtScan.Location = '218,57'; $txtScan.Size = New-Object Drawing.Size(612, 23)
    $txtScan.ReadOnly = $true; $txtScan.Anchor = 'Top,Left,Right'; $grpSpecial.Controls.Add($txtScan)
    $btnScanMng = New-Object Windows.Forms.Button; $btnScanMng.Text = 'Manage...'
    $btnScanMng.Location = '836,55'; $btnScanMng.Size = New-Object Drawing.Size(82, 27); $btnScanMng.Anchor = 'Top,Right'; $grpSpecial.Controls.Add($btnScanMng)
    $updateScan = { $paths = @(Get-Prop $Manifest 'programScanPaths' @()); $txtScan.Text = if ($paths.Count) { $paths -join '   ;   ' } else { '(none yet - click Manage to add e.g. D:\applications)' } }

    $btnSave = New-Object Windows.Forms.Button; $btnSave.Text = 'Save configuration'; $btnSave.Tag = 'primary'
    $btnSave.Location = '748,522'; $btnSave.Size = New-Object Drawing.Size(190, 34)
    $btnSave.Anchor = 'Bottom,Right'; $setupBody.Controls.Add($btnSave)
    $lblSaved = New-Object Windows.Forms.Label; $lblSaved.Location = '14,530'; $lblSaved.AutoSize = $true
    $lblSaved.Anchor = 'Bottom,Left'; $lblSaved.ForeColor = [Drawing.Color]::ForestGreen; $setupBody.Controls.Add($lblSaved)

    # ---- Run tab (docked: log fills remaining space and always scrolls) ----
    $rtbLog = New-Object Windows.Forms.RichTextBox
    $rtbLog.Dock = 'Fill'; $rtbLog.ReadOnly = $true
    $rtbLog.BackColor = [Drawing.Color]::FromArgb(20, 20, 24); $rtbLog.ForeColor = [Drawing.Color]::Gainsboro
    $rtbLog.Font = New-Object Drawing.Font('Consolas', 9)
    $rtbLog.ScrollBars = 'Both'; $rtbLog.WordWrap = $false; $rtbLog.DetectUrls = $false
    $tabRun.Controls.Add($rtbLog)                 # added first -> Fill claims leftover space
    $script:UILog = $rtbLog

    $runTop = New-Object Windows.Forms.Panel; $runTop.Dock = 'Top'; $runTop.Height = 84
    $chkDry = New-Object Windows.Forms.CheckBox; $chkDry.Text = "Dry run (don't write anything - just show what would copy)"
    $chkDry.Location = '12,12'; $chkDry.AutoSize = $true; $runTop.Controls.Add($chkDry)
    $btnRun = New-Object Windows.Forms.Button; $btnRun.Text = 'Run backup'; $btnRun.Tag = 'primary'
    $btnRun.Location = '12,40'; $btnRun.Size = New-Object Drawing.Size(150, 34); $runTop.Controls.Add($btnRun)
    $btnOpen = New-Object Windows.Forms.Button; $btnOpen.Text = 'Open backup folder'
    $btnOpen.Location = '175,40'; $btnOpen.Size = New-Object Drawing.Size(170, 34); $btnOpen.Enabled = $false; $runTop.Controls.Add($btnOpen)
    $lblStatus = New-Object Windows.Forms.Label; $lblStatus.Location = '360,50'; $lblStatus.AutoSize = $true
    $lblStatus.Text = 'Ready.'; $runTop.Controls.Add($lblStatus)
    $tabRun.Controls.Add($runTop)                 # added second
    $tabRun.Controls.Add((New-HeaderPanel 'Run the backup' 'Dry-run to preview, or run for real. Watch progress in the log below.'))  # added last -> top

    # ---- helper scriptblocks ----
    $parseList = { param($s) @($s -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }) }

    $getCat = { if ($lstCat.SelectedIndex -ge 0) { $Manifest.categories[$lstCat.SelectedIndex] } else { $null } }

    $refreshSrc = {
        $cat = & $getCat; $lstSrc.Items.Clear()
        if ($cat -and $cat.PSObject.Properties['sources']) {
            foreach ($s in @($cat.sources)) { [void]$lstSrc.Items.Add(('{0}    ->    {1}' -f $s.path, $s.into)) }
        }
    }

    $refreshCatList = {
        $sel = $lstCat.SelectedIndex
        $script:UISuspend = $true
        $lstCat.Items.Clear()
        for ($i = 0; $i -lt $Manifest.categories.Count; $i++) {
            $c = $Manifest.categories[$i]
            $idx = $lstCat.Items.Add([string]$c.label)
            $lstCat.SetItemChecked($idx, (-not ($c.PSObject.Properties['enabled'] -and -not $c.enabled)))
        }
        if ($sel -ge 0 -and $sel -lt $lstCat.Items.Count) { $lstCat.SelectedIndex = $sel }
        $script:UISuspend = $false
    }

    $refreshDetail = {
        $script:UISuspend = $true
        $cat = & $getCat
        if (-not $cat) { $script:UISuspend = $false; return }
        $lblCatInfo.Text = ('id: {0}    mode: {1}' -f $cat.id, $cat.mode)

        $isInteractive = ($cat.mode -eq 'interactive')
        $lblSrc.Visible = -not $isInteractive; $lstSrc.Visible = -not $isInteractive
        $btnAddFolder.Visible = -not $isInteractive; $btnAddFile.Visible = -not $isInteractive
        $btnEditSrc.Visible = -not $isInteractive; $btnRemoveSrc.Visible = -not $isInteractive
        $lblRoot.Visible = $isInteractive; $txtRoot.Visible = $isInteractive; $btnBrowseRoot.Visible = $isInteractive

        if ($isInteractive) { $txtRoot.Text = [string](Get-Prop $cat 'root' '') } else { & $refreshSrc }
        $txtExclD.Text = ((Get-Prop $cat 'excludeDirs' @()) -join ', ')
        $txtExclF.Text = ((Get-Prop $cat 'excludeFiles' @()) -join ', ')
        $hasExclF = ($cat.mode -ne 'interactive')
        $lblExclF.Visible = $hasExclF; $txtExclF.Visible = $hasExclF
        $script:UISuspend = $false
    }

    # ---- events ----
    $btnBrowseDest.Add_Click({
        $d = New-Object Windows.Forms.FolderBrowserDialog
        if ($d.ShowDialog() -eq 'OK') { $txtDest.Text = $d.SelectedPath }
    })
    $lstCat.Add_SelectedIndexChanged({ & $refreshDetail })
    $lstCat.Add_ItemCheck({ param($s, $e)
        if ($script:UISuspend) { return }
        $cat = $Manifest.categories[$e.Index]
        if ($cat) { Set-Prop $cat 'enabled' ($e.NewValue -eq 'Checked') }
    })
    $btnBrowseRoot.Add_Click({
        $d = New-Object Windows.Forms.FolderBrowserDialog
        if ($d.ShowDialog() -eq 'OK') { $txtRoot.Text = $d.SelectedPath }
    })
    $txtRoot.Add_TextChanged({
        if ($script:UISuspend) { return }
        $cat = & $getCat; if ($cat) { Set-Prop $cat 'root' $txtRoot.Text }
    })
    $txtExclD.Add_TextChanged({
        if ($script:UISuspend) { return }
        $cat = & $getCat; if ($cat) { Set-Prop $cat 'excludeDirs' (& $parseList $txtExclD.Text) }
    })
    $txtExclF.Add_TextChanged({
        if ($script:UISuspend) { return }
        $cat = & $getCat; if ($cat) { Set-Prop $cat 'excludeFiles' (& $parseList $txtExclF.Text) }
    })
    $btnAddFolder.Add_Click({
        $cat = & $getCat; if (-not $cat) { return }
        $r = Show-SourceDialog '' (Get-Prop $cat 'into' $cat.id) 'Add folder'
        if ($r) { Set-Prop $cat 'sources' (@(Get-Prop $cat 'sources' @()) + ([pscustomobject]$r)); & $refreshSrc }
    })
    $btnAddFile.Add_Click({
        $cat = & $getCat; if (-not $cat) { return }
        $r = Show-SourceDialog '' (Get-Prop $cat 'into' $cat.id) 'Add file'
        if ($r) { Set-Prop $cat 'sources' (@(Get-Prop $cat 'sources' @()) + ([pscustomobject]$r)); & $refreshSrc }
    })
    $btnEditSrc.Add_Click({
        $cat = & $getCat; $i = $lstSrc.SelectedIndex
        if (-not $cat -or $i -lt 0) { return }
        $arr = @(Get-Prop $cat 'sources' @()); $cur = $arr[$i]
        $r = Show-SourceDialog $cur.path $cur.into 'Edit source'
        if ($r) { $arr[$i] = [pscustomobject]$r; Set-Prop $cat 'sources' $arr; & $refreshSrc }
    })
    $btnRemoveSrc.Add_Click({
        $cat = & $getCat; $i = $lstSrc.SelectedIndex
        if (-not $cat -or $i -lt 0) { return }
        $arr = @(Get-Prop $cat 'sources' @())
        $new = @(for ($k = 0; $k -lt $arr.Count; $k++) { if ($k -ne $i) { $arr[$k] } })
        Set-Prop $cat 'sources' $new; & $refreshSrc
    })

    $chkWifi.Add_CheckedChanged({ if (-not $script:UISuspend) { Set-Prop $Manifest.specialTasks 'wifiProfiles' ([bool]$chkWifi.Checked) } })
    $chkCred.Add_CheckedChanged({ if (-not $script:UISuspend) { Set-Prop $Manifest.specialTasks 'credentialList' ([bool]$chkCred.Checked) } })
    $chkWinget.Add_CheckedChanged({ if (-not $script:UISuspend) { Set-Prop $Manifest.specialTasks 'wingetExport' ([bool]$chkWinget.Checked) } })
    $chkChoco.Add_CheckedChanged({ if (-not $script:UISuspend) { Set-Prop $Manifest.specialTasks 'chocoExport' ([bool]$chkChoco.Checked) } })
    $chkBrowser.Add_CheckedChanged({ if (-not $script:UISuspend) { Set-Prop $Manifest.specialTasks 'browserReminder' ([bool]$chkBrowser.Checked) } })
    $chkPrograms.Add_CheckedChanged({ if (-not $script:UISuspend) { Set-Prop $Manifest.specialTasks 'installedPrograms' ([bool]$chkPrograms.Checked) } })

    $btnSave.Add_Click({
        Set-Prop $Manifest 'defaultDestination' $txtDest.Text.Trim()
        try { Save-Manifest $Manifest $ConfigPath; $lblSaved.Text = "Saved to $(Split-Path $ConfigPath -Leaf) at $(Get-Date -Format 'HH:mm:ss')" }
        catch { [Windows.Forms.MessageBox]::Show("Save failed: $($_.Exception.Message)", 'Error') | Out-Null }
    })
    $btnScanMng.Add_Click({ Show-ScanFoldersDialog $Manifest; & $updateScan })

    $logSink = {
        param($text, $level)
        $c = $script:UIColors[$level]; if (-not $c) { $c = $script:UIColors['info'] }
        $line = switch ($level) {
            'section' { "`r`n==== $text ====" }
            'head'    { $text }
            'ok'      { "[ok]   $text" }
            'warn'    { "[warn] $text" }
            'err'     { "[ERR]  $text" }
            'skip'    { "[skip] $text" }
            default   { "  $text" }
        }
        $script:UILog.SelectionStart = $script:UILog.TextLength
        $script:UILog.SelectionColor = $c
        $script:UILog.AppendText($line + "`r`n")
        $script:UILog.SelectionColor = $script:UIColors['info']
        $script:UILog.ScrollToCaret()
        [Windows.Forms.Application]::DoEvents()
    }

    $btnRun.Add_Click({
        $dest = $txtDest.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($dest)) {
            [Windows.Forms.MessageBox]::Show('Pick a backup destination on the Setup tab first.', 'No destination') | Out-Null
            $tabs.SelectedTab = $tabSetup; return
        }
        $script:AllowConsoleInput = $false
        $script:ItemPicker = { param($items, $title) Show-ItemPickerDialog $items $title }
        $script:ProgramPicker = { param($programs) Show-ProgramPickerDialog $programs }
        $script:LogSink = $logSink
        $rtbLog.Clear(); $btnRun.Enabled = $false; $btnSave.Enabled = $false; $btnOpen.Enabled = $false
        $lblStatus.Text = if ($chkDry.Checked) { 'Running (dry run)...' } else { 'Running...' }
        try {
            $res = Invoke-Backup -Manifest $Manifest -Destination $dest -DryRun:([bool]$chkDry.Checked)
            $script:UILastStaging = $res.StagingRoot
            if (-not $chkDry.Checked -and (Test-Path -LiteralPath $res.StagingRoot)) { $btnOpen.Enabled = $true }
            $lblStatus.Text = 'Done.'
        } catch {
            & $logSink $_.Exception.Message 'err'; $lblStatus.Text = 'Error - see log.'
        } finally {
            $btnRun.Enabled = $true; $btnSave.Enabled = $true
        }
    })
    $btnOpen.Add_Click({
        if ($script:UILastStaging -and (Test-Path -LiteralPath $script:UILastStaging)) {
            Start-Process explorer.exe $script:UILastStaging
        }
    })

    # ---- initialize ----
    $st = $Manifest.specialTasks
    $chkWifi.Checked    = [bool](Get-Prop $st 'wifiProfiles' $false)
    $chkCred.Checked    = [bool](Get-Prop $st 'credentialList' $false)
    $chkWinget.Checked  = [bool](Get-Prop $st 'wingetExport' $false)
    $chkChoco.Checked   = [bool](Get-Prop $st 'chocoExport' $false)
    $chkBrowser.Checked = [bool](Get-Prop $st 'browserReminder' $false)
    $chkPrograms.Checked = [bool](Get-Prop $st 'installedPrograms' $false)
    & $updateScan
    & $refreshCatList
    if ($lstCat.Items.Count -gt 0) { $lstCat.SelectedIndex = 0 }
    $script:UISuspend = $false
    & $refreshDetail

    Set-Theme $form
    [void]$form.ShowDialog()
}

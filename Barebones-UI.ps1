<#
    Barebones-UI.ps1 - rudimentary WinForms front-end for Barebones Backup.
    Dot-sourced after Barebones-Engine.ps1. Exposes Show-BackupUI.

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

# Fast Explorer-cached thumbnails for any image file via IShellItemImageFactory.
if (-not ('ShellThumbs' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public class ShellThumbs {
    [StructLayout(LayoutKind.Sequential)]
    public struct SIZE { public int cx; public int cy; public SIZE(int cx, int cy) { this.cx = cx; this.cy = cy; } }
    [ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItemImageFactory { void GetImage(SIZE size, int flags, out IntPtr phbm); }
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHCreateItemFromParsingName([MarshalAs(UnmanagedType.LPWStr)] string pszPath, IntPtr pbc, ref Guid riid, [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory ppv);
    [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr hObject);
    public static IntPtr GetHBitmap(string path, int size) {
        Guid iid = new Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b");
        IShellItemImageFactory factory;
        SHCreateItemFromParsingName(path, IntPtr.Zero, ref iid, out factory);
        IntPtr hbm;
        factory.GetImage(new SIZE(size, size), 0x00, out hbm);   // SIIGBF_RESIZETOFIT
        Marshal.ReleaseComObject(factory);
        return hbm;
    }
}
'@
}

# Compiled batch-drain for the photo picker. Doing ImageList.Add + ImageKey in
# a PowerShell loop is what froze the UI (interpreter/binder overhead per call);
# one compiled call per timer tick keeps the UI thread almost idle.
if (-not ('PhotoThumbBatch' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing', 'System') -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Drawing;
using System.Windows.Forms;
public class PhotoThumbBatch {
    // q entries: object[] { int index, Image bmpOrNull }
    public static int Drain(ConcurrentQueue<object> q, ImageList img, Hashtable itemByIdx, int max) {
        object boxed; int n = 0;
        while (n < max && q.TryDequeue(out boxed)) {
            n++;
            object[] pair = boxed as object[];
            if (pair == null || pair.Length < 2) continue;
            int idx = Convert.ToInt32(pair[0]);
            Image bmp = pair[1] as Image;
            if (bmp == null) continue;
            string key = idx.ToString();
            try { img.Images.Add(key, bmp); } catch { }
            bmp.Dispose();
            ListViewItem it = itemByIdx[idx] as ListViewItem;
            if (it != null) it.ImageKey = key;
        }
        return n;
    }
}
'@
}

# Native group-header hit test for ListView (lets a click on the header toggle
# the whole group). LVM_HITTEST with wParam=-1 fills iGroup on Vista+.
if (-not ('LvGroupHit' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public class LvGroupHit {
    [StructLayout(LayoutKind.Sequential)]
    public struct LVHITTESTINFO { public int x; public int y; public uint flags; public int iItem; public int iSubItem; public int iGroup; }
    [DllImport("user32.dll")]
    static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, ref LVHITTESTINFO lParam);
    public static int HitGroupHeader(IntPtr lvHandle, int x, int y) {
        LVHITTESTINFO ht = new LVHITTESTINFO();
        ht.x = x; ht.y = y; ht.iItem = -1; ht.iGroup = -1;
        SendMessage(lvHandle, 0x1012, (IntPtr)(-1), ref ht);   // LVM_HITTEST, extended
        if ((ht.flags & 0x10000000) != 0) return ht.iGroup;     // LVHT_EX_GROUP_HEADER
        return -1;
    }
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

# --- Modal: photo preview grid (thumbnails, grouped by folder) --------------
# Everything starts CHECKED; the user unchecks what to leave behind.
# Cancel / closing the window keeps everything (safe default).
function Show-PhotoPickerDialog($Photos) {
    if (-not $Photos -or $Photos.Count -eq 0) { return @() }
    $f = New-Object Windows.Forms.Form
    $f.Text = 'Photos and videos - choose what to keep'
    $f.Size = New-Object Drawing.Size(1010, 700); $f.StartPosition = 'CenterParent'
    $f.MinimumSize = New-Object Drawing.Size(780, 520)
    $f.BackColor = $script:Theme.Panel; $f.Font = $script:Theme.FontBase

    $totalBytes = ($Photos | Measure-Object -Property Length -Sum).Sum; if (-not $totalBytes) { $totalBytes = 0 }
    $lbl = New-Object Windows.Forms.Label
    $lbl.Text = "Everything is checked (kept) by default - uncheck what you do NOT want backed up.  Click a folder header to toggle the whole folder; right-click for more.  Found $($Photos.Count) ($(Format-Size $totalBytes))."
    $lbl.Location = '12,12'; $lbl.AutoSize = $true; $f.Controls.Add($lbl)
    $lblF = New-Object Windows.Forms.Label; $lblF.Text = 'Filter:'; $lblF.Location = '12,40'; $lblF.AutoSize = $true; $f.Controls.Add($lblF)
    $txtFilter = New-Object Windows.Forms.TextBox; $txtFilter.Location = '58,37'
    $txtFilter.Size = New-Object Drawing.Size(300, 23); $f.Controls.Add($txtFilter)
    $lblProg = New-Object Windows.Forms.Label; $lblProg.Text = 'Loading previews...'
    $lblProg.Location = '380,40'; $lblProg.AutoSize = $true; $lblProg.ForeColor = $script:Theme.Muted; $f.Controls.Add($lblProg)
    $chkPause = New-Object Windows.Forms.CheckBox; $chkPause.Text = 'Pause previews'
    $chkPause.Location = '580,36'; $chkPause.AutoSize = $true; $f.Controls.Add($chkPause)

    $img = New-Object Windows.Forms.ImageList
    $img.ImageSize = New-Object Drawing.Size(96, 96); $img.ColorDepth = 'Depth32Bit'
    $img.Images.Add('__ph', [System.Drawing.SystemIcons]::Application)

    $lv = New-Object Windows.Forms.ListView
    $lv.Location = '12,68'; $lv.Size = New-Object Drawing.Size(972, 538); $lv.Anchor = 'Top,Bottom,Left,Right'
    $lv.View = 'LargeIcon'; $lv.CheckBoxes = $true; $lv.LargeImageList = $img
    $lv.AutoArrange = $false   # avoid re-arrange work while thumbnails stream in
    $f.Controls.Add($lv)

    # one group per source folder; header click toggles the whole group
    $groupCounts = @{}
    foreach ($p in $Photos) { $groupCounts[$p.Group] = 1 + [int]$groupCounts[$p.Group] }
    $groups = @{}
    $groupKeyByIndex = @()
    foreach ($key in ($groupCounts.Keys | Sort-Object)) {
        $lvg = New-Object Windows.Forms.ListViewGroup(("{0}   ({1} files)   [click header to toggle all]" -f $key, $groupCounts[$key]))
        $groups[$key] = $lvg
        $groupKeyByIndex += $key
        [void]$lv.Groups.Add($lvg)
    }
    $lv.ShowGroups = $true

    $state = @{}   # Path -> checked bool (default ON; survives filtering)
    foreach ($p in $Photos) { $state[$p.Path] = $true }
    $itemByIdx = @{}   # photo index -> ListViewItem currently shown (for thumb updates)
    $ctxState = @{ Group = $null; Bulk = $false }   # context-menu target / bulk-update flag

    $populate = {
        param($filter)
        $lv.BeginUpdate(); $lv.Items.Clear(); $itemByIdx.Clear()
        for ($i = 0; $i -lt $Photos.Count; $i++) {
            $p = $Photos[$i]
            $nm = Split-Path $p.Path -Leaf
            if ($filter -and ($nm -notmatch [regex]::Escape($filter)) -and ($p.Group -notmatch [regex]::Escape($filter))) { continue }
            $li = New-Object Windows.Forms.ListViewItem($nm)
            $li.ImageKey = $(if ($img.Images.ContainsKey([string]$i)) { [string]$i } else { '__ph' })
            $li.Group = $groups[$p.Group]
            $li.ToolTipText = "$($p.Path)  ($(Format-Size $p.Length))"
            $li.Tag = $i
            if ($state[$p.Path]) { $li.Checked = $true }
            [void]$lv.Items.Add($li)
            $itemByIdx[$i] = $li
        }
        $lv.EndUpdate()
    }
    $lv.ShowItemToolTips = $true
    $lv.Add_ItemCheck({ param($s, $e)
        if ($ctxState.Bulk) { return }   # bulk helpers update $state directly
        try {
            $tag = $lv.Items[$e.Index].Tag
            if ($null -ne $tag) { $state[$Photos[$tag].Path] = ($e.NewValue -eq 'Checked') }
        } catch { }
    })
    $txtFilter.Add_TextChanged({ & $populate $txtFilter.Text.Trim() })

    $bAll = New-Object Windows.Forms.Button; $bAll.Text = 'Check shown'; $bAll.Location = '12,618'
    $bAll.Size = New-Object Drawing.Size(110, 30); $bAll.Anchor = 'Bottom,Left'; $f.Controls.Add($bAll)
    $bNone = New-Object Windows.Forms.Button; $bNone.Text = 'Uncheck shown'; $bNone.Location = '128,618'
    $bNone.Size = New-Object Drawing.Size(120, 30); $bNone.Anchor = 'Bottom,Left'; $f.Controls.Add($bNone)
    $ok = New-Object Windows.Forms.Button; $ok.Text = 'Keep checked'; $ok.Tag = 'primary'; $ok.Location = '714,618'
    $ok.Size = New-Object Drawing.Size(130, 30); $ok.DialogResult = 'OK'; $ok.Anchor = 'Bottom,Right'; $f.Controls.Add($ok)
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Keep all'; $cancel.Location = '852,618'
    $cancel.Size = New-Object Drawing.Size(132, 30); $cancel.DialogResult = 'Cancel'; $cancel.Anchor = 'Bottom,Right'; $f.Controls.Add($cancel)
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    # Bulk check helpers: Bulk flag bypasses the per-item ItemCheck handler and
    # $state is written directly - fast even with thousands of photos.
    $setShownChecked = {
        param($value)
        $ctxState.Bulk = $true; $lv.BeginUpdate()
        foreach ($li in $lv.Items) {
            $li.Checked = $value
            $t = $li.Tag; if ($null -ne $t) { $state[$Photos[$t].Path] = $value }
        }
        $lv.EndUpdate(); $ctxState.Bulk = $false
    }
    $setGroupChecked = {
        param($groupKey, $value)
        $ctxState.Bulk = $true; $lv.BeginUpdate()
        foreach ($li in $lv.Items) {
            $t = $li.Tag
            if ($null -ne $t -and $Photos[$t].Group -eq $groupKey) { $li.Checked = $value }
        }
        $lv.EndUpdate(); $ctxState.Bulk = $false
        foreach ($p in $Photos) { if ($p.Group -eq $groupKey) { $state[$p.Path] = $value } }
    }
    $bAll.Add_Click({ & $setShownChecked $true })
    $bNone.Add_Click({ & $setShownChecked $false })

    # Click on a group header toggles that whole folder: all checked -> uncheck
    # all, anything unchecked -> check all.
    $lv.Add_MouseDown({ param($s, $e)
        if ($e.Button -ne [Windows.Forms.MouseButtons]::Left) { return }
        try {
            $gi = [LvGroupHit]::HitGroupHeader($lv.Handle, $e.X, $e.Y)
            if ($gi -ge 0 -and $gi -lt $groupKeyByIndex.Count) {
                $key = $groupKeyByIndex[$gi]
                $allOn = $true
                foreach ($p in $Photos) { if ($p.Group -eq $key -and -not $state[$p.Path]) { $allOn = $false; break } }
                & $setGroupChecked $key (-not $allOn)
            }
        } catch { }
    })

    # Right-click: whole-folder (group) check/uncheck
    $ctx = New-Object Windows.Forms.ContextMenuStrip
    $miCheckGrp   = $ctx.Items.Add('Check this folder')
    $miUncheckGrp = $ctx.Items.Add('Uncheck this folder')
    [void]$ctx.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
    $miCheckAll   = $ctx.Items.Add('Check everything')
    $miUncheckAll = $ctx.Items.Add('Uncheck everything')
    $ctx.Add_Opening({
        $pt = $lv.PointToClient([Windows.Forms.Cursor]::Position)
        $hit = $lv.GetItemAt($pt.X, $pt.Y)
        $ctxState.Group = $(if ($hit -and $null -ne $hit.Tag) { $Photos[$hit.Tag].Group } else { $null })
        $on = [bool]$ctxState.Group
        $miCheckGrp.Enabled = $on; $miUncheckGrp.Enabled = $on
        $miCheckGrp.Text   = $(if ($on) { "Check folder '$($ctxState.Group)'" }   else { 'Check this folder' })
        $miUncheckGrp.Text = $(if ($on) { "Uncheck folder '$($ctxState.Group)'" } else { 'Uncheck this folder' })
    })
    $miCheckGrp.Add_Click({   if ($ctxState.Group) { & $setGroupChecked $ctxState.Group $true } })
    $miUncheckGrp.Add_Click({ if ($ctxState.Group) { & $setGroupChecked $ctxState.Group $false } })
    $miCheckAll.Add_Click({   & $setShownChecked $true;  foreach ($p in $Photos) { $state[$p.Path] = $true } })
    $miUncheckAll.Add_Click({ & $setShownChecked $false; foreach ($p in $Photos) { $state[$p.Path] = $false } })
    $lv.ContextMenuStrip = $ctx

    & $populate ''
    Set-Theme $f

    # ---- async thumbnail loader ----
    # A background STA runspace generates thumbnails and enqueues bitmaps; a
    # WinForms timer on the UI thread drains the queue in small batches. The
    # dialog stays fully responsive (scroll/check/filter) while previews load.
    $sync  = [hashtable]::Synchronized(@{ Cancel = $false; Pause = $false; Done = 0 })
    $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $paths = [string[]]@($Photos | ForEach-Object { $_.Path })

    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'      # shell COM thumbnail APIs want STA
    $rs.ThreadOptions  = 'ReuseThread'
    $rs.Open()
    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param($paths, $queue, $sync, $size)
        [System.Threading.Thread]::CurrentThread.Priority = 'BelowNormal'   # never starve the UI thread
        for ($i = 0; $i -lt $paths.Count; $i++) {
            while ($sync.Pause -and -not $sync.Cancel) { Start-Sleep -Milliseconds 200 }
            if ($sync.Cancel) { break }
            $bmp = $null
            try {
                $h = [ShellThumbs]::GetHBitmap($paths[$i], $size)
                if ($h -ne [IntPtr]::Zero) {
                    $raw = [System.Drawing.Image]::FromHbitmap($h)
                    [void][ShellThumbs]::DeleteObject($h)
                    if ($raw.Width -eq $size -and $raw.Height -eq $size) { $bmp = $raw }
                    else {
                        # letterbox to an exact square HERE (background thread) so the
                        # UI-thread ImageList add is a plain copy with no scaling work
                        $bmp = New-Object System.Drawing.Bitmap($size, $size)
                        $g = [System.Drawing.Graphics]::FromImage($bmp)
                        $x = [int](($size - $raw.Width) / 2); $y = [int](($size - $raw.Height) / 2)
                        $g.DrawImage($raw, $x, $y, $raw.Width, $raw.Height)
                        $g.Dispose(); $raw.Dispose()
                    }
                }
            } catch { $bmp = $null }
            $queue.Enqueue([object[]]@($i, $bmp))
        }
    }).AddArgument($paths).AddArgument($queue).AddArgument($sync).AddArgument(96)

    $timer = New-Object Windows.Forms.Timer
    $timer.Interval = 250   # modest cadence; each ImageKey set invalidates only its own tile
    $timer.Add_Tick({
        if ($sync.Pause) { return }
        if ($queue.IsEmpty) {
            if ($sync.Done -ge $Photos.Count) { $timer.Stop(); $lblProg.Text = '' }
            return
        }
        $n = [PhotoThumbBatch]::Drain($queue, $img, $itemByIdx, 24)
        if ($n -gt 0) { $sync.Done += $n }
        if ($sync.Done -ge $Photos.Count) { $timer.Stop(); $lblProg.Text = '' }
        else { $lblProg.Text = "Loading previews... $($sync.Done) / $($Photos.Count)" }
    })
    $chkPause.Add_CheckedChanged({
        $sync.Pause = [bool]$chkPause.Checked
        if ($sync.Pause) { $lblProg.Text = "Previews paused ($($sync.Done) / $($Photos.Count))" }
    })

    $f.Add_Shown({ [void]$ps.BeginInvoke(); $timer.Start() })
    $f.Add_FormClosed({
        $sync.Cancel = $true
        $timer.Stop(); $timer.Dispose()
        $item = $null
        while ($queue.TryDequeue([ref]$item)) {
            if ($item -and $item.Count -ge 2 -and $item[1]) { try { $item[1].Dispose() } catch { } }
        }
        try { $ps.Dispose() } catch { }
        try { $rs.Close(); $rs.Dispose() } catch { }
    })

    if ($f.ShowDialog() -eq 'OK') {
        $sel = foreach ($p in $Photos) { if ($state[$p.Path]) { $p } }
        return @($sel)
    }
    return @($Photos)   # cancelled / closed -> keep everything (safe default)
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
    $form.Text = 'Barebones Backup'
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
    $grpCats.Anchor = 'Top,Left'; $setupBody.Controls.Add($grpCats)
    $lstCat = New-Object Windows.Forms.CheckedListBox; $lstCat.Location = '12,24'
    $lstCat.Size = New-Object Drawing.Size(276, 328); $lstCat.Anchor = 'Top,Left,Right,Bottom'
    $lstCat.CheckOnClick = $false; $lstCat.IntegralHeight = $false; $lstCat.HorizontalScrollbar = $true
    $grpCats.Controls.Add($lstCat)

    $grpDetail = New-Object Windows.Forms.GroupBox; $grpDetail.Text = 'Paths and options'
    $grpDetail.Location = '326,52'; $grpDetail.Size = New-Object Drawing.Size(612, 360)
    $grpDetail.Anchor = 'Top,Left,Right'; $setupBody.Controls.Add($grpDetail)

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

    # photos view (photo-library dirs, scan dirs, extensions, all-users toggle)
    $lblPhotoDirs = New-Object Windows.Forms.Label; $lblPhotoDirs.Text = 'Photo/video library folders (per user; comma-separated):'
    $lblPhotoDirs.Location = '14,46'; $lblPhotoDirs.AutoSize = $true; $grpDetail.Controls.Add($lblPhotoDirs)
    $txtPhotoDirs = New-Object Windows.Forms.TextBox; $txtPhotoDirs.Location = '14,68'
    $txtPhotoDirs.Size = New-Object Drawing.Size(584, 23); $txtPhotoDirs.Anchor = 'Top,Left,Right'; $grpDetail.Controls.Add($txtPhotoDirs)
    $lblScanDirsP = New-Object Windows.Forms.Label; $lblScanDirsP.Text = 'Also scan these folders for matching files (per user; comma-separated):'
    $lblScanDirsP.Location = '14,96'; $lblScanDirsP.AutoSize = $true; $grpDetail.Controls.Add($lblScanDirsP)
    $txtScanDirsP = New-Object Windows.Forms.TextBox; $txtScanDirsP.Location = '14,118'
    $txtScanDirsP.Size = New-Object Drawing.Size(584, 23); $txtScanDirsP.Anchor = 'Top,Left,Right'; $grpDetail.Controls.Add($txtScanDirsP)
    $lblExts = New-Object Windows.Forms.Label; $lblExts.Text = 'File extensions to back up (comma-separated):'
    $lblExts.Location = '14,146'; $lblExts.AutoSize = $true; $grpDetail.Controls.Add($lblExts)
    $txtExts = New-Object Windows.Forms.TextBox; $txtExts.Location = '14,168'
    $txtExts.Size = New-Object Drawing.Size(584, 23); $txtExts.Anchor = 'Top,Left,Right'; $grpDetail.Controls.Add($txtExts)
    $chkAllUsers = New-Object Windows.Forms.CheckBox; $chkAllUsers.Text = 'Include all user profiles on this PC (reading other users needs admin)'
    $chkAllUsers.Location = '14,200'; $chkAllUsers.AutoSize = $true; $grpDetail.Controls.Add($chkAllUsers)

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
    $grpSpecial.Anchor = 'Top,Left,Right'; $setupBody.Controls.Add($grpSpecial)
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
    $chkRestore = New-Object Windows.Forms.CheckBox; $chkRestore.Text = 'Restore wizard'
    $chkRestore.Location = '16,58'; $chkRestore.AutoSize = $true; $grpSpecial.Controls.Add($chkRestore)
    $lblScan = New-Object Windows.Forms.Label; $lblScan.Text = 'Scan folders for portable apps:'
    $lblScan.Location = '160,60'; $lblScan.AutoSize = $true; $grpSpecial.Controls.Add($lblScan)
    $btnScanMng = New-Object Windows.Forms.Button; $btnScanMng.Text = 'Manage...'
    $btnScanMng.Location = '364,56'; $btnScanMng.Size = New-Object Drawing.Size(92, 27); $btnScanMng.Anchor = 'Top,Left'; $grpSpecial.Controls.Add($btnScanMng)
    $txtScan = New-Object Windows.Forms.TextBox; $txtScan.Location = '464,57'; $txtScan.Size = New-Object Drawing.Size(454, 23)
    $txtScan.ReadOnly = $true; $txtScan.Anchor = 'Top,Left,Right'; $grpSpecial.Controls.Add($txtScan)
    $updateScan = { $paths = @(Get-Prop $Manifest 'programScanPaths' @()); $txtScan.Text = if ($paths.Count) { $paths -join '   ;   ' } else { '(none yet - click Manage to add e.g. D:\applications)' } }

    $btnSave = New-Object Windows.Forms.Button; $btnSave.Text = 'Save configuration'; $btnSave.Tag = 'primary'
    $btnSave.Location = '748,522'; $btnSave.Size = New-Object Drawing.Size(190, 34)
    $btnSave.Anchor = 'Top,Right'; $setupBody.Controls.Add($btnSave)
    $lblSaved = New-Object Windows.Forms.Label; $lblSaved.Location = '14,530'; $lblSaved.AutoSize = $true
    $lblSaved.Anchor = 'Top,Left'; $lblSaved.ForeColor = [Drawing.Color]::ForestGreen; $setupBody.Controls.Add($lblSaved)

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
        $isPhotos = ($cat.mode -eq 'photos')
        $showSrc = -not ($isInteractive -or $isPhotos)
        $lblSrc.Visible = $showSrc; $lstSrc.Visible = $showSrc
        $btnAddFolder.Visible = $showSrc; $btnAddFile.Visible = $showSrc
        $btnEditSrc.Visible = $showSrc; $btnRemoveSrc.Visible = $showSrc
        $lblRoot.Visible = $isInteractive; $txtRoot.Visible = $isInteractive; $btnBrowseRoot.Visible = $isInteractive
        $lblPhotoDirs.Visible = $isPhotos; $txtPhotoDirs.Visible = $isPhotos
        $lblScanDirsP.Visible = $isPhotos; $txtScanDirsP.Visible = $isPhotos
        $lblExts.Visible = $isPhotos; $txtExts.Visible = $isPhotos
        $chkAllUsers.Visible = $isPhotos

        if ($isInteractive) { $txtRoot.Text = [string](Get-Prop $cat 'root' '') }
        elseif ($isPhotos) {
            $txtPhotoDirs.Text = ((Get-Prop $cat 'photoDirs' @()) -join ', ')
            $txtScanDirsP.Text = ((Get-Prop $cat 'scanDirs' @()) -join ', ')
            $txtExts.Text      = ((Get-Prop $cat 'extensions' @()) -join ', ')
            $chkAllUsers.Checked = [bool](Get-Prop $cat 'allUsers' $true)
        }
        else { & $refreshSrc }
        $txtExclD.Text = ((Get-Prop $cat 'excludeDirs' @()) -join ', ')
        $txtExclF.Text = ((Get-Prop $cat 'excludeFiles' @()) -join ', ')
        $hasExclF = $showSrc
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
    $txtPhotoDirs.Add_TextChanged({
        if ($script:UISuspend) { return }
        $cat = & $getCat; if ($cat -and $cat.mode -eq 'photos') { Set-Prop $cat 'photoDirs' (& $parseList $txtPhotoDirs.Text) }
    })
    $txtScanDirsP.Add_TextChanged({
        if ($script:UISuspend) { return }
        $cat = & $getCat; if ($cat -and $cat.mode -eq 'photos') { Set-Prop $cat 'scanDirs' (& $parseList $txtScanDirsP.Text) }
    })
    $txtExts.Add_TextChanged({
        if ($script:UISuspend) { return }
        $cat = & $getCat; if ($cat -and $cat.mode -eq 'photos') { Set-Prop $cat 'extensions' (& $parseList $txtExts.Text) }
    })
    $chkAllUsers.Add_CheckedChanged({
        if ($script:UISuspend) { return }
        $cat = & $getCat; if ($cat -and $cat.mode -eq 'photos') { Set-Prop $cat 'allUsers' ([bool]$chkAllUsers.Checked) }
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
    $chkRestore.Add_CheckedChanged({ if (-not $script:UISuspend) { Set-Prop $Manifest.specialTasks 'restoreScript' ([bool]$chkRestore.Checked) } })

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
        $script:PhotoPicker = { param($photos) Show-PhotoPickerDialog $photos }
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
    $chkRestore.Checked  = [bool](Get-Prop $st 'restoreScript' $false)
    & $updateScan
    & $refreshCatList
    if ($lstCat.Items.Count -gt 0) { $lstCat.SelectedIndex = 0 }
    $script:UISuspend = $false
    & $refreshDetail

    Set-Theme $form
    [void]$form.ShowDialog()
}

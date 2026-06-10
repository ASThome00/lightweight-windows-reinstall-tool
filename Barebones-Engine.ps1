<#
    Barebones-Engine.ps1 - shared backup engine for Barebones Backup.
    Dot-sourced by the launcher; drives both the console flow and the WinForms GUI.
    Defines no top-level run logic (nothing executes on dot-source).

    Front-ends customize behavior via these script-scoped hooks:
      $script:LogSink          scriptblock param($text,$level)  -> receives all output
      $script:ItemPicker       scriptblock param($items,$title) -> returns selected items
      $script:AllowConsoleInput [bool]  -> when $false, never Read-Host (GUI mode)
#>

$ErrorActionPreference = 'Stop'
# robocopy/netsh/winget use non-zero exit codes for success; don't let PS 7.4+ throw on them.
$PSNativeCommandUseErrorActionPreference = $false

$script:Results          = New-Object System.Collections.Generic.List[object]
$script:Checklist        = New-Object System.Collections.Generic.List[string]
$script:DryRun           = $false
$script:LogSink          = $null
$script:ItemPicker       = $null
$script:ProgramPicker    = $null
$script:PhotoPicker      = $null
$script:AllowConsoleInput = $true

# ---------------------------------------------------------------------------
# Output (routed through a sink so the GUI can capture it)
# ---------------------------------------------------------------------------
function Emit([string]$text, [string]$level = 'info') {
    if ($script:LogSink) { & $script:LogSink $text $level; return }
    switch ($level) {
        'section' { Write-Host "`n==== $text ====" -ForegroundColor Cyan }
        'head'    { Write-Host $text -ForegroundColor Magenta }
        'ok'      { Write-Host "  [ok]   $text" -ForegroundColor Green }
        'skip'    { Write-Host "  [skip] $text" -ForegroundColor DarkYellow }
        'warn'    { Write-Host "  [warn] $text" -ForegroundColor Yellow }
        'err'     { Write-Host "  [ERR]  $text" -ForegroundColor Red }
        default   { Write-Host "  $text" -ForegroundColor Gray }
    }
}
function Write-Section($t) { Emit $t 'section' }
function Write-Head($t)    { Emit $t 'head' }
function Write-Info($t)    { Emit $t 'info' }
function Write-Ok($t)      { Emit $t 'ok' }
function Write-Skip($t)    { Emit $t 'skip' }
function Write-Warn2($t)   { Emit $t 'warn' }
function Write-Err2($t)    { Emit $t 'err' }

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
function Format-Size([long]$bytes) {
    if ($bytes -lt 1KB) { return "$bytes B" }
    if ($bytes -lt 1MB) { return ('{0:N1} KB' -f ($bytes / 1KB)) }
    if ($bytes -lt 1GB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    return ('{0:N2} GB' -f ($bytes / 1GB))
}

function Expand-Path([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $p }
    return [Environment]::ExpandEnvironmentVariables($p)
}

function Measure-PathSize([string]$p) {
    try {
        if (-not (Test-Path -LiteralPath $p)) { return [int64]0 }
        if (Test-Path -LiteralPath $p -PathType Leaf) { return [int64](Get-Item -LiteralPath $p).Length }
        $sum = Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue |
               Measure-Object -Property Length -Sum
        if ($sum.Sum) { return [int64]$sum.Sum } else { return [int64]0 }
    } catch { return [int64]0 }
}

function Add-Result($category, $item, $source, $dest, $status, $bytes, $note, $kind = '') {
    $script:Results.Add([pscustomobject]@{
        Category = $category; Item = $item; Source = $source
        Dest = $dest; Status = $status; Bytes = [int64]$bytes; Note = $note
        Kind = $kind   # 'File' | 'Dir' | '' - lets the restore wizard copy files back correctly
    })
}

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]$id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-Prop($obj, [string]$name, $default = $null) {
    if ($obj -and $obj.PSObject.Properties[$name]) { return $obj.$name }
    return $default
}

# ---------------------------------------------------------------------------
# Manifest load / save
# ---------------------------------------------------------------------------
function Read-Manifest([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { throw "Manifest not found: $path" }
    return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
}

function Save-Manifest($manifest, [string]$path) {
    $manifest | ConvertTo-Json -Depth 8 | Out-File -FilePath $path -Encoding utf8
}

# ---------------------------------------------------------------------------
# Copy helpers (robocopy for trees, Copy-Item for single files)
# ---------------------------------------------------------------------------
function Copy-Tree {
    param([string]$Source, [string]$Dest, [string[]]$ExcludeDirs, [string[]]$ExcludeFiles)
    $roboArgs = @($Source, $Dest, '/E', '/R:1', '/W:1', '/NP', '/NFL', '/NDL', '/NJH', '/XJ', '/MT:8')
    if ($ExcludeDirs)  { $roboArgs += '/XD'; $roboArgs += $ExcludeDirs }
    if ($ExcludeFiles) { $roboArgs += '/XF'; $roboArgs += $ExcludeFiles }
    if ($script:DryRun) { $roboArgs += '/L' }
    & robocopy @roboArgs | Out-Null
    return ($LASTEXITCODE -lt 8)   # robocopy: 0-7 are success, >=8 is failure
}

function Copy-SingleFile {
    param([string]$Source, [string]$DestDir)
    if ($script:DryRun) { return $true }
    if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
    Copy-Item -LiteralPath $Source -Destination $DestDir -Force
    return $true
}

function Invoke-CopySource {
    param([string]$Category, [string]$Source, [string]$DestDir, [string[]]$ExcludeDirs, [string[]]$ExcludeFiles)
    if (-not (Test-Path -LiteralPath $Source)) {
        Write-Skip "missing: $Source"
        Add-Result $Category (Split-Path $Source -Leaf) $Source $DestDir 'Missing' 0 'path not found'
        return [int64]0
    }
    $isDir = Test-Path -LiteralPath $Source -PathType Container
    try {
        if ($isDir) {
            $ok = Copy-Tree -Source $Source -Dest $DestDir -ExcludeDirs $ExcludeDirs -ExcludeFiles $ExcludeFiles
            $bytes = if ($script:DryRun) { Measure-PathSize $Source } else { Measure-PathSize $DestDir }
        } else {
            $ok = Copy-SingleFile -Source $Source -DestDir $DestDir
            $bytes = Measure-PathSize $Source
        }
        if ($ok) {
            $tag = if ($script:DryRun) { 'DryRun' } else { 'Copied' }
            Write-Ok ("{0,-9} {1}" -f (Format-Size $bytes), $Source)
            Add-Result $Category (Split-Path $Source -Leaf) $Source $DestDir $tag $bytes '' $(if ($isDir) { 'Dir' } else { 'File' })
            return $bytes
        }
        Write-Err2 "robocopy reported failure: $Source"
        Add-Result $Category (Split-Path $Source -Leaf) $Source $DestDir 'Error' 0 'robocopy >= 8'
        return [int64]0
    } catch {
        Write-Err2 "$Source -> $($_.Exception.Message)"
        Add-Result $Category (Split-Path $Source -Leaf) $Source $DestDir 'Error' 0 $_.Exception.Message
        return [int64]0
    }
}

function Copy-ConfiguredSources($catId, $sources, $stagingRoot, [string[]]$exD, [string[]]$exF) {
    foreach ($s in $sources) {
        $src  = Expand-Path $s.path
        $dest = Join-Path $stagingRoot $s.into
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            [void](Invoke-CopySource -Category $catId -Source $src -DestDir $dest)
        } else {
            [void](Invoke-CopySource -Category $catId -Source $src -DestDir $dest -ExcludeDirs $exD -ExcludeFiles $exF)
        }
    }
}

# ---------------------------------------------------------------------------
# Interactive selection (GUI picker hook, else Out-GridView, else console)
# ---------------------------------------------------------------------------
function Convert-Selection {
    param([string]$Spec, [int]$Max)
    $Spec = ($Spec | Out-String).Trim()
    if ($Spec -eq '' -or $Spec -ieq 'none') { return @() }
    if ($Spec -ieq 'all') { return @(1..$Max) }
    $set = New-Object System.Collections.Generic.HashSet[int]
    foreach ($tok in ($Spec -split '[,\s]+')) {
        if ($tok -eq '') { continue }
        if ($tok -match '^(\d+)-(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            for ($i = $a; $i -le $b; $i++) { if ($i -ge 1 -and $i -le $Max) { [void]$set.Add($i) } }
        } elseif ($tok -match '^\d+$') {
            $i = [int]$tok; if ($i -ge 1 -and $i -le $Max) { [void]$set.Add($i) }
        }
    }
    return @($set | Sort-Object)
}

function Select-Items {
    param([object[]]$Items, [string]$Title)
    if (-not $Items -or $Items.Count -eq 0) { return @() }
    if ($script:ItemPicker) { return @(& $script:ItemPicker $Items $Title) }

    $grid = Get-Command Out-GridView -ErrorAction SilentlyContinue
    if ($grid) {
        try {
            $picked = $Items | Select-Object Name, Type, SizeText, FullName |
                      Out-GridView -Title "$Title  (Ctrl/Shift-click to multi-select, then OK)" -PassThru
            if ($null -ne $picked) {
                $names = @($picked | ForEach-Object { $_.FullName })
                return @($Items | Where-Object { $names -contains $_.FullName })
            }
            return @()
        } catch { Write-Warn2 "Out-GridView unavailable, using console selector." }
    }
    if (-not $script:AllowConsoleInput) { return @() }

    Write-Host ""
    Write-Host "  $Title" -ForegroundColor White
    for ($i = 0; $i -lt $Items.Count; $i++) {
        '    {0,3}) [{1}] {2,-10} {3}' -f ($i + 1), $Items[$i].Type, $Items[$i].SizeText, $Items[$i].Name | Write-Host
    }
    Write-Host "  Enter numbers to KEEP (e.g. 1,3,5-7), 'all', or 'none':" -ForegroundColor White
    $spec = Read-Host '  selection'
    $idx = Convert-Selection -Spec $spec -Max $Items.Count
    return @($idx | ForEach-Object { $Items[$_ - 1] })
}

function Get-PickItems {
    param([string]$Root, [string[]]$ExcludeDirs)
    $children = Get-ChildItem -LiteralPath $Root -Force -ErrorAction SilentlyContinue
    $items = foreach ($c in $children) {
        if ($c.PSIsContainer -and $ExcludeDirs -and ($ExcludeDirs -contains $c.Name)) { continue }
        $size = Measure-PathSize $c.FullName
        [pscustomobject]@{
            Name = $c.Name
            Type = if ($c.PSIsContainer) { 'DIR ' } else { 'FILE' }
            Size = $size
            SizeText = (Format-Size $size)
            FullName = $c.FullName
            IsDir = [bool]$c.PSIsContainer
        }
    }
    return @($items | Sort-Object -Property @{e='IsDir';Descending=$true}, Name)
}

# ---------------------------------------------------------------------------
# Special handlers
# ---------------------------------------------------------------------------
function Invoke-WifiExport($destRoot, [bool]$isAdmin) {
    Write-Section "Wi-Fi profiles"
    $dir = Join-Path $destRoot 'Credentials\WiFiProfiles'
    if ($script:DryRun) { Write-Info "[dry-run] would export Wi-Fi profiles to $dir"; return }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        if ($isAdmin) {
            & netsh wlan export profile 'key=clear' "folder=$dir" | Out-Null
            Write-Ok "Exported Wi-Fi profiles WITH passwords (key=clear)."
        } else {
            & netsh wlan export profile "folder=$dir" | Out-Null
            Write-Warn2 "Not admin: exported profiles WITHOUT clear passwords. Re-run as admin for keys."
            $script:Checklist.Add("Re-run as Administrator to capture Wi-Fi passwords (netsh wlan export profile key=clear).")
        }
        Add-Result 'WiFi' 'profiles' 'netsh wlan' $dir 'Copied' (Measure-PathSize $dir) ''
    } catch { Write-Err2 "Wi-Fi export failed: $($_.Exception.Message)" }
    $script:Checklist.Add("Restore Wi-Fi: for each XML in Credentials\WiFiProfiles run  netsh wlan add profile filename=`"<file>`"")
}

function Invoke-CredentialList($destRoot) {
    Write-Section "Credential Manager (names only)"
    $dir = Join-Path $destRoot 'Credentials'
    $file = Join-Path $dir 'CredentialManager-targets.txt'
    if ($script:DryRun) { Write-Info "[dry-run] would write credential target list to $file"; return }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        & cmdkey /list 2>&1 | Out-File -FilePath $file -Encoding utf8
        Write-Ok "Saved Credential Manager target names (passwords are NOT exportable - DPAPI)."
        Add-Result 'Credentials' 'cmdkey-list' 'cmdkey /list' $file 'Copied' (Measure-PathSize $file) 'names only'
    } catch { Write-Err2 "cmdkey list failed: $($_.Exception.Message)" }
    $script:Checklist.Add("Credential Manager passwords cannot be migrated (DPAPI). Re-enter them after reinstall; see Credentials\CredentialManager-targets.txt.")
}

function Invoke-AppInventory($destRoot, [bool]$doWinget, [bool]$doChoco) {
    Write-Section "Installed-app inventory"
    $dir = Join-Path $destRoot 'AppInventory'
    if (-not $script:DryRun) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    if ($doWinget -and (Get-Command winget -ErrorAction SilentlyContinue)) {
        $f = Join-Path $dir 'winget-packages.json'
        if ($script:DryRun) { Write-Info "[dry-run] would run: winget export -> $f" }
        else {
            try {
                & winget export -o $f --accept-source-agreements 2>&1 | Out-Null
                Write-Ok "winget package list saved."
                Add-Result 'AppInventory' 'winget' 'winget export' $f 'Copied' (Measure-PathSize $f) ''
                $script:Checklist.Add("Reinstall apps:  winget import -i AppInventory\winget-packages.json --accept-package-agreements --accept-source-agreements")
            } catch { Write-Err2 "winget export failed: $($_.Exception.Message)" }
        }
    } else { Write-Skip "winget not found - skipping app export." }

    if ($doChoco -and (Get-Command choco -ErrorAction SilentlyContinue)) {
        $f = Join-Path $dir 'choco-packages.txt'
        if ($script:DryRun) { Write-Info "[dry-run] would run: choco list -> $f" }
        else {
            try {
                # Chocolatey 2.x removed --local-only (local is now the default); 0.x/1.x needs it.
                $localOnly = @()
                try {
                    $cv = [string](& choco --version 2>$null | Select-Object -First 1)
                    if ($cv -match '^[01]\.') { $localOnly = @('--local-only') }
                } catch { }
                & choco list @localOnly -r 2>&1 | Out-File -FilePath $f -Encoding utf8
                Write-Ok "Chocolatey package list saved."
                Add-Result 'AppInventory' 'choco' 'choco list' $f 'Copied' (Measure-PathSize $f) ''
            } catch { Write-Skip "choco list failed - skipping." }
        }
    }
}

# Coarse classification for the picker. System is checked first (highest priority),
# then Development, Games, Media, Productivity; anything else is Other.
function Get-ProgramCategory([string]$name, [string]$publisher, [string]$context = '') {
    # Steam games rarely have "steam" in their name, but the registry entry gives
    # them away: key "Steam App <id>", uninstall "steam://uninstall/<id>", or an
    # install path under "steamapps\common". Route any of those straight to Games.
    if ($context -match '(?i)(steamapps|steam://|\bsteam app \d)') { return 'Games' }
    $t = "$name $publisher"
    $sys = '(?i)(visual c\+\+|redistributable|\.net framework|\.net runtime|\.net sdk|\.net core|\.net\b|directx|webview2|vulkan|windows sdk|software development kit|windows app sdk|msxml|asp\.net|desktop runtime|runtime library|\bdriver\b|realtek|nvidia|intel\(r\)|amd (chipset|software)|update health tools|microsoft edge update|gameinput|hevc|av1 video|vp9 video|visual studio installer)'
    if ($t -match $sys) { return 'System' }
    $dev = '(?i)(visual studio|vs ?code|jetbrains|intellij|pycharm|webstorm|clion|rider|goland|datagrip|android studio|\bgit\b|github|gitkraken|sourcetree|sublime text|notepad\+\+|\bvim\b|neovim|putty|winscp|windows terminal|cmake|mingw|msys2|\bwsl\b|dbeaver|\bssms\b|sql server management|mysql workbench|postgresql|pgadmin|mongodb|docker|postman|insomnia|node\.?js|python|anaconda|miniconda|rustup|golang|\bperl\b|\bphp\b|unity|unreal engine|godot|openjdk|\bjdk\b|virtualbox|vmware|vagrant|wireshark|fiddler|terraform|hashicorp|arduino|platformio|\bllvm\b)'
    if ($t -match $dev) { return 'Development' }
    $games = '(?i)(steam|epic games|gog galaxy|ubisoft connect|uplay|\bea app\b|ea desktop|\borigin\b|battle\.net|blizzard|riot games|league of legends|valorant|rockstar games|\bxbox\b|minecraft|mojang|roblox|genshin|hoyoplay|mihoyo|cognosphere|playnite|itch|geforce now|\bvalve\b)'
    if ($t -match $games) { return 'Games' }
    $media = '(?i)(spotify|\bvlc\b|itunes|foobar2000|audacity|\bobs\b|obs studio|\bplex\b|\bkodi\b|winamp|potplayer|media player classic|mpc-hc|handbrake|davinci resolve|premiere|after effects|photoshop|lightroom|illustrator|\bgimp\b|paint\.net|krita|inkscape|blender|capcut|shotcut|camtasia|musicbee|deezer|tidal|netflix|ffmpeg|k-lite|codec|voicemeeter|equalizer apo|reaper|fl studio|ableton)'
    if ($t -match $media) { return 'Media' }
    $prod = '(?i)(microsoft office|office 365|\bword\b|excel|powerpoint|outlook|onenote|onedrive|microsoft teams|\bteams\b|slack|\bzoom\b|discord|telegram|whatsapp|signal|skype|notion|obsidian|evernote|todoist|trello|libreoffice|openoffice|acrobat|foxit|sumatrapdf|\bpdf\b|7-zip|winrar|winzip|peazip|dropbox|google drive|google chrome|mozilla firefox|microsoft edge|\bbrave\b|\bopera\b|vivaldi|thunderbird|mailbird|sticky notes|bitwarden|1password|keepass|lastpass|nordvpn|expressvpn|protonvpn)'
    if ($t -match $prod) { return 'Productivity' }
    return 'Other'
}

# Enumerate installed programs from the registry uninstall keys (NOT their files).
# Returns: Name, Version, Publisher, Link, IconPath, Scope, Category.
function Get-InstalledPrograms {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $raw = foreach ($k in $keys) {
        Get-ItemProperty -Path $k -ErrorAction SilentlyContinue | ForEach-Object {
            $p = $_
            if (-not $p.DisplayName) { return }
            if ($p.SystemComponent -eq 1) { return }
            if ($p.ParentKeyName) { return }                  # component/update of a parent app
            if ($p.ReleaseType -and $p.ReleaseType -match 'Update|Hotfix') { return }
            if ($p.DisplayName -match '^(KB\d{6,}|Update for|Security Update|Hotfix)') { return }
            $link = @($p.URLInfoAbout, $p.HelpLink, $p.URLUpdateInfo |
                     Where-Object { $_ -and $_ -match '^https?://' } | Select-Object -First 1)
            [pscustomobject]@{
                Name      = ([string]$p.DisplayName).Trim()
                Version   = [string]$p.DisplayVersion
                Publisher = [string]$p.Publisher
                Link      = [string]($link | Select-Object -First 1)
                IconPath  = [string]$p.DisplayIcon
                Path      = [string]$p.InstallLocation
                Scope     = if ($k -like 'HKCU*') { 'user' } else { 'machine' }
                Category  = Get-ProgramCategory ([string]$p.DisplayName) ([string]$p.Publisher) "$($p.PSChildName) $($p.UninstallString) $($p.InstallLocation)"
            }
        }
    }
    # de-dupe by name, preferring the entry that has a link / icon (hashtable; no Sort surprises)
    $seen = @{}
    foreach ($item in $raw) {
        $key = ([string]$item.Name).ToLower()
        if (-not $key) { continue }
        if (-not $seen.ContainsKey($key)) { $seen[$key] = $item }
        else {
            $sNew = ([int][bool]$item.Link) * 2 + ([int][bool]$item.IconPath)
            $sOld = ([int][bool]$seen[$key].Link) * 2 + ([int][bool]$seen[$key].IconPath)
            if ($sNew -gt $sOld) { $seen[$key] = $item }
        }
    }
    return @($seen.Values | Sort-Object Name)
}

# Scan user-specified folders (e.g. D:\applications) for portable / unregistered
# apps that have no uninstall entry. Picks one representative .exe per immediate
# subfolder, plus any .exe sitting directly in the scan root.
function Get-PortablePrograms([string[]]$scanPaths) {
    if (-not $scanPaths) { return @() }
    $skip = '(?i)(unins|uninstall|setup|update|crash|vc_?redist|dxsetup|dotnet|redist|helper|service|daemon|notification|report)'
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($raw in $scanPaths) {
        $root = Expand-Path $raw
        if ([string]::IsNullOrWhiteSpace($root) -or -not (Test-Path -LiteralPath $root)) { continue }
        try {
            foreach ($dir in (Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
                try {
                    $exes = @(Get-ChildItem -LiteralPath $dir.FullName -Filter *.exe -File -Recurse -Depth 2 -Force -ErrorAction SilentlyContinue |
                              Where-Object { $_.BaseName -notmatch $skip })
                    if ($exes.Count -eq 0) { continue }
                    $main = $exes | Where-Object { $_.BaseName -ieq $dir.Name } | Select-Object -First 1
                    if (-not $main) { $main = $exes | Sort-Object -Property Length -Descending | Select-Object -First 1 }
                    $out.Add([pscustomobject]@{
                        Name = [string]$dir.Name; Version = ''; Publisher = 'Portable'; Link = ''
                        IconPath = [string]$main.FullName; Path = [string]$dir.FullName; Scope = 'portable'
                        Category = (Get-ProgramCategory ("{0} {1}" -f $dir.Name, $main.BaseName) '' ([string]$main.FullName))
                    })
                } catch { Write-Skip ("scan skipped {0}: {1}" -f $dir.FullName, $_.Exception.Message) }
            }
            foreach ($exe in @(Get-ChildItem -LiteralPath $root -Filter *.exe -File -Force -ErrorAction SilentlyContinue |
                               Where-Object { $_.BaseName -notmatch $skip })) {
                $out.Add([pscustomobject]@{
                    Name = [string]$exe.BaseName; Version = ''; Publisher = 'Portable'; Link = ''
                    IconPath = [string]$exe.FullName; Path = [string]$root; Scope = 'portable'
                    Category = (Get-ProgramCategory ([string]$exe.BaseName) '' ([string]$exe.FullName))
                })
            }
        } catch { Write-Warn2 ("scan folder '{0}' failed: {1}" -f $root, $_.Exception.Message) }
    }
    return $out.ToArray()
}

function Select-ProgramsConsole($progs) {
    $order = @{ Games = 0; Productivity = 1; Media = 2; Development = 3; Other = 4; System = 5 }
    $progs = @($progs | Sort-Object @{ e = { $order[$_.Category] } }, Name)
    Write-Host ""
    for ($i = 0; $i -lt $progs.Count; $i++) {
        '    {0,3}) [{1,-12}] {2}' -f ($i + 1), $progs[$i].Category, $progs[$i].Name | Write-Host
    }
    Write-Host "  Enter numbers to KEEP (e.g. 1,3,5-7), 'all', or 'none'." -ForegroundColor White
    Write-Host "  Blank = everything except System (recommended)." -ForegroundColor White
    $spec = Read-Host '  selection'
    if ([string]::IsNullOrWhiteSpace($spec)) { return @($progs | Where-Object { $_.Category -ne 'System' }) }
    if ($spec -ieq 'all')  { return @($progs) }
    if ($spec -ieq 'none') { return @() }
    $idx = Convert-Selection -Spec $spec -Max $progs.Count
    return @($idx | ForEach-Object { $progs[$_ - 1] })
}

# Record a user-selected list of installed programs (name + link only; no files).
function Invoke-ProgramInventory($destRoot, [string[]]$scanPaths) {
    Write-Section "Installed programs (reinstall list)"
    $progs = @(); $portable = @()
    try { $progs = @(Get-InstalledPrograms) } catch { Write-Warn2 ("registry list failed: {0}" -f $_.Exception.Message) }
    try { $portable = @(Get-PortablePrograms $scanPaths) } catch { Write-Warn2 ("portable scan failed: {0}" -f $_.Exception.Message) }
    Write-Info ("registry: {0}   portable: {1}" -f $progs.Count, $portable.Count)
    try {
        $seen = @{}; $merged = New-Object System.Collections.Generic.List[object]
        foreach ($pr in @($progs + $portable)) {
            $key = ([string]$pr.Name).ToLower()
            if ($key -and -not $seen.ContainsKey($key)) { $seen[$key] = $true; [void]$merged.Add($pr) }
        }
        $progs = @($merged | Sort-Object Name)
    } catch { Write-Warn2 ("merge failed: {0}" -f $_.Exception.Message); $progs = @(@($progs) + @($portable)) }
    if ($progs.Count -eq 0) { Write-Skip "No installed programs detected."; return }
    Write-Info ("{0} programs total." -f $progs.Count)

    # Always show the picker (even on dry run) so you can preview/select; only the
    # writing of files is suppressed when DryRun is set.
    try {
        if     ($script:ProgramPicker)    { $selected = @(& $script:ProgramPicker $progs) }
        elseif ($script:AllowConsoleInput){ $selected = @(Select-ProgramsConsole $progs) }
        else                              { $selected = @($progs) }
    } catch { Write-Err2 ("program picker failed: {0}" -f $_.Exception.Message); $selected = @() }
    if (-not $selected -or $selected.Count -eq 0) { Write-Skip "No programs selected."; return }

    if ($script:DryRun) {
        Write-Info ("[dry-run] would record {0} programs (name + link); no files written." -f $selected.Count)
        Add-Result 'Programs' 'installed-list' 'registry uninstall keys' '(dry-run)' 'DryRun' 0 ("{0} programs selected" -f $selected.Count)
        return
    }

    $dir = Join-Path $destRoot 'AppInventory'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $clean = $selected | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; Category = $_.Category; Version = $_.Version; Publisher = $_.Publisher; Link = $_.Link; Path = (Get-Prop $_ 'Path' '') }
    }
    $clean | ConvertTo-Json -Depth 4 | Out-File (Join-Path $dir 'installed-programs.json') -Encoding utf8

    $md = New-Object System.Text.StringBuilder
    [void]$md.AppendLine("# Installed programs to reinstall"); [void]$md.AppendLine("")
    [void]$md.AppendLine("| Program | Publisher | Version | Link / source path |")
    [void]$md.AppendLine("|---|---|---|---|")
    foreach ($p in ($clean | Sort-Object Name)) {
        $nm = ($p.Name -replace '\|', '/'); $pub = ($p.Publisher -replace '\|', '/')
        $src = if ($p.Link) { $p.Link } else { ([string]$p.Path -replace '\|', '/') }
        [void]$md.AppendLine(("| {0} | {1} | {2} | {3} |" -f $nm, $pub, $p.Version, $src))
    }
    $md.ToString() | Out-File (Join-Path $dir 'installed-programs.md') -Encoding utf8

    Write-Ok ("Recorded {0} programs to AppInventory\installed-programs.(json|md)" -f $clean.Count)
    Add-Result 'Programs' 'installed-list' 'registry uninstall keys' (Join-Path $dir 'installed-programs.json') 'Copied' 0 ("{0} programs" -f $clean.Count)
    $script:Checklist.Add("Reinstall programs from AppInventory\installed-programs.md (name + link). winget-packages.json covers winget-managed ones.")
}

function Invoke-CopyRestoreScript($destRoot) {
    Write-Section "Restore script"
    $scriptSrc = Join-Path $PSScriptRoot 'Restore-BarebonesBackup.ps1'
    $cmdSrc    = Join-Path $PSScriptRoot 'Run-Restore.cmd'
    if (-not (Test-Path -LiteralPath $scriptSrc)) {
        Write-Warn2 "Restore-BarebonesBackup.ps1 not found next to engine - skipping."
        return
    }
    if ($script:DryRun) { Write-Info "[dry-run] would copy restore script to $destRoot"; return }
    try {
        Copy-Item -LiteralPath $scriptSrc -Destination $destRoot -Force
        Write-Ok "Restore-BarebonesBackup.ps1 copied."
        if (Test-Path -LiteralPath $cmdSrc) {
            Copy-Item -LiteralPath $cmdSrc -Destination $destRoot -Force
            Write-Ok "Run-Restore.cmd copied."
        }
        Add-Result 'RestoreScript' 'Restore-BarebonesBackup.ps1' $scriptSrc $destRoot 'Copied' 0 ''
    } catch {
        Write-Err2 "Copy restore script failed: $($_.Exception.Message)"
    }
}

function Test-GitRepos($sources) {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Skip "git not found - skipping dirty/unpushed check."; return }
    Write-Section "Git status check (dev projects)"
    foreach ($src in $sources) {
        $root = Expand-Path $src.path
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $gitDirs = Get-ChildItem -LiteralPath $root -Recurse -Directory -Force -Filter '.git' -Depth 4 -ErrorAction SilentlyContinue
        foreach ($g in $gitDirs) {
            $repo = Split-Path $g.FullName -Parent
            try {
                $dirty    = & git -C $repo status --porcelain 2>$null
                $unpushed = & git -C $repo log --branches --not --remotes --oneline 2>$null
                $flags = @()
                if ($dirty)    { $flags += 'uncommitted' }
                if ($unpushed) { $flags += 'unpushed' }
                if ($flags.Count -gt 0) {
                    Write-Warn2 ("{0}  ({1})" -f $repo, ($flags -join ', '))
                    $script:Checklist.Add("git: '$repo' has $($flags -join ' + ') changes - commit/push before wiping (file copy is in DevProjects as backup).")
                }
            } catch { }
        }
    }
    Write-Info "Repos with no uncommitted/unpushed work are safe (already on a remote)."
}

# ---------------------------------------------------------------------------
# Category processing
# ---------------------------------------------------------------------------
function Invoke-AutoCategory($cat, $stagingRoot) {
    Write-Section $cat.label
    Copy-ConfiguredSources $cat.id $cat.sources $stagingRoot @(Get-Prop $cat 'excludeDirs' @()) @(Get-Prop $cat 'excludeFiles' @())
    if (Get-Prop $cat 'warnGitDirty' $false) { Test-GitRepos $cat.sources }
}

function Invoke-InteractiveCategory($cat, $stagingRoot) {
    Write-Section $cat.label
    $root = Expand-Path $cat.root
    if (-not (Test-Path -LiteralPath $root)) { Write-Skip "root missing: $root"; return }
    $exD = @(Get-Prop $cat 'excludeDirs' @())
    $items = Get-PickItems -Root $root -ExcludeDirs $exD
    if (-not $items -or $items.Count -eq 0) { Write-Info "nothing in $root"; return }
    Write-Info ("Found {0} items in {1}" -f $items.Count, $root)
    $picked = Select-Items -Items $items -Title $cat.label
    if (-not $picked -or $picked.Count -eq 0) { Write-Skip "nothing selected."; return }
    foreach ($p in $picked) {
        if ($p.IsDir) {
            $destDir = Join-Path (Join-Path $stagingRoot $cat.into) $p.Name
            [void](Invoke-CopySource -Category $cat.id -Source $p.FullName -DestDir $destDir)
        } else {
            [void](Invoke-CopySource -Category $cat.id -Source $p.FullName -DestDir (Join-Path $stagingRoot $cat.into))
        }
    }
}

function Invoke-CustomCategory($cat, $stagingRoot) {
    Write-Section $cat.label
    $sources = @(Get-Prop $cat 'sources' @())
    if ($sources.Count -gt 0) { Copy-ConfiguredSources $cat.id $sources $stagingRoot @() @() }

    if ($script:AllowConsoleInput) {
        Write-Info "Paste a file/folder path and press Enter. Blank line when done."
        while ($true) {
            $line = (Read-Host "  path").Trim('"').Trim()
            if ([string]::IsNullOrWhiteSpace($line)) { break }
            $src = Expand-Path $line
            if (-not (Test-Path -LiteralPath $src)) { Write-Skip "not found: $src"; continue }
            $leaf = Split-Path $src -Leaf
            if (Test-Path -LiteralPath $src -PathType Container) {
                [void](Invoke-CopySource -Category $cat.id -Source $src -DestDir (Join-Path (Join-Path $stagingRoot $cat.into) $leaf))
            } else {
                [void](Invoke-CopySource -Category $cat.id -Source $src -DestDir (Join-Path $stagingRoot $cat.into))
            }
        }
    } elseif ($sources.Count -eq 0) {
        Write-Info "No custom paths configured."
    }
}

# Enumerate photo files for the photos category. Returns objects:
#   Path, Length, SrcRoot, DestBase (top-level dest bucket), DestRel (relative
#   dest path incl. filename), Group (folder label used by the picker).
function Get-PhotoCandidates($cat) {
    $exts = @(Get-Prop $cat 'extensions' @('jpg','jpeg','png','gif','bmp','tif','tiff','heic','heif','webp','dng','raw','cr2','cr3','nef','arw','orf','rw2','mp4','mov','avi','mkv','wmv','m4v','mpg','mpeg','3gp','webm','mts','m2ts'))
    $extSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $exts) { [void]$extSet.Add('.' + ([string]$e -replace '^[\*\.]+', '')) }
    $photoDirs = @(Get-Prop $cat 'photoDirs' @('Pictures','Videos'))
    $scanDirs  = @(Get-Prop $cat 'scanDirs'  @('Desktop','Documents','Downloads'))
    $exD  = @(Get-Prop $cat 'excludeDirs' @())
    $into = Get-Prop $cat 'into' 'Photos'

    $profiles = @()
    if (Get-Prop $cat 'allUsers' $true) {
        $usersRoot = Join-Path $env:SystemDrive 'Users'
        foreach ($d in @(Get-ChildItem -LiteralPath $usersRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($d.Name -in @('Default','Default User','All Users','WDAGUtilityAccount','defaultuser0')) { continue }
            if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }   # junctions
            $profiles += $d.FullName
        }
        if ($profiles.Count -gt 1 -and -not (Test-Admin)) {
            Write-Warn2 "Not admin - other users' folders are likely unreadable and will be skipped."
        }
    }
    if ($profiles.Count -eq 0) { $profiles = @($env:USERPROFILE) }

    $list = New-Object System.Collections.Generic.List[object]
    foreach ($prof in $profiles) {
        $user = Split-Path $prof -Leaf
        foreach ($entry in @($photoDirs + $scanDirs)) {
            $src = Join-Path $prof $entry
            if (-not (Test-Path -LiteralPath $src)) { continue }
            $destBase = '{0}\{1}\{2}' -f $into, $user, ([string]$entry -replace '[\\/]+', '-')
            foreach ($file in @(Get-ChildItem -LiteralPath $src -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                if (-not $extSet.Contains($file.Extension)) { continue }
                $rel = $file.FullName.Substring($src.Length).TrimStart('\')
                $relDir = Split-Path $rel -Parent
                if ($exD.Count -gt 0 -and $relDir) {
                    $hit = $false
                    foreach ($seg in $relDir.Split('\')) { if ($exD -contains $seg) { $hit = $true; break } }
                    if ($hit) { continue }
                }
                $list.Add([pscustomobject]@{
                    Path     = $file.FullName
                    Length   = [int64]$file.Length
                    SrcRoot  = $src
                    DestBase = $destBase
                    DestRel  = (Join-Path $destBase $rel)
                    Group    = $(if ($relDir) { '{0}\{1}\{2}' -f $user, $entry, $relDir } else { '{0}\{1}' -f $user, $entry })
                })
            }
        }
    }
    return $list.ToArray()
}

# Photos category: enumerate photo files across user profiles, let the user
# pick which to keep (via the $script:PhotoPicker hook - the GUI shows a
# thumbnail grid; console keeps everything), then copy with robocopy.
# Layout: <staging>\<into>\<user>\<folder>\...
function Invoke-PhotoCategory($cat, $stagingRoot) {
    Write-Section $cat.label
    $into = Get-Prop $cat 'into' 'Photos'
    $cands = @(Get-PhotoCandidates $cat)
    if ($cands.Count -eq 0) { Write-Skip "no photo/video files found."; return }
    $totalBytes = ($cands | Measure-Object -Property Length -Sum).Sum; if (-not $totalBytes) { $totalBytes = 0 }
    Write-Info ("Found {0} photo/video files ({1})." -f $cands.Count, (Format-Size $totalBytes))

    $selected = $cands
    if ($script:PhotoPicker) {
        try { $selected = @(& $script:PhotoPicker $cands) }
        catch { Write-Err2 ("photo picker failed (keeping all): {0}" -f $_.Exception.Message); $selected = $cands }
        if ($selected.Count -eq 0) { Write-Skip "nothing selected."; return }
        if ($selected.Count -lt $cands.Count) { Write-Info ("Keeping {0} of {1} files." -f $selected.Count, $cands.Count) }
    }

    # copy folder-by-folder: robocopy with explicit file names, chunked
    $errors = 0
    foreach ($dirGrp in ($selected | Group-Object { Split-Path $_.DestRel -Parent })) {
        $srcDir = Split-Path $dirGrp.Group[0].Path -Parent
        $dstDir = Join-Path $stagingRoot $dirGrp.Name
        $names = @($dirGrp.Group | ForEach-Object { Split-Path $_.Path -Leaf })
        for ($i = 0; $i -lt $names.Count; $i += 40) {
            $end = [Math]::Min($i + 39, $names.Count - 1)
            $roboArgs = @($srcDir, $dstDir) + @($names[$i..$end]) + @('/R:1', '/W:1', '/NP', '/NFL', '/NDL', '/NJH', '/XJ')
            if ($script:DryRun) { $roboArgs += '/L' }
            & robocopy @roboArgs | Out-Null
            if ($LASTEXITCODE -ge 8) { $errors++; Write-Err2 "robocopy failed in: $srcDir" }
        }
    }

    # one report row per user/folder bucket
    $tag = if ($script:DryRun) { 'DryRun' } else { 'Copied' }
    foreach ($grp in ($selected | Group-Object DestBase)) {
        $bytes = ($grp.Group | Measure-Object -Property Length -Sum).Sum; if (-not $bytes) { $bytes = 0 }
        $first = $grp.Group[0]
        Write-Ok ("{0,-9} {1}  ({2} files)" -f (Format-Size $bytes), $first.SrcRoot, $grp.Count)
        Add-Result $cat.id (Split-Path $first.SrcRoot -Leaf) $first.SrcRoot (Join-Path $stagingRoot $grp.Name) $tag $bytes ("{0} files" -f $grp.Count) 'Dir'
    }
    if ($errors) { Write-Warn2 ("{0} robocopy chunk(s) reported failures - check the log." -f $errors) }
    $script:Checklist.Add("Photos/videos are grouped per user under $into\<user>\. Only files matching the configured extensions were copied.")
}

# ---------------------------------------------------------------------------
# Reports
# ---------------------------------------------------------------------------
function Write-Reports($stagingRoot, $startTime) {
    $copied  = @($script:Results | Where-Object { $_.Status -in @('Copied','DryRun') })
    $missing = @($script:Results | Where-Object { $_.Status -eq 'Missing' })
    $errors  = @($script:Results | Where-Object { $_.Status -eq 'Error' })
    $total   = ($copied | Measure-Object -Property Bytes -Sum).Sum; if (-not $total) { $total = 0 }

    $report = [pscustomobject]@{
        backupName = (Split-Path $stagingRoot -Leaf); startedAt = $startTime.ToString('s')
        finishedAt = (Get-Date).ToString('s'); dryRun = [bool]$script:DryRun
        totalBytes = [int64]$total; totalHuman = (Format-Size $total)
        itemsCopied = $copied.Count; itemsMissing = $missing.Count; itemsErrored = $errors.Count
        results = $script:Results
    }
    $report | ConvertTo-Json -Depth 6 | Out-File (Join-Path $stagingRoot '_report.json') -Encoding utf8

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("Barebones Backup - backup summary")
    [void]$sb.AppendLine("Run folder : $stagingRoot")
    [void]$sb.AppendLine("Started    : $startTime")
    [void]$sb.AppendLine("Finished   : $(Get-Date)")
    [void]$sb.AppendLine("Mode       : $(if($script:DryRun){'DRY RUN (nothing written)'}else{'LIVE'})")
    [void]$sb.AppendLine("Total size : $(Format-Size $total)  ($($copied.Count) items)")
    [void]$sb.AppendLine("Missing    : $($missing.Count)   Errors: $($errors.Count)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("By category:")
    foreach ($grp in ($copied | Group-Object Category)) {
        $b = ($grp.Group | Measure-Object Bytes -Sum).Sum
        [void]$sb.AppendLine(("  {0,-14} {1,10}  ({2} items)" -f $grp.Name, (Format-Size $b), $grp.Count))
    }
    if ($missing.Count) {
        [void]$sb.AppendLine(""); [void]$sb.AppendLine("Missing paths (not found, skipped):")
        foreach ($m in $missing) { [void]$sb.AppendLine("  - $($m.Source)") }
    }
    if ($errors.Count) {
        [void]$sb.AppendLine(""); [void]$sb.AppendLine("Errors:")
        foreach ($e in $errors) { [void]$sb.AppendLine("  - $($e.Source): $($e.Note)") }
    }
    $sb.ToString() | Out-File (Join-Path $stagingRoot '_SUMMARY.txt') -Encoding utf8

    $cl = New-Object System.Text.StringBuilder
    [void]$cl.AppendLine("# Restore checklist"); [void]$cl.AppendLine("")
    [void]$cl.AppendLine("Manual steps for things that can't just be copied back."); [void]$cl.AppendLine("")
    $default = @(
        "Sign back into your browser to restore bookmarks/extensions (or import a saved profile).",
        "Re-authenticate your password manager (Bitwarden/1Password/etc.) - that's where recoverable passwords live.",
        "Reset SSH key permissions after copying ~/.ssh back (icacls / remove inherited perms).",
        "Re-enter software license keys.",
        "Reconnect cloud drives (OneDrive/Dropbox/Google Drive) and let them re-sync."
    )
    foreach ($d in $default) { $script:Checklist.Add($d) }
    foreach ($c in ($script:Checklist | Select-Object -Unique)) { [void]$cl.AppendLine("- [ ] $c") }
    $cl.ToString() | Out-File (Join-Path $stagingRoot 'RESTORE-CHECKLIST.md') -Encoding utf8
}

# ---------------------------------------------------------------------------
# Core run (shared by console + GUI)
# ---------------------------------------------------------------------------
function Invoke-Backup {
    param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][string]$Destination, [bool]$DryRun = $false)

    $script:Results.Clear(); $script:Checklist.Clear(); $script:DryRun = $DryRun
    $start = Get-Date
    Write-Head "Barebones Backup"
    if ($DryRun) { Write-Warn2 "DRY RUN - nothing will be written." }

    if ([string]::IsNullOrWhiteSpace($Destination)) { throw "No destination provided." }
    if (-not (Test-Path -LiteralPath $Destination)) { New-Item -ItemType Directory -Path $Destination -Force | Out-Null }

    $isAdmin = Test-Admin
    if (-not $isAdmin) { Write-Warn2 "Not running as Administrator - Wi-Fi passwords and some files may be skipped." }

    $stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
    $stagingRoot = Join-Path $Destination ("{0}_{1}" -f (Get-Prop $Manifest 'backupName' 'BarebonesBackup'), $stamp)
    if (-not $DryRun) { New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null }
    Write-Info "Run folder: $stagingRoot"

    $transcript = $null
    if (-not $DryRun) {
        $transcript = Join-Path $stagingRoot '_transcript.log'
        try { Start-Transcript -Path $transcript -Force | Out-Null } catch { }
    }

    try {
        foreach ($cat in $Manifest.categories) {
            if ($cat.PSObject.Properties['enabled'] -and -not $cat.enabled) { Write-Skip "disabled: $($cat.label)"; continue }
            switch ($cat.mode) {
                'auto'        { Invoke-AutoCategory        $cat $stagingRoot }
                'interactive' { Invoke-InteractiveCategory $cat $stagingRoot }
                'custom'      { Invoke-CustomCategory       $cat $stagingRoot }
                'photos'      { Invoke-PhotoCategory        $cat $stagingRoot }
                default       { Write-Warn2 "unknown mode '$($cat.mode)' for $($cat.id)" }
            }
        }

        $st = $Manifest.specialTasks
        if (Get-Prop $st 'wifiProfiles' $false)   { Invoke-WifiExport     $stagingRoot $isAdmin }
        if (Get-Prop $st 'credentialList' $false) { Invoke-CredentialList $stagingRoot }
        if ((Get-Prop $st 'wingetExport' $false) -or (Get-Prop $st 'chocoExport' $false)) {
            Invoke-AppInventory $stagingRoot ([bool](Get-Prop $st 'wingetExport' $false)) ([bool](Get-Prop $st 'chocoExport' $false))
        }
        if (Get-Prop $st 'installedPrograms' $false) {
            try { Invoke-ProgramInventory $stagingRoot @(Get-Prop $Manifest 'programScanPaths' @()) }
            catch { Write-Err2 ("Installed-programs step failed (skipped): {0}" -f $_.Exception.Message) }
        }
        if (Get-Prop $st 'browserReminder' $false) {
            $script:Checklist.Add("Export browser data you care about (bookmarks, saved passwords) before wiping if not synced.")
        }
        if (Get-Prop $st 'restoreScript' $false) {
            try { Invoke-CopyRestoreScript $stagingRoot }
            catch { Write-Err2 ("Copy-restore-script failed (skipped): {0}" -f $_.Exception.Message) }
        }

        if (-not $DryRun) { Write-Reports $stagingRoot $start }

        Write-Section "Done"
        $copied = @($script:Results | Where-Object { $_.Status -in @('Copied','DryRun') })
        $total = ($copied | Measure-Object Bytes -Sum).Sum; if (-not $total) { $total = 0 }
        Write-Ok ("{0} items, {1}" -f $copied.Count, (Format-Size $total))
        if ($DryRun) { Write-Warn2 "Dry run complete - run again without dry-run to actually copy." }
        else {
            Write-Ok "Backup folder: $stagingRoot"
            Write-Info "Review _SUMMARY.txt and RESTORE-CHECKLIST.md, then copy this folder to the NAS."
        }
    }
    finally { if ($transcript) { try { Stop-Transcript | Out-Null } catch { } } }

    return [pscustomobject]@{ StagingRoot = $stagingRoot; Results = $script:Results; DryRun = $DryRun }
}

# ---------------------------------------------------------------------------
# Console front-end (prompts, then Invoke-Backup)
# ---------------------------------------------------------------------------
function Invoke-ConsoleBackup {
    param($Manifest, [string]$Destination, [switch]$DryRun, [string]$ConfigPath)
    $script:AllowConsoleInput = $true
    $script:LogSink = $null
    $script:ItemPicker = $null
    $script:ProgramPicker = $null
    $script:PhotoPicker = $null
    if (-not $Destination) {
        $default = Get-Prop $Manifest 'defaultDestination' ''
        $prompt = if ($default) { "Staging folder [$default]" } else { "Staging folder to back up into (e.g. E:\Backups)" }
        $Destination = (Read-Host $prompt).Trim('"').Trim()
        if ([string]::IsNullOrWhiteSpace($Destination) -and $default) { $Destination = (Expand-Path $default) }
    }
    if (-not (Test-Path -LiteralPath $Destination)) {
        $ans = Read-Host "  '$Destination' doesn't exist. Create it? (y/n)"
        if ($ans -ine 'y') { throw "Destination does not exist." }
    }
    [void](Invoke-Backup -Manifest $Manifest -Destination $Destination -DryRun:$DryRun)
}

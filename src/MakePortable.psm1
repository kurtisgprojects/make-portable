# Make Portable core engine.  Windows PowerShell 5.1+, no other dependencies.
#
#   Get-MPInstalledApps            installed desktop apps (from the Uninstall keys)
#   Resolve-MPSource <x>           folder, .exe or installed-app name -> source info
#   Invoke-MPScan <source>         classify easy / medium / hard / blocked, find data
#   Start-MPWatch / Complete-MPWatch   snapshot before/after a test run
#   New-MPPortable                 build the portable folder + launcher
#
# The GUI (Gui.ps1) and the command line (mp.ps1) are thin layers over these.

Set-StrictMode -Version 2
$script:MPVersion = '1.0.0'
$script:LauncherSource = Join-Path $PSScriptRoot 'launcher\launch.ps1'
$script:OnWindows = ($PSVersionTable.PSVersion.Major -le 5) -or $IsWindows

function Get-MPVersion { $script:MPVersion }

# ------------------------------------------------------------------ names ---

# Names that are never an app's own data folder or registry key.
$script:GenericNames = @(
    'microsoft', 'windows', 'programs', 'packages', 'temp', 'tmp', 'crashdumps', 'cache', 'caches',
    'google', 'mozilla', 'apple', 'adobe', 'intel', 'amd', 'nvidia', 'nvidiacorporation', 'realtek',
    'common', 'commonfiles', 'programfiles', 'programdata', 'appdata', 'local', 'locallow', 'roaming',
    'documents', 'downloads', 'desktop', 'music', 'pictures', 'videos', 'onedrive', 'classes', 'policies',
    'wow6432node', 'software', 'system', 'system32', 'syswow64', 'users', 'public', 'default', 'inc', 'llc',
    'ltd', 'corp', 'corporation', 'company', 'team', 'app', 'apps', 'application', 'electron', 'squirrel',
    'squirreltemp', 'nuget', 'npm', 'npmcache', 'pip', 'd3dscache', 'fontcache', 'connecteddevicesplatform',
    'publishers', 'peernet', 'comms', 'virtualstore', 'history', 'inetcache', 'inetcookies', 'claude',
    'makeportable', 'unknown', 'setup', 'installer', 'update', 'updater', 'launcher', 'client', 'bin', 'games', 'game', 'tools', 'data', 'user', 'users'
)

function ConvertTo-MPKey([string]$s) {
    if (-not $s) { return '' }
    return ($s.ToLowerInvariant() -replace '[^a-z0-9]', '')
}

# "7-Zip 24.08 (x64)" -> "7-Zip";  "Discord Inc." -> "Discord"
function Get-MPCleanName([string]$s) {
    if (-not $s) { return '' }
    $n = $s -replace '\([^)]*\b(x64|x86|arm64|bit|user|users|machine)\b[^)]*\)', '' `
            -replace '\bv?\d+(\.\d+)+[a-z0-9\-]*', '' `
            -replace '[,]?\s+(Inc|LLC|Ltd|GmbH|Corp|Corporation|Limited|Co|S\.A|AG|B\.V|Pty)\.?\s*$', '' `
            -replace '\s{2,}', ' '
    return $n.Trim(' ', '-', '_', '.', ',')
}

function Get-MPSafeFileName([string]$s) {
    $n = ($s -replace '[\\/:*?"<>|]', '').Trim(' ', '.')
    if (-not $n) { $n = 'App' }
    return $n
}

# ------------------------------------------------------------- base paths ---

function Get-MPBaseFolder([string]$base) {
    switch ($base) {
        'APPDATA'      { return [Environment]::GetFolderPath('ApplicationData') }
        'LOCALAPPDATA' { return [Environment]::GetFolderPath('LocalApplicationData') }
        'LOCALLOW'     { $l = [Environment]::GetFolderPath('LocalApplicationData'); if (-not $l) { return '' }; return (Join-Path (Split-Path $l -Parent) 'LocalLow') }
        'HOME'         { return [Environment]::GetFolderPath('UserProfile') }
        'DOCUMENTS'    { return [Environment]::GetFolderPath('MyDocuments') }
        'PROGRAMDATA'  { return [Environment]::GetFolderPath('CommonApplicationData') }
        default        { throw "Unknown folder base '$base'" }
    }
}

function Get-MPDataSubdir([string]$base) {
    switch ($base) {
        'APPDATA'      { 'AppData\Roaming' }
        'LOCALAPPDATA' { 'AppData\Local' }
        'LOCALLOW'     { 'AppData\LocalLow' }
        'HOME'         { 'Home' }
        'DOCUMENTS'    { 'Home\Documents' }
        'PROGRAMDATA'  { 'ProgramData' }
        default        { throw "Unknown folder base '$base'" }
    }
}

# "%APPDATA%\Foo", "C:\Users\me\AppData\Roaming\Foo" or "APPDATA\Foo" -> @{base; path}
function ConvertTo-MPFolderEntry([string]$p) {
    $p = $p.Trim().Trim('"')
    if ($p -match '^(APPDATA|LOCALAPPDATA|LOCALLOW|HOME|DOCUMENTS|PROGRAMDATA)[\\/](.+)$') {
        return @{ base = $Matches[1].ToUpperInvariant(); path = ($Matches[2] -replace '/', '\').TrimEnd('\') }
    }
    $p = [Environment]::ExpandEnvironmentVariables($p) -replace '/', '\'
    # Longest base first so LOCALLOW wins over HOME, etc.
    $bases = @('LOCALLOW', 'LOCALAPPDATA', 'APPDATA', 'DOCUMENTS', 'PROGRAMDATA', 'HOME')
    foreach ($b in $bases) {
        $bp = Get-MPBaseFolder $b
        if (-not $bp) { continue }
        $bp = $bp.TrimEnd('\') + '\'
        if ($p.StartsWith($bp, [StringComparison]::OrdinalIgnoreCase) -and $p.Length -gt $bp.Length) {
            return @{ base = $b; path = $p.Substring($bp.Length).TrimEnd('\') }
        }
    }
    throw "Folder '$p' is not inside AppData, LocalLow, your user folder, Documents or ProgramData."
}

function Get-MPFolderSize([string]$path, [int]$maxFiles = 20000) {
    $total = [long]0; $n = 0
    try {
        foreach ($f in [IO.Directory]::EnumerateFiles($path, '*', [IO.SearchOption]::AllDirectories)) {
            try { $total += (New-Object IO.FileInfo $f).Length } catch { }
            $n++; if ($n -ge $maxFiles) { break }
        }
    } catch { }
    return $total
}

function Format-MPSize([long]$b) {
    if ($b -ge 1GB) { return ('{0:N1} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N0} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return "$b bytes"
}

# --------------------------------------------------------- installed apps ---

function Get-MPInstalledApps {
    if (-not $script:OnWindows) { return @() }
    $roots = @(
        @{ k = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall'; scope = 'machine' },
        @{ k = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; scope = 'machine' },
        @{ k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'; scope = 'user' }
    )
    $seen = @{}
    $apps = @()
    foreach ($r in $roots) {
        if (-not (Test-Path $r.k)) { continue }
        foreach ($sub in (Get-ChildItem $r.k -ErrorAction SilentlyContinue)) {
            $v = $null
            try { $v = Get-ItemProperty $sub.PSPath -ErrorAction Stop } catch { continue }
            $name = $null; foreach ($pn in 'DisplayName') { if ($v.PSObject.Properties[$pn]) { $name = $v.$pn } }
            if (-not $name) { continue }
            if ($v.PSObject.Properties['SystemComponent'] -and $v.SystemComponent -eq 1) { continue }
            if ($v.PSObject.Properties['ParentKeyName'] -and $v.ParentKeyName) { continue }   # updates/patches
            $loc = ''; if ($v.PSObject.Properties['InstallLocation']) { $loc = [string]$v.InstallLocation }
            $icon = ''; if ($v.PSObject.Properties['DisplayIcon']) { $icon = [string]$v.DisplayIcon }
            $loc = $loc.Trim().Trim('"').TrimEnd('\')
            if (-not $loc -and $icon) {
                $ip = ($icon -replace ',\s*-?\d+$', '').Trim().Trim('"')
                if ($ip -match '\.exe$' -and (Test-Path -LiteralPath $ip)) { $loc = Split-Path $ip -Parent }
            }
            if (-not $loc -or -not (Test-Path -LiteralPath $loc)) { continue }
            if ($loc -match '^[A-Za-z]:\\?$' -or $loc -match '\\Windows(\\|$)') { continue }
            if (Test-Path -LiteralPath $loc -PathType Leaf) { $loc = Split-Path $loc -Parent }
            if ($loc -match '\\(Package Cache|Installer|Installer2)(\\|$)') { continue }
            if ($name -match '(Redistributable|\bRuntime\b|\bDriver\b|\bSDK\b|Software Development Kit|Maintenance Service|Update Helper|Application Support|Chipset|\bJava\b|\bJDK\b|\bJRE\b|PhysX|Npcap|Realtek|OpenAL|WebView|Bonjour|Install Manager|Updater|Software Update|\bServices?$|Device Control)') { continue }
            $pub = ''; if ($v.PSObject.Properties['Publisher']) { $pub = [string]$v.Publisher }
            $ver = ''; if ($v.PSObject.Properties['DisplayVersion']) { $ver = [string]$v.DisplayVersion }
            $k = "$name|$loc".ToLowerInvariant()
            if ($seen.ContainsKey($k)) { continue }
            $seen[$k] = $true
            $apps += [pscustomobject]@{ Name = $name; Publisher = $pub; Version = $ver; Location = $loc; Icon = $icon; Scope = $r.scope }
        }
    }
    return @($apps | Sort-Object Name)
}

# Folder, .exe, or installed-app name -> @{ folder; exe; name; publisher }
function Resolve-MPSource([string]$what) {
    $what = $what.Trim().Trim('"')
    if (Test-Path -LiteralPath $what -PathType Container) {
        $full = (Resolve-Path -LiteralPath $what).ProviderPath.TrimEnd('\')
        $info = @{ folder = $full; exe = $null; name = (Split-Path $full -Leaf); publisher = '' }
        foreach ($a in (Get-MPInstalledApps)) { if ($a.Location -ieq $full) { $info.name = $a.Name; $info.publisher = $a.Publisher; break } }
        return $info
    }
    if (Test-Path -LiteralPath $what -PathType Leaf) {
        $full = (Resolve-Path -LiteralPath $what).ProviderPath
        if ($full -notmatch '\.exe$') { throw "'$what' is not a program (.exe) or a folder." }
        $folder = Split-Path $full -Parent
        $info = @{ folder = $folder; exe = $full; name = [IO.Path]::GetFileNameWithoutExtension($full); publisher = '' }
        foreach ($a in (Get-MPInstalledApps)) {
            if ($folder.StartsWith($a.Location, [StringComparison]::OrdinalIgnoreCase)) { $info.folder = $a.Location; $info.name = $a.Name; $info.publisher = $a.Publisher; break }
        }
        return $info
    }
    $apps = @(Get-MPInstalledApps)
    $hits = @($apps | Where-Object { $_.Name -ieq $what })
    if ($hits.Count -eq 0) { $hits = @($apps | Where-Object { $_.Name -like "*$what*" }) }
    if ($hits.Count -eq 0) { throw "No folder, program or installed app called '$what' was found." }
    if ($hits.Count -gt 1) { throw ("'$what' matches several installed apps: " + (($hits | ForEach-Object Name) -join '; ') + ". Be more specific.") }
    return @{ folder = $hits[0].Location; exe = $null; name = $hits[0].Name; publisher = $hits[0].Publisher }
}

# ------------------------------------------------------------- PE reading ---

function Get-MPPEInfo([string]$path) {
    $fs = $null
    try {
        $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $br = New-Object IO.BinaryReader $fs
        if ($fs.Length -lt 512 -or $br.ReadUInt16() -ne 0x5A4D) { return $null }
        $fs.Position = 0x3C; $pe = $br.ReadInt32()
        if ($pe -le 0 -or $pe -gt $fs.Length - 256) { return $null }
        $fs.Position = $pe
        if ($br.ReadUInt32() -ne 0x4550) { return $null }
        $machine = $br.ReadUInt16(); $nSect = $br.ReadUInt16()
        $fs.Position = $pe + 20; $optSize = $br.ReadUInt16(); $chars = $br.ReadUInt16()
        $opt = $pe + 24
        $fs.Position = $opt; $magic = $br.ReadUInt16()
        $is64 = ($magic -eq 0x20B)
        $subsys = 0; $fs.Position = $opt + 68; $subsys = $br.ReadUInt16()
        $ddBase = $opt + $(if ($is64) { 112 } else { 96 })
        $fs.Position = $ddBase + 8;      $impRva = $br.ReadUInt32()
        $fs.Position = $ddBase + 14 * 8; $clrRva = $br.ReadUInt32()
        # Section table for RVA -> file offset.
        $secs = @()
        $fs.Position = $opt + $optSize
        for ($i = 0; $i -lt $nSect; $i++) {
            $null = $br.ReadBytes(8)
            $vsize = $br.ReadUInt32(); $va = $br.ReadUInt32(); $rawSize = $br.ReadUInt32(); $raw = $br.ReadUInt32()
            $null = $br.ReadBytes(16)
            $secs += ,@($va, [Math]::Max($vsize, $rawSize), $raw)
        }
        $toOff = {
            param($rva)
            foreach ($s in $secs) { if ($rva -ge $s[0] -and $rva -lt $s[0] + $s[1]) { return [long]($rva - $s[0] + $s[2]) } }
            return [long]-1
        }
        $imports = @()
        if ($impRva) {
            $off = & $toOff $impRva
            for ($n = 0; $off -ge 0 -and $n -lt 512; $n++) {
                $fs.Position = $off + $n * 20 + 12
                $nameRva = $br.ReadUInt32()
                if ($nameRva -eq 0) { break }
                $no = & $toOff $nameRva
                if ($no -lt 0) { continue }
                $fs.Position = $no
                $bytes = $br.ReadBytes(128)
                $end = [Array]::IndexOf($bytes, [byte]0); if ($end -lt 0) { $end = $bytes.Length }
                $imports += [Text.Encoding]::ASCII.GetString($bytes, 0, $end)
            }
        }
        $arch = switch ($machine) { 0x14C { 'x86' } 0x8664 { 'x64' } 0xAA64 { 'arm64' } default { 'other' } }
        return [pscustomobject]@{ Arch = $arch; Imports = $imports; Managed = [bool]$clrRva; IsDll = [bool]($chars -band 0x2000); Gui = ($subsys -eq 2) }
    } catch { return $null } finally { if ($fs) { $fs.Dispose() } }
}

# .NET 5+ apps start through a small native "apphost" that loads hostfxr.  Tell
# whether it carries its own runtime (self-contained) or needs one installed.
function Get-MPDotnetHost([string]$exe) {
    $fs = $null
    try {
        $fs = [IO.File]::Open($exe, 'Open', 'Read', 'ReadWrite')
        $buf = New-Object byte[] (4MB)
        $n = $fs.Read($buf, 0, $buf.Length)
        $head = [Text.Encoding]::ASCII.GetString($buf, 0, $n)
        $headW = [Text.Encoding]::Unicode.GetString($buf, 0, $n - ($n % 2))
        if ($head.IndexOf('hostfxr', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and $headW.IndexOf('hostfxr', [StringComparison]::OrdinalIgnoreCase) -lt 0) { return $null }
        # Single-file bundles embed their runtimeconfig.json; look for it.
        $fs.Position = 0; $tail = ''
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            $txt = $tail + [Text.Encoding]::ASCII.GetString($buf, 0, $n)
            if ($txt.Contains('"includedFrameworks"')) { return @{ selfContained = $true; framework = '' } }
            if ($txt -match '"framework(s)?"\s*:\s*[\[\{]\s*\{?\s*"name"\s*:\s*"([^"]+)"\s*,\s*"version"\s*:\s*"([^"]+)"') { return @{ selfContained = $false; framework = "$($Matches[2]) $($Matches[3])".Trim() } }
            $tail = $txt.Substring([Math]::Max(0, $txt.Length - 512))
        }
        return @{ selfContained = $false; framework = '' }
    } catch { return $null } finally { if ($fs) { $fs.Dispose() } }
}

# VC++ runtime DLLs that Microsoft allows to sit next to the app (app-local).
$script:BundleableRuntimes = '^(vcruntime140(_1|_threads)?|msvcp140(_1|_2|_atomic_wait|_codecvt_ids)?|concrt140|vcomp140|vccorlib140|mfc140u?|mfcm140u?|msvcr1[012]0|msvcp1[012]0|vcomp1[012]0|mfc1[012]0u?)\.dll$'

# ------------------------------------------------------------------- scan ---

function Invoke-MPScan {
    param(
        [Parameter(Mandatory)][hashtable]$Source,
        [switch]$Quick          # skip the slower checks (services, shell registrations)
    )
    $dir = $Source.folder
    $r = [ordered]@{
        name = $(if ($Source.name) { Get-MPCleanName $Source.name } else { Split-Path $dir -Leaf })
        publisher = Get-MPCleanName $Source.publisher
        folder = $dir; kind = 'native'; arch = ''; verdict = 'easy'
        mainExe = ''; exes = @(); sizeBytes = [long]0; fileCount = 0
        reasons = @(); warnings = @(); notes = @()
        folders = @(); registry = @(); machineRegistry = @(); bundleRuntimes = @()
    }
    $hard = New-Object Collections.ArrayList; $medium = New-Object Collections.ArrayList; $blocked = New-Object Collections.ArrayList

    if ($dir -match '\\WindowsApps\\' -or $dir -match '\\SystemApps\\') {
        [void]$blocked.Add('This is a Microsoft Store (MSIX) app. Windows locks and manages those, so they cannot be copied to a stick.')
    }

    # Files
    $files = @()
    try { $files = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue) } catch { }
    $r.fileCount = $files.Count
    foreach ($f in $files) { $r.sizeBytes += $f.Length }
    $exeFiles = @($files | Where-Object { $_.Extension -ieq '.exe' })
    $sysFiles = @($files | Where-Object { $_.Extension -ieq '.sys' })
    if ($exeFiles.Count -eq 0) { [void]$blocked.Add('No program (.exe) was found in this folder.') }

    # Layout
    $isElectron = [bool]($files | Where-Object { $_.Name -ieq 'app.asar' -or $_.Name -ieq 'v8_context_snapshot.bin' } | Select-Object -First 1)
    $isSquirrel = (Test-Path -LiteralPath (Join-Path $dir 'Update.exe')) -and [bool](Get-ChildItem -LiteralPath $dir -Directory -Filter 'app-*' -ErrorAction SilentlyContinue | Select-Object -First 1)
    $hasJre = [bool]($files | Where-Object { $_.Name -ieq 'java.exe' -or $_.Name -ieq 'javaw.exe' } | Select-Object -First 1)
    $jars = @($files | Where-Object { $_.Extension -ieq '.jar' })
    if ($isElectron) { $r.kind = 'electron' }
    if ($isSquirrel) { $r.kind = 'electron-squirrel'; $r.notes += 'Squirrel-style app: its own updater will update the copy on the stick.' }
    if ($jars.Count -gt 0 -and -not $hasJre -and $exeFiles.Count -le 2) { $r.kind = 'java'; [void]$hard.Add('Needs Java installed on every PC (no Java runtime in the folder).') }

    # Main program: score candidates.
    $skip = '^(unins.*|uninstall.*|setup.*|install.*|.*updater.*|update|crashpad_handler|.*crash.*report.*|notification_helper|elevate|squirrel|vc_?redist.*|dotnet.*|createdump|.*helper.*|7z(a|r)?|.*_x86|.*service.*)$'
    $want = @((ConvertTo-MPKey $r.name), (ConvertTo-MPKey (Split-Path $dir -Leaf)))
    $best = $null; $bestScore = -999
    foreach ($e in $exeFiles) {
        $base = [IO.Path]::GetFileNameWithoutExtension($e.Name)
        $k = ConvertTo-MPKey $base
        $rel = $e.FullName.Substring($dir.Length).TrimStart('\')
        $depth = ($rel.Split('\').Count - 1)
        $s = 0
        if ($want -contains $k) { $s += 10 } elseif ($want | Where-Object { $_ -and ($k.Contains($_) -or $_.Contains($k)) -and $k.Length -ge 3 }) { $s += 5 }
        if ($base -match $skip) { $s -= 12 }
        if ($isSquirrel) { if ($depth -eq 0 -and $base -ine 'Update') { $s += 6 } }
        else { $s -= 2 * $depth }
        if ($e.Length -gt 1MB) { $s += 2 }
        if ($e.Length -gt 20MB) { $s += 2 }
        if ($Source.exe -and $e.FullName -ieq $Source.exe) { $s += 100 }
        $r.exes += $rel
        if ($s -gt $bestScore) { $bestScore = $s; $best = $rel }
    }
    $r.mainExe = $best

    # PE checks: architecture, runtimes, missing DLLs, .NET.
    if ($script:OnWindows -and $exeFiles.Count -gt 0) {
        $pes = @($files | Where-Object { $_.Extension -match '^\.(exe|dll)$' } | Select-Object -First 400)
        $present = @{}
        foreach ($f in $files) { if ($f.Extension -ieq '.dll') { $present[$f.Name.ToLowerInvariant()] = $true } }
        $sysDir64 = Join-Path $env:SystemRoot 'System32'; $sysDir32 = Join-Path $env:SystemRoot 'SysWOW64'
        if (-not (Test-Path $sysDir32)) { $sysDir32 = $sysDir64 }
        $missing = @{}; $bundle = @{}; $managed = $false
        foreach ($pf in $pes) {
            $info = Get-MPPEInfo $pf.FullName
            if (-not $info) { continue }
            if ($r.mainExe -and $pf.FullName -ieq (Join-Path $dir $r.mainExe)) { $r.arch = $info.Arch; if ($info.Managed) { $managed = $true } }
            $sys = $(if ($info.Arch -eq 'x86') { $sysDir32 } else { $sysDir64 })
            foreach ($imp in $info.Imports) {
                $l = $imp.ToLowerInvariant()
                if ($present.ContainsKey($l) -or $l -match '^(api|ext)-ms-') { continue }
                if ($l -match $script:BundleableRuntimes) {
                    $src = Join-Path $sys $l
                    $key = "$($info.Arch)|$l"
                    if (Test-Path -LiteralPath $src) { $bundle[$key] = @{ dll = $l; from = $src; arch = $info.Arch } }
                    else { $missing[$l] = $true }
                    continue
                }
                if (-not (Test-Path -LiteralPath (Join-Path $sys $l)) -and -not (Test-Path -LiteralPath (Join-Path $env:SystemRoot $l))) { $missing[$l] = $true }
            }
        }
        foreach ($b in $bundle.Values) { $r.bundleRuntimes += [pscustomobject]$b }
        if ($r.bundleRuntimes.Count -gt 0) {
            $r.notes += ('Uses the Visual C++ runtime (' + (($r.bundleRuntimes | ForEach-Object dll | Sort-Object -Unique) -join ', ') + '). Those files will be copied in from this PC so the app runs on PCs without it.')
        }
        if ($missing.Count -gt 0) {
            [void]$hard.Add('Needs files that are not in the app folder or in Windows: ' + (($missing.Keys | Sort-Object) -join ', ') + '. Some other runtime has to be installed on each PC.')
        }
        if ($managed) {
            $rc = Get-ChildItem -LiteralPath $dir -Filter '*.runtimeconfig.json' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($rc) {
                $txt = Get-Content -LiteralPath $rc.FullName -Raw
                if ($txt -match '"includedFrameworks"' -or (Test-Path -LiteralPath (Join-Path $dir 'hostfxr.dll'))) { $r.notes += 'Self-contained .NET app: carries its own runtime.' }
                else {
                    $fw = ''; if ($txt -match '"name"\s*:\s*"([^"]+)"[^}]*"version"\s*:\s*"([^"]+)"') { $fw = "$($Matches[1]) $($Matches[2])" }
                    [void]$hard.Add("Needs the .NET runtime ($fw) installed on every PC it runs on.")
                }
            } else { $r.notes += '.NET Framework app: Windows 10 and 11 already include .NET Framework 4.8.' }
        } elseif ($r.mainExe -and -not (Test-Path -LiteralPath (Join-Path $dir 'hostfxr.dll'))) {
            $mainFull = Join-Path $dir $r.mainExe
            $rc = Join-Path (Split-Path $mainFull -Parent) ([IO.Path]::GetFileNameWithoutExtension($mainFull) + '.runtimeconfig.json')
            $dn = $null
            if (Test-Path -LiteralPath $rc) {
                $txt = Get-Content -LiteralPath $rc -Raw
                if ($txt -match '"includedFrameworks"') { $dn = @{ selfContained = $true } }
                else { $fw = ''; if ($txt -match '"name"\s*:\s*"([^"]+)"[^}]*"version"\s*:\s*"([^"]+)"') { $fw = "$($Matches[1]) $($Matches[2])" }; $dn = @{ selfContained = $false; framework = $fw } }
            } else { $dn = Get-MPDotnetHost $mainFull }
            if ($dn) {
                $r.kind = 'dotnet'
                if ($dn.selfContained) { $r.notes += 'Self-contained .NET app: carries its own runtime.' }
                else {
                    $fw = $(if ($dn.framework) { $dn.framework } else { '.NET' })
                    [void]$hard.Add("Needs the .NET runtime ($fw) installed on every PC it runs on.")
                }
            }
        }
    }

    if ($sysFiles.Count -gt 0) {
        [void]$hard.Add('Contains Windows drivers (' + (($sysFiles | Select-Object -First 3 | ForEach-Object Name) -join ', ') + '). Drivers must be installed into Windows, so the parts that need them will not work from a stick.')
    }

    # Services / scheduled tasks / shell registrations pointing into the folder.
    if ($script:OnWindows -and -not $Quick) {
        try {
            $svcs = @(Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object { $_.PathName -and $_.PathName.IndexOf($dir, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
            if ($svcs.Count -gt 0) {
                [void]$hard.Add('Runs as a Windows service (' + (($svcs | ForEach-Object Name) -join ', ') + '). Services must be installed with admin rights, so this part will not run from a stick.')
            }
        } catch { }
        try {
            $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.Actions | Where-Object { $_.PSObject.Properties['Execute'] -and $_.Execute -and $_.Execute.IndexOf($dir, [StringComparison]::OrdinalIgnoreCase) -ge 0 } })
            if ($tasks.Count -gt 0) { [void]$medium.Add('Has scheduled tasks (' + (($tasks | ForEach-Object TaskName) -join ', ') + '), usually an auto-updater. They stay on this PC and will not run from the stick.') }
        } catch { }
        foreach ($hive in 'HKCU\Software\Classes\CLSID', 'HKLM\Software\Classes\CLSID') {
            $out = cmd.exe /d /c "reg query `"$hive`" /s /f `"$dir`" /d 2>nul"
            if ($LASTEXITCODE -eq 0 -and ($out | Where-Object { $_ -match 'InprocServer32|LocalServer32' })) {
                [void]$medium.Add('Registers Explorer add-ons or COM parts (for example right-click menu entries). The app itself can run from the stick, but those extras will not appear on other PCs.')
                break
            }
        }
    }

    # Data folders and registry keys.
    $found = Find-MPDataLocations -Name $r.name -Publisher $r.publisher -ExeName ([IO.Path]::GetFileNameWithoutExtension([string]$r.mainExe)) -InstallDir $dir
    $r.folders = $found.folders
    $r.registry = $found.registry
    $r.machineRegistry = $found.machineRegistry
    if ($r.registry.Count -gt 0) { [void]$medium.Add('Keeps settings in the registry (' + (($r.registry | ForEach-Object key) -join ', ') + '). The launcher swaps them in and out around each run.') }
    if ($r.machineRegistry.Count -gt 0) { $r.warnings += 'Also has machine-wide registry entries (' + (($r.machineRegistry) -join ', ') + '). These are usually written by its installer; if the app needs them it may not start on other PCs.' }
    if ($r.folders | Where-Object { $_.base -eq 'PROGRAMDATA' }) { [void]$medium.Add('Keeps some data in ProgramData (shared by all users of a PC).') }

    # Electron apps often use a reverse-DNS folder name (com.publisher.app): tick it when nothing better was found.
    if ($isElectron -and -not ($r.folders | Where-Object { $_.checked })) {
        foreach ($f in $r.folders) { if ($f.base -in 'APPDATA', 'LOCALAPPDATA' -and $f.path -notmatch '\\') { $f.checked = $true; $f.why = 'probably its Electron settings folder' } }
    }
    if ($isElectron -and -not ($r.folders | Where-Object { $_.checked })) {
        $r.warnings += 'Electron app with no settings folder found yet. Use "Watch a test run" so Make Portable can see where it saves things.'
    }

    $r.reasons = @($blocked) + @($hard) + @($medium)
    if ($blocked.Count -gt 0) { $r.verdict = 'blocked' }
    elseif ($hard.Count -gt 0) { $r.verdict = 'hard' }
    elseif ($medium.Count -gt 0) { $r.verdict = 'medium' }
    return [pscustomobject]$r
}

function Find-MPDataLocations {
    param([string]$Name, [string]$Publisher, [string]$ExeName, [string]$InstallDir)
    $names = @()
    foreach ($n in @($Name, $ExeName, (Split-Path $InstallDir -Leaf))) {
        $k = ConvertTo-MPKey $n
        if ($k.Length -ge 2 -and $script:GenericNames -notcontains $k -and $names -notcontains $k) { $names += $k }
    }
    $pub = ConvertTo-MPKey $Publisher
    if ($script:GenericNames -contains $pub -or $pub.Length -lt 2) { $pub = '' }
    $installNorm = $InstallDir.TrimEnd('\') + '\'

    $folders = @(); $seen = @{}
    $addFolder = {
        param($base, $rel, $why, $checked)
        $full = Join-Path (Get-MPBaseFolder $base) $rel
        $fn = $full.TrimEnd('\') + '\'
        if ($installNorm.StartsWith($fn, [StringComparison]::OrdinalIgnoreCase) -or $fn.StartsWith($installNorm, [StringComparison]::OrdinalIgnoreCase)) { return }
        $key = "$base|$rel".ToLowerInvariant()
        if ($seen.ContainsKey($key)) { return }
        $seen[$key] = $true
        $script:__folders += [pscustomobject]@{ base = $base; path = $rel; full = $full; sizeBytes = (Get-MPFolderSize $full); why = $why; checked = $checked }
    }
    $script:__folders = @()

    foreach ($base in 'APPDATA', 'LOCALAPPDATA', 'LOCALLOW', 'PROGRAMDATA', 'DOCUMENTS', 'HOME') {
        $bp = Get-MPBaseFolder $base
        if (-not $bp -or -not (Test-Path -LiteralPath $bp)) { continue }
        $children = @(Get-ChildItem -LiteralPath $bp -Directory -Force -ErrorAction SilentlyContinue)
        foreach ($c in $children) {
            if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $raw = $c.Name
            $k = ConvertTo-MPKey ($raw.TrimStart('.'))
            if ($base -eq 'HOME' -and -not $raw.StartsWith('.')) { continue }   # only ~/.appname dot-folders
            if ($names -contains $k) { & $addFolder $base $raw 'named after the app' $true; continue }
            if ($base -in 'APPDATA', 'LOCALAPPDATA', 'PROGRAMDATA' -and ($names + @($pub) | Where-Object { $_.Length -ge 5 -and $k -ne $_ -and $k.Contains($_) })) {
                & $addFolder $base $raw 'name contains the app or publisher name' $false; continue
            }
            if ($pub -and $k -eq $pub) {
                # Publisher folder: prefer Publisher\App inside it.
                $inner = @(Get-ChildItem -LiteralPath $c.FullName -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $names -contains (ConvertTo-MPKey $_.Name) })
                if ($inner.Count -gt 0) { foreach ($i in $inner) { & $addFolder $base (Join-Path $raw $i.Name) 'publisher\app folder' $true } }
                elseif ($base -ne 'DOCUMENTS') { & $addFolder $base $raw 'publisher folder (may be shared with its other apps)' $false }
            }
        }
    }

    $registry = @(); $machine = @()
    if ($script:OnWindows) {
        foreach ($hive in 'HKCU', 'HKLM') {
            $roots = @("${hive}:\Software"); if ($hive -eq 'HKLM') { $roots += 'HKLM:\Software\WOW6432Node' }
            foreach ($root in $roots) {
                foreach ($c in (Get-ChildItem $root -ErrorAction SilentlyContinue)) {
                    $k = ConvertTo-MPKey $c.PSChildName
                    $hits = @()
                    if ($names -contains $k) { $hits += $c.Name }
                    elseif ($pub -and $k -eq $pub) {
                        $inner = @(Get-ChildItem $c.PSPath -ErrorAction SilentlyContinue | Where-Object { $names -contains (ConvertTo-MPKey $_.PSChildName) })
                        if ($inner.Count -gt 0) { $hits += ($inner | ForEach-Object Name) } else { $hits += $c.Name }
                    }
                    foreach ($h in $hits) {
                        $short = $h -replace '^HKEY_CURRENT_USER', 'HKCU' -replace '^HKEY_LOCAL_MACHINE', 'HKLM'
                        if ($hive -eq 'HKCU') { $registry += [pscustomobject]@{ key = $short; checked = $true } } else { $machine += $short }
                    }
                }
            }
        }
    }
    return @{ folders = @($script:__folders); registry = @($registry); machineRegistry = @($machine | Sort-Object -Unique) }
}

# -------------------------------------------------------------- watch run ---
# Snapshot the usual data places, run the app normally, snapshot again.

function Get-MPSnapshot {
    $snap = @{ folders = @{}; keys = @{} }
    foreach ($base in 'APPDATA', 'LOCALAPPDATA', 'LOCALLOW', 'PROGRAMDATA', 'DOCUMENTS', 'HOME') {
        $bp = Get-MPBaseFolder $base
        if (-not $bp -or -not (Test-Path -LiteralPath $bp)) { continue }
        foreach ($c in (Get-ChildItem -LiteralPath $bp -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $snap.folders["$base|$($c.Name)"] = $c.LastWriteTimeUtc.Ticks
            if ($base -in 'APPDATA', 'LOCALAPPDATA', 'LOCALLOW', 'PROGRAMDATA') {
                foreach ($g in (Get-ChildItem -LiteralPath $c.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
                    $snap.folders["$base|$($c.Name)\$($g.Name)"] = $g.LastWriteTimeUtc.Ticks
                }
            }
        }
    }
    if ($script:OnWindows) {
        foreach ($c in (Get-ChildItem 'HKCU:\Software' -ErrorAction SilentlyContinue)) {
            $snap.keys[$c.Name] = $true
            foreach ($g in (Get-ChildItem $c.PSPath -ErrorAction SilentlyContinue)) { $snap.keys[$g.Name] = $true }
        }
    }
    return $snap
}

function Start-MPWatch { return (Get-MPSnapshot) }

# Returns what the run created: new folders (top-level, or one level down when
# the parent already existed) and new HKCU\Software keys.
function Complete-MPWatch {
    param([Parameter(Mandatory)][hashtable]$Before, [string]$InstallDir = '')
    $after = Get-MPSnapshot
    $noise = '^(microsoft|windows|temp|packages|crashdumps|d3dscache|connecteddevicesplatform|comms|peernet|squirreltemp|nuget|npm-cache|virtualstore|programs|claude|makeportable)$'
    $folders = @()
    $newTop = @{}
    foreach ($k in $after.folders.Keys) {
        if ($Before.folders.ContainsKey($k)) { continue }
        $base, $rel = $k.Split('|', 2)
        $parts = $rel.Split('\')
        if ($parts[0] -match $noise -or $parts[0] -like '*.pm-host-*') { continue }
        if ($parts.Count -eq 1) { $newTop[$k] = $true }
        elseif ($newTop.ContainsKey("$base|$($parts[0])") -or -not $Before.folders.ContainsKey("$base|$($parts[0])")) { continue }
        $full = Join-Path (Get-MPBaseFolder $base) $rel
        if ($InstallDir -and $full.StartsWith($InstallDir, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $folders += [pscustomobject]@{ base = $base; path = $rel; full = $full; sizeBytes = (Get-MPFolderSize $full); why = 'created during the test run'; checked = $true }
    }
    $keys = @()
    foreach ($k in $after.keys.Keys) {
        if ($Before.keys.ContainsKey($k)) { continue }
        $short = $k -replace '^HKEY_CURRENT_USER', 'HKCU'
        $leaf = ($short -split '\\')[2]
        if ($leaf -and (ConvertTo-MPKey $leaf) -match '^(microsoft|classes|policies|wow6432node)$') { continue }
        # Keep only the top-most new key.
        if ($keys | Where-Object { $short.StartsWith($_.key + '\', [StringComparison]::OrdinalIgnoreCase) }) { continue }
        $keys = @($keys | Where-Object { -not $_.key.StartsWith($short + '\', [StringComparison]::OrdinalIgnoreCase) })
        $keys += [pscustomobject]@{ key = $short; checked = $true }
    }
    return @{ folders = @($folders | Sort-Object base, path); registry = @($keys) }
}

# Run the app on this PC and wait until every process from its folder has exited.
function Invoke-MPTestRun {
    param([Parameter(Mandatory)][string]$Exe, [string]$InstallDir, [scriptblock]$Pump)
    $prefix = $InstallDir.TrimEnd('\') + '\'
    $p = Start-Process -FilePath $Exe -WorkingDirectory (Split-Path $Exe -Parent) -PassThru
    $quiet = 0
    while ($quiet -lt 2) {
        for ($i = 0; $i -lt 8; $i++) { Start-Sleep -Milliseconds 250; if ($Pump) { & $Pump } }
        $alive = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $x = $null; try { $x = $_.Path } catch { }; $x -and $x.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
        if ($alive.Count -gt 0 -or -not $p.HasExited) { $quiet = 0 } else { $quiet++ }
    }
}

# ------------------------------------------------------------------ build ---

function Copy-MPTree([string]$from, [string]$to) {
    New-Item -ItemType Directory -Force -Path $to | Out-Null
    if ($script:OnWindows) {
        $null = robocopy.exe "$from" "$to" /E /COPY:DAT /DCOPY:T /R:1 /W:1 /XJ /NFL /NDL /NJH /NJS /NP
        if ($LASTEXITCODE -ge 8) { throw "Copying $from failed (robocopy code $LASTEXITCODE)." }
        $global:LASTEXITCODE = 0
    } else {
        Copy-Item -Path (Join-Path $from '*') -Destination $to -Recurse -Force
    }
}

function New-MPPortable {
    param(
        [Parameter(Mandatory)]$Scan,
        [Parameter(Mandatory)][string]$OutDir,
        [string]$Name,
        [string]$Exe,                         # relative to the app folder
        [string]$Arguments = '',
        [object[]]$Folders,                   # @{base;path} entries; default = checked ones from the scan
        [string[]]$Registry,                  # HKCU keys; default = checked ones from the scan
        [switch]$CopyCurrentData,             # bring this PC's current settings along
        [switch]$NoRuntimes,                  # do not bundle VC++ runtime DLLs
        [switch]$Force,                       # build even when the verdict is 'hard'
        [switch]$Update,                      # refresh App\ of an existing portable, keep its Data\
        [scriptblock]$Progress
    )
    $say = { param($m) if ($Progress) { & $Progress $m } }
    if ($Scan.verdict -eq 'blocked') { throw ("This app cannot be made portable: " + ($Scan.reasons -join ' ')) }
    if ($Scan.verdict -eq 'hard' -and -not $Force) { throw ("This app is unlikely to work portably: " + ($Scan.reasons -join ' ') + " (use -Force / 'Build anyway' to try.)") }
    if (-not $Name) { $Name = $Scan.name }
    $Name = Get-MPSafeFileName $Name
    if (-not $Exe) { $Exe = $Scan.mainExe }
    if (-not $Exe) { throw 'No program to start was chosen.' }
    if (-not $PSBoundParameters.ContainsKey('Folders')) { $Folders = @($Scan.folders | Where-Object { $_.checked } | ForEach-Object { @{ base = $_.base; path = $_.path } }) }
    if (-not $PSBoundParameters.ContainsKey('Registry')) { $Registry = @($Scan.registry | Where-Object { $_.checked } | ForEach-Object key) }
    $Folders = @($Folders | Where-Object { $_ }); $Registry = @($Registry | Where-Object { $_ })

    $out = Join-Path $OutDir $Name
    $manifestPath = Join-Path $out 'portable.json'
    $id = ([guid]::NewGuid().ToString('N')).Substring(0, 10)
    if (Test-Path -LiteralPath $out) {
        $hasStuff = [bool](Get-ChildItem -LiteralPath $out -Force | Select-Object -First 1)
        if ($hasStuff -and -not $Update) { throw "$out already exists. Choose another folder, or use Update to refresh it." }
        if ($Update -and (Test-Path $manifestPath)) {
            $old = Get-Content $manifestPath -Raw | ConvertFrom-Json
            $id = $old.id
            if (Test-Path (Join-Path $env:TEMP "MakePortable\$id\session.json")) { throw "$Name is running from that folder right now. Close it first." }
        }
    }
    $appOut = Join-Path $out 'App'
    $dataOut = Join-Path $out 'Data'

    & $say "Copying the app ($(Format-MPSize $Scan.sizeBytes))..."
    if ($Update -and (Test-Path -LiteralPath $appOut)) { Remove-Item -LiteralPath $appOut -Recurse -Force }
    Copy-MPTree $Scan.folder $appOut

    if (-not $NoRuntimes -and $Scan.bundleRuntimes.Count -gt 0) {
        & $say 'Adding the Visual C++ runtime files...'
        $exeDir = Split-Path (Join-Path $appOut $Exe) -Parent
        foreach ($b in $Scan.bundleRuntimes) {
            if ($b.arch -eq $Scan.arch -or -not $Scan.arch) {
                $dest = Join-Path $exeDir $b.dll
                if (-not (Test-Path -LiteralPath $dest)) { Copy-Item -LiteralPath $b.from -Destination $dest }
            }
        }
    }

    New-Item -ItemType Directory -Force -Path $dataOut, (Join-Path $dataOut 'Registry'), (Join-Path $out 'Launcher') | Out-Null
    foreach ($s in 'AppData\Roaming', 'AppData\Local', 'AppData\LocalLow', 'Home', 'Temp') { New-Item -ItemType Directory -Force -Path (Join-Path $dataOut $s) | Out-Null }

    if ($CopyCurrentData) {
        foreach ($f in $Folders) {
            $src = Join-Path (Get-MPBaseFolder $f.base) $f.path
            $dst = Join-Path (Join-Path $dataOut (Get-MPDataSubdir $f.base)) $f.path
            if ((Test-Path -LiteralPath $src) -and -not (Test-Path -LiteralPath $dst)) {
                & $say "Copying your current settings from $src..."
                Copy-MPTree $src $dst
            }
        }
        if ($script:OnWindows) {
            foreach ($k in $Registry) {
                $file = Join-Path (Join-Path $dataOut 'Registry') ((($k -replace '[^A-Za-z0-9]+', '_').Trim('_')) + '.reg')
                if (-not (Test-Path -LiteralPath $file)) {
                    cmd.exe /d /c "reg export `"$k`" `"$file`" /y >nul 2>&1"
                }
            }
        }
    }

    & $say 'Writing the launcher...'
    $manifest = [ordered]@{
        schema = 1
        id = $id
        name = $Name
        exe = $Exe
        args = $Arguments
        workdir = ''
        folders = @($Folders | ForEach-Object { [ordered]@{ base = $_.base; path = $_.path } })
        registry = @($Registry)
        redirectEnv = $true
        env = @{}
        maker = [ordered]@{ app = 'Make Portable'; version = $script:MPVersion; created = (Get-Date).ToString('s'); source = $Scan.folder
                            kind = $Scan.kind; arch = $Scan.arch; verdict = $Scan.verdict; reasons = @($Scan.reasons); warnings = @($Scan.warnings) }
    }
    $utf8 = New-Object Text.UTF8Encoding $false
    [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), $utf8)
    Copy-Item -LiteralPath $script:LauncherSource -Destination (Join-Path $out 'Launcher\launch.ps1') -Force

    $ps = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0Launcher\launch.ps1"'
    $startCmd = "@echo off`r`nstart `"`" $ps %*`r`n"
    $cleanCmd = "@echo off`r`n$ps -Cleanup`r`n"
    $ascii = New-Object Text.ASCIIEncoding
    [IO.File]::WriteAllText((Join-Path $out "Start $Name.cmd"), $startCmd, $ascii)
    [IO.File]::WriteAllText((Join-Path $out 'Clean up this PC.cmd'), $cleanCmd, $ascii)

    $readme = @(
        "$Name - portable copy made by Make Portable $($script:MPVersion) on $(Get-Date -Format 'yyyy-MM-dd')",
        '',
        "Start it with:  Start $Name.cmd",
        '',
        'While it runs, its settings live in the Data folder next to this file, not on the PC.',
        'When you close it, everything it put on the PC is removed and the PC''s own copy',
        '(if that PC also has the app installed) is put back.',
        '',
        'Wait for the app to close fully before you remove the stick. If the stick was pulled',
        'out too early, the PC repairs itself the next time someone signs in to Windows, or',
        "you can run 'Clean up this PC.cmd'.",
        '',
        'Carried on the stick:'
    )
    foreach ($f in $Folders) { $readme += "  folder   %$($f.base)%\$($f.path)" }
    foreach ($k in $Registry) { $readme += "  registry $k" }
    if ($Scan.reasons.Count -gt 0 -or $Scan.warnings.Count -gt 0) { $readme += ''; $readme += 'Notes from the scan:'; foreach ($x in @($Scan.reasons) + @($Scan.warnings)) { $readme += "  - $x" } }
    $readme += ''
    $readme += 'Not covered: Windows'' own usage records (recent files, jump lists, prefetch), and'
    $readme += 'anything the app writes outside the folders above (see Data\new-host-folders.txt).'
    [IO.File]::WriteAllText((Join-Path $out 'README.txt'), ($readme -join "`r`n"), $utf8)

    & $say 'Done.'
    return [pscustomobject]@{ path = $out; name = $Name; id = $id; exe = $Exe; folders = $Folders; registry = $Registry; sizeBytes = (Get-MPFolderSize $out 100000) }
}

Export-ModuleMember -Function Get-MPVersion, Get-MPInstalledApps, Resolve-MPSource, Invoke-MPScan, Find-MPDataLocations, `
    Start-MPWatch, Complete-MPWatch, Invoke-MPTestRun, New-MPPortable, Get-MPPEInfo, ConvertTo-MPFolderEntry, `
    Get-MPCleanName, Format-MPSize, Get-MPFolderSize, Get-MPBaseFolder

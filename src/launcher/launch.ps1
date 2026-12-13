# Make Portable launcher - runs a portable app from a USB stick without leaving
# its settings on the host PC.  Windows PowerShell 5.1+, no other dependencies.
#
#   launch.ps1 [app arguments...]        normal start (used by "Start <Name>.cmd")
#   launch.ps1 -Cleanup                  undo a run that did not finish cleanly
#   launch.ps1 -Recover <sessionDir>     host-side self-repair (RunOnce entry)
#
# What a run does:
#   1. For every data folder in portable.json, moves any host copy aside
#      (<name>.pm-host-<id>) and puts a junction in its place that points at the
#      stick's Data folder.  Apps that ignore %APPDATA% still land on the stick.
#   2. Swaps each listed HKCU registry key: host copy exported + removed, the
#      stick's copy imported.
#   3. Points APPDATA / LOCALAPPDATA / TEMP / TMP at the stick for the app.
#   4. Waits until every process running from App\ has exited.
#   5. Undoes 1-2 in reverse, saving the app's registry keys back to the stick.
# Every step is recorded in a session file on the HOST (in %TEMP%) before it is
# made, and an HKCU RunOnce entry points at a copy of this script, so a run that
# was cut short (crash, power loss, stick pulled out) is repaired on the next
# launch or the next Windows sign-in.

# No param() block on purpose: app arguments such as "-new-window" must reach the
# app untouched instead of being read as PowerShell parameters.
$Cleanup = $false; $Recover = $null; $AppArgs = @()
for ($i = 0; $i -lt $args.Count; $i++) {
    $a = [string]$args[$i]
    if ($i -eq 0 -and $a -ieq '-Cleanup') { $Cleanup = $true }
    elseif ($i -eq 0 -and $a -ieq '-Recover' -and $args.Count -gt 1) { $Recover = [string]$args[1]; break }
    else { $AppArgs += $a }
}

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$RunOnceKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'

# ---------------------------------------------------------------- helpers ---

function Write-Log([string]$msg) {
    if (-not $script:LogFile) { return }
    try {
        if ((Test-Path $script:LogFile) -and (Get-Item $script:LogFile).Length -gt 256KB) {
            Move-Item $script:LogFile "$($script:LogFile).old" -Force
        }
        Add-Content -Path $script:LogFile -Value ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $msg) -Encoding UTF8
    } catch { }
}

function Show-Message([string]$text, [string]$icon = 'Information') {
    Write-Log "MESSAGE: $text"
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show($text, "Make Portable", 'OK', $icon)
    } catch { Write-Host $text }
}

function Get-BaseFolder([string]$base) {
    switch ($base) {
        'APPDATA'      { return [Environment]::GetFolderPath('ApplicationData') }
        'LOCALAPPDATA' { return [Environment]::GetFolderPath('LocalApplicationData') }
        'LOCALLOW'     { return (Join-Path (Split-Path ([Environment]::GetFolderPath('LocalApplicationData')) -Parent) 'LocalLow') }
        'HOME'         { return [Environment]::GetFolderPath('UserProfile') }
        'DOCUMENTS'    { return [Environment]::GetFolderPath('MyDocuments') }
        'PROGRAMDATA'  { return [Environment]::GetFolderPath('CommonApplicationData') }
        default        { throw "Unknown folder base '$base'" }
    }
}

# Where each base lives inside the portable Data folder (shared layout with Nova).
function Get-DataSubdir([string]$base) {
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

function Test-Junction([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) {
        # A junction whose target is gone (stick removed) fails Test-Path; ask the directory API.
        try { $a = [System.IO.File]::GetAttributes($path) } catch { return $false }
        return [bool]($a -band [System.IO.FileAttributes]::ReparsePoint)
    }
    $item = Get-Item -LiteralPath $path -Force
    return [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
}

# Removes ONLY the junction itself, never what it points at.
function Remove-Junction([string]$path) {
    if (-not (Test-Junction $path)) { return }
    cmd.exe /d /c "rmdir `"$path`"" 2>$null | Out-Null
    if (Test-Junction $path) { throw "Could not remove the link at $path" }
}

function New-Junction([string]$link, [string]$target) {
    $out = cmd.exe /d /c "mklink /J `"$link`" `"$target`"" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not link $link -> $target : $out" }
}

function Invoke-Reg([string]$argLine) {
    # Through cmd so reg.exe's chatter is discarded without temp files on the host.
    cmd.exe /d /c "`"$env:SystemRoot\System32\reg.exe`" $argLine >nul 2>&1"
    return $LASTEXITCODE
}
function Test-RegKey([string]$key)              { (Invoke-Reg "query `"$key`"") -eq 0 }
function Export-RegKey([string]$key, [string]$f) { (Invoke-Reg "export `"$key`" `"$f`" /y") -eq 0 }
function Import-RegFile([string]$f)             { (Invoke-Reg "import `"$f`"") -eq 0 }
function Remove-RegKey([string]$key)            { (Invoke-Reg "delete `"$key`" /f") -eq 0 }

function Get-RegFileName([string]$key) { ($key -replace '[^A-Za-z0-9]+', '_').Trim('_') + '.reg' }

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------- session ---

function Save-Session($s) {
    $json = $s | ConvertTo-Json -Depth 6
    $tmp = Join-Path $s.dir 'session.json.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination (Join-Path $s.dir 'session.json') -Force
}

function Read-Session([string]$dir) {
    $f = Join-Path $dir 'session.json'
    if (-not (Test-Path $f)) { return $null }
    $o = Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json
    # Normalise into hashtables / arrays so the same code edits it.
    $s = @{ id = $o.id; dir = $dir; root = $o.root; pid = $o.pid; started = $o.started; runOnce = $o.runOnce
            folders = @(); registry = @() }
    foreach ($f in @($o.folders))  { if ($f) { $s.folders  += @{ host = $f.host; target = $f.target; backup = $f.backup; createdParents = @($f.createdParents | Where-Object { $_ }); linked = [bool]$f.linked } } }
    foreach ($r in @($o.registry)) { if ($r) { $s.registry += @{ key = $r.key; hostBackup = $r.hostBackup; stickFile = $r.stickFile; swapped = [bool]$r.swapped } } }
    return $s
}

# Undo everything a session recorded, newest change first.  Safe to call twice.
function Undo-Session($s) {
    $problems = @()
    $stickThere = $s.root -and (Test-Path -LiteralPath $s.root)

    # Registry: save the app's keys to the stick, then put the host's keys back.
    for ($i = $s.registry.Count - 1; $i -ge 0; $i--) {
        $r = $s.registry[$i]
        try {
            if ($r.swapped -and (Test-RegKey $r.key)) {
                if ($stickThere) {
                    New-Item -ItemType Directory -Force -Path (Split-Path $r.stickFile) | Out-Null
                    if (-not (Export-RegKey $r.key $r.stickFile)) { $problems += "could not save $($r.key) to the stick" }
                }
                [void](Remove-RegKey $r.key)
            }
            if ($r.hostBackup -and (Test-Path -LiteralPath $r.hostBackup)) {
                if (Import-RegFile $r.hostBackup) { Remove-Item -LiteralPath $r.hostBackup -Force }
                else { $problems += "could not restore host key $($r.key) (backup kept at $($r.hostBackup))" }
            }
            Write-Log "registry restored: $($r.key)"
        } catch { $problems += "$($r.key): $($_.Exception.Message)" }
    }

    # Folders: drop the junction, move the host's own folder back.
    for ($i = $s.folders.Count - 1; $i -ge 0; $i--) {
        $f = $s.folders[$i]
        try {
            if (Test-Junction $f.host) { Remove-Junction $f.host }
            if ($f.backup) {
                $bk = Join-Path (Split-Path $f.host -Parent) $f.backup
                if (Test-Path -LiteralPath $bk) {
                    if (Test-Path -LiteralPath $f.host) { $problems += "$($f.host) exists again; host copy left at $bk" }
                    else { Rename-Item -LiteralPath $bk -NewName (Split-Path $f.host -Leaf) }
                }
            }
            foreach ($p in ($f.createdParents | Sort-Object { $_.Length } -Descending)) {
                if ((Test-Path -LiteralPath $p) -and -not (Get-ChildItem -LiteralPath $p -Force | Select-Object -First 1)) {
                    Remove-Item -LiteralPath $p -Force
                }
            }
            Write-Log "folder restored: $($f.host)"
        } catch { $problems += "$($f.host): $($_.Exception.Message)" }
    }

    if ($s.runOnce) { Remove-ItemProperty -Path $RunOnceKey -Name $s.runOnce -ErrorAction SilentlyContinue }
    if ($problems.Count -eq 0) {
        Remove-Item -LiteralPath $s.dir -Recurse -Force -ErrorAction SilentlyContinue
        $parent = Split-Path $s.dir -Parent
        if ((Test-Path $parent) -and -not (Get-ChildItem $parent -Force | Select-Object -First 1)) { Remove-Item $parent -Force -ErrorAction SilentlyContinue }
    } else {
        Write-Log ("undo problems: " + ($problems -join '; '))
    }
    return ,$problems
}

# Any unexpected error: log it and tell the user instead of vanishing silently.
trap {
    Write-Log ("fatal: " + $_.Exception.Message + " at line " + $_.InvocationInfo.ScriptLineNumber)
    if (-not $Recover) { Show-Message ("Make Portable hit an error:`n`n" + $_.Exception.Message) 'Error' }
    exit 1
}

# ------------------------------------------------------------ recover mode ---
# Runs from the HOST copy of this script; the stick may be gone.

if ($Recover) {
    $s = Read-Session $Recover
    if ($s) {
        $script:LogFile = Join-Path $Recover 'recover.log'
        $alive = $false
        try { $alive = [bool](Get-Process -Id $s.pid -ErrorAction SilentlyContinue) } catch { }
        if (-not $alive) { [void](Undo-Session $s) }
    }
    exit 0
}

# ------------------------------------------------------------- normal mode ---

$Root      = Split-Path $PSScriptRoot -Parent
$Manifest  = Get-Content (Join-Path $Root 'portable.json') -Raw -Encoding UTF8 | ConvertFrom-Json
foreach ($p in @{ args = ''; workdir = ''; folders = @(); registry = @(); env = $null }.GetEnumerator()) {
    if (-not $Manifest.PSObject.Properties[$p.Key]) { $Manifest | Add-Member -NotePropertyName $p.Key -NotePropertyValue $p.Value }
}
$AppDir    = Join-Path $Root 'App'
$DataDir   = Join-Path $Root 'Data'
$script:LogFile = Join-Path $DataDir 'launcher.log'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

$HostTemp   = [IO.Path]::GetTempPath()
$SessionDir = Join-Path $HostTemp ("MakePortable\" + $Manifest.id)
$AppPrefix  = $AppDir.TrimEnd('\') + '\'

function Get-AppProcesses {
    @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null
        try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($AppPrefix, [StringComparison]::OrdinalIgnoreCase)
    })
}

function Start-App([hashtable]$envOverrides) {
    $exe = Join-Path $AppDir $Manifest.exe
    if (-not (Test-Path -LiteralPath $exe)) { throw "The app's program file is missing: $exe" }
    $saved = @{}
    foreach ($k in $envOverrides.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process'); [Environment]::SetEnvironmentVariable($k, $envOverrides[$k], 'Process') }
    try {
        $all = @()
        if ($Manifest.args) { $all += [string]$Manifest.args }
        if ($AppArgs) { $all += ($AppArgs | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) }
        $wd = $AppDir
        if ($Manifest.workdir) { $wd = Join-Path $AppDir $Manifest.workdir } else { $wd = Split-Path $exe -Parent }
        if ($all.Count -gt 0) { return Start-Process -FilePath $exe -ArgumentList ($all -join ' ') -WorkingDirectory $wd -PassThru }
        return Start-Process -FilePath $exe -WorkingDirectory $wd -PassThru
    } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
    }
}

# 0. Already running from this stick?  Then just open it again: never undo a
#    run whose app is still open.
if (@(Get-AppProcesses).Count -gt 0) {
    if ($Cleanup) { Show-Message "$($Manifest.name) is still open. Close it first, then run the clean-up again." 'Warning'; exit 1 }
    Write-Log "already running; passing the launch through"
    try { [void](Start-App @{}) } catch { Show-Message "Could not start $($Manifest.name):`n`n$($_.Exception.Message)" 'Error'; exit 1 }
    exit 0
}

# Leftovers from an earlier run that did not finish (or -Cleanup).
$old = Read-Session $SessionDir
if ($old) {
    Write-Log "cleaning up an earlier run that did not finish"
    $problems = Undo-Session $old
    if ($problems.Count -gt 0) {
        Show-Message ("Make Portable could not fully tidy up an earlier run:`n`n" + ($problems -join "`n")) 'Warning'
        exit 1
    }
}
if ($Cleanup) { Show-Message "Clean-up finished. Nothing from $($Manifest.name) is left on this PC."; exit 0 }

# 1. Record the session on the host and arm the self-repair entry.
New-Item -ItemType Directory -Force -Path $SessionDir | Out-Null
Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $SessionDir 'launch.ps1') -Force
$runOnceName = "MakePortable-" + $Manifest.id
$session = @{ id = $Manifest.id; dir = $SessionDir; root = $Root; pid = $PID; started = (Get-Date).ToString('o');
              runOnce = $runOnceName; folders = @(); registry = @() }
Save-Session $session
$repairCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$SessionDir\launch.ps1`" -Recover `"$SessionDir`""
# Never New-Item -Force an existing key: that would wipe other programs' RunOnce entries.
if (-not (Test-Path $RunOnceKey)) { New-Item -Path $RunOnceKey -Force | Out-Null }
Set-ItemProperty -Path $RunOnceKey -Name $runOnceName -Value $repairCmd

$isAdmin = Test-IsAdmin
$skipped = @()

try {
    # 2. Data folders -> junctions onto the stick.
    foreach ($entry in @($Manifest.folders)) {
        if (-not $entry) { continue }
        $hostBase = Get-BaseFolder $entry.base
        $hostPath = Join-Path $hostBase $entry.path
        $target   = Join-Path (Join-Path $DataDir (Get-DataSubdir $entry.base)) $entry.path
        New-Item -ItemType Directory -Force -Path $target | Out-Null

        $rec = @{ host = $hostPath; target = $target; backup = $null; createdParents = @(); linked = $false }
        $session.folders += $rec

        if (Test-Junction $hostPath) { Remove-Junction $hostPath }            # stale link from elsewhere
        if (Test-Path -LiteralPath $hostPath) {
            $rec.backup = (Split-Path $hostPath -Leaf) + ".pm-host-" + $Manifest.id
            Save-Session $session
            try { Rename-Item -LiteralPath $hostPath -NewName $rec.backup }
            catch {
                $rec.backup = $null; Save-Session $session
                throw "This PC's own copy of $($entry.path) is in use (is $($Manifest.name) already open from this PC?). Close it and try again."
            }
        }
        # Parent folders we have to create are removed again afterwards.
        $parent = Split-Path $hostPath -Parent
        $toCreate = @()
        while ($parent -and -not (Test-Path -LiteralPath $parent)) { $toCreate += $parent; $parent = Split-Path $parent -Parent }
        $rec.createdParents = $toCreate
        Save-Session $session
        foreach ($p in ($toCreate | Sort-Object { $_.Length })) { New-Item -ItemType Directory -Path $p | Out-Null }
        New-Junction $hostPath $target
        $rec.linked = $true
        Save-Session $session
        Write-Log "linked $hostPath -> $target"
    }

    # 3. Registry keys.
    foreach ($key in @($Manifest.registry)) {
        if (-not $key) { continue }
        if ($key -match '^(HKLM|HKEY_LOCAL_MACHINE)' -and -not $isAdmin) { $skipped += $key; continue }
        $stickFile = Join-Path (Join-Path $DataDir 'Registry') (Get-RegFileName $key)
        $rec = @{ key = $key; hostBackup = $null; stickFile = $stickFile; swapped = $false }
        $session.registry += $rec
        if (Test-RegKey $key) {
            $rec.hostBackup = Join-Path $SessionDir ("host-" + (Get-RegFileName $key))
            if (-not (Export-RegKey $key $rec.hostBackup)) { throw "Could not back up this PC's registry key $key" }
            Save-Session $session
            [void](Remove-RegKey $key)
        }
        $rec.swapped = $true
        Save-Session $session
        if (Test-Path -LiteralPath $stickFile) {
            if (-not (Import-RegFile $stickFile)) { throw "Could not load the saved settings for $key" }
        }
        Write-Log "registry swapped in: $key"
    }
} catch {
    $why = $_.Exception.Message
    Write-Log "setup failed: $why"
    $problems = Undo-Session $session
    $extra = ''
    if ($problems.Count -gt 0) { $extra = "`n`nAlso, some changes could not be undone:`n" + ($problems -join "`n") }
    Show-Message "Could not start $($Manifest.name):`n`n$why$extra" 'Error'
    exit 1
}

# 4. Start the app with the stick's folders in its environment.
$tempDir = Join-Path $DataDir 'Temp'
New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
$envOverrides = @{ TEMP = $tempDir; TMP = $tempDir }
if (-not ($Manifest.PSObject.Properties['redirectEnv'] -and $Manifest.redirectEnv -eq $false)) {
    $envOverrides['APPDATA']      = Join-Path $DataDir 'AppData\Roaming'
    $envOverrides['LOCALAPPDATA'] = Join-Path $DataDir 'AppData\Local'
    foreach ($v in $envOverrides.Values) { New-Item -ItemType Directory -Force -Path $v | Out-Null }
}
if ($Manifest.env) {
    foreach ($p in $Manifest.env.PSObject.Properties) { $envOverrides[$p.Name] = ($p.Value -replace '\{ROOT\}', $Root -replace '\{DATA\}', $DataDir) }
}

# What the PC's AppData looked like before, to report new folders the app makes.
$watchBases = @('APPDATA', 'LOCALAPPDATA', 'LOCALLOW')
$before = @{}
foreach ($b in $watchBases) { $bp = Get-BaseFolder $b; if (Test-Path $bp) { $before[$b] = @(Get-ChildItem -LiteralPath $bp -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object Name) } }

$exitInfo = ''
try {
    $proc = Start-App $envOverrides
    Write-Log "started $($Manifest.exe) (pid $($proc.Id))"
    # 5. Wait for the app, and anything else it started from App\, to finish.
    try { $proc.WaitForExit() } catch { }
    $quiet = 0
    while ($quiet -lt 2) {
        Start-Sleep -Seconds 2
        if (@(Get-AppProcesses).Count -gt 0) { $quiet = 0 } else { $quiet++ }
    }
    Write-Log "app closed"
} catch {
    $exitInfo = $_.Exception.Message
    Write-Log "start failed: $exitInfo"
}

# Anything new in the PC's AppData during the run is worth knowing about.
$newFolders = @()
foreach ($b in $watchBases) {
    $bp = Get-BaseFolder $b
    if (-not $before.ContainsKey($b) -or -not (Test-Path $bp)) { continue }
    foreach ($d in (Get-ChildItem -LiteralPath $bp -Directory -Force -ErrorAction SilentlyContinue)) {
        if ($before[$b] -notcontains $d.Name -and $d.Name -notlike '*.pm-host-*') { $newFolders += "$b\$($d.Name)" }
    }
}

# 6. Put the PC back the way it was.
$problems = Undo-Session $session
Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue

if ($newFolders.Count -gt 0) {
    $report = Join-Path $DataDir 'new-host-folders.txt'
    $lines = @("Folders that appeared on the PC while $($Manifest.name) ran ($(Get-Date -Format 'yyyy-MM-dd HH:mm')).",
               "If one belongs to the app, add it to 'folders' in portable.json (or re-run Make Portable) so it travels on the stick:") + $newFolders
    Set-Content -Path $report -Value $lines -Encoding UTF8
    Write-Log ("new host folders: " + ($newFolders -join ', '))
}
if ($skipped.Count -gt 0) { Write-Log ("skipped machine-wide keys (not admin): " + ($skipped -join ', ')) }

if ($exitInfo) { Show-Message "Could not start $($Manifest.name):`n`n$exitInfo" 'Error'; exit 1 }
if ($problems.Count -gt 0) {
    Show-Message ("$($Manifest.name) closed, but some things could not be put back:`n`n" + ($problems -join "`n") +
                  "`n`nRun 'Clean up this PC.cmd' on the stick to try again.") 'Warning'
    exit 1
}
exit 0

# Make Portable command line.  Run "mp help" for usage.
# No param() block: options such as --out must not be taken as PowerShell's own -OutVariable etc.
$Rest = @($args)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'MakePortable.psm1') -Force -DisableNameChecking

function Show-Usage {
@"
Make Portable $(Get-MPVersion) - make a Windows app run from a USB stick.

  mp list                               installed apps it can look at
  mp scan  <folder|exe|app name>        check how portable an app can be
  mp watch <folder|exe|app name>        run the app once and see where it saves things
  mp build <folder|exe|app name> --out <folder> [options]

build options:
  --name <text>        name of the portable copy (default: the app's name)
  --exe <path>         program to start, relative to the app folder
  --args <text>        arguments passed to the program every time
  --folder <path>      extra data folder to carry, e.g. %APPDATA%\Foo (repeatable)
  --reg <key>          extra HKCU registry key to carry (repeatable)
  --only               carry only the --folder/--reg items, not the scan's guesses
  --watch              do a test run first and include what it creates
  --no-data            start empty instead of copying this PC's current settings
  --no-runtimes        do not copy Visual C++ runtime files in
  --force              build even if the scan says it is unlikely to work
  --update             refresh the App folder of an existing portable copy, keep its data
  --json               machine-readable output (scan, watch and build)
"@
}

function Get-Opt([string]$name) { $i = [Array]::IndexOf($script:args2, $name); if ($i -ge 0 -and $i + 1 -lt $script:args2.Count) { return $script:args2[$i + 1] } return $null }
function Get-Opts([string]$name) { $v = @(); for ($i = 0; $i -lt $script:args2.Count - 1; $i++) { if ($script:args2[$i] -eq $name) { $v += $script:args2[$i + 1] } } return $v }
function Test-Flag([string]$name) { return ($script:args2 -contains $name) }

function Write-Scan($s) {
    $colour = @{ easy = 'Green'; medium = 'Yellow'; hard = 'Red'; blocked = 'Red' }[$s.verdict]
    Write-Host ""
    Write-Host "$($s.name)  ($($s.kind), $($s.arch), $(Format-MPSize $s.sizeBytes), $($s.fileCount) files)"
    Write-Host "Verdict: $($s.verdict.ToUpper())" -ForegroundColor $colour
    Write-Host "Program: $($s.mainExe)"
    foreach ($x in $s.reasons)  { Write-Host "  - $x" }
    foreach ($x in $s.warnings) { Write-Host "  ! $x" -ForegroundColor Yellow }
    foreach ($x in $s.notes)    { Write-Host "  . $x" -ForegroundColor DarkGray }
    Write-Host "Data it keeps:"
    if (-not $s.folders.Count -and -not $s.registry.Count) { Write-Host "  (nothing found yet - try 'mp watch')" }
    foreach ($f in $s.folders)  { Write-Host ("  [{0}] %{1}%\{2}  ({3}; {4})" -f $(if ($f.checked) { 'x' } else { ' ' }), $f.base, $f.path, (Format-MPSize $f.sizeBytes), $f.why) }
    foreach ($k in $s.registry) { Write-Host ("  [{0}] {1}" -f $(if ($k.checked) { 'x' } else { ' ' }), $k.key) }
}

function Add-WatchResults($scan) {
    if (-not $scan.mainExe) { throw 'No program found to run.' }
    Write-Host "Starting $($scan.mainExe). Use it briefly (change a setting), then close it..." -ForegroundColor Cyan
    $before = Start-MPWatch
    Invoke-MPTestRun -Exe (Join-Path $scan.folder $scan.mainExe) -InstallDir $scan.folder
    $found = Complete-MPWatch -Before $before -InstallDir $scan.folder
    foreach ($f in $found.folders) {
        if (-not ($scan.folders | Where-Object { $_.base -eq $f.base -and $_.path -ieq $f.path })) { $scan.folders += $f }
    }
    foreach ($k in $found.registry) {
        if (-not ($scan.registry | Where-Object { $_.key -ieq $k.key })) { $scan.registry += $k }
    }
    return $found
}

$script:args2 = @($Rest | Where-Object { $_ -ne $null })
if ($script:args2.Count -eq 0 -or $script:args2[0] -in 'help', '-h', '--help', '/?') { Show-Usage; exit 0 }
$cmd = $script:args2[0].ToLowerInvariant()
$target = $(if ($script:args2.Count -gt 1 -and -not $script:args2[1].StartsWith('--')) { $script:args2[1] } else { $null })
$json = Test-Flag '--json'

try {
    switch ($cmd) {
        'list' {
            $apps = Get-MPInstalledApps
            if ($json) { $apps | ConvertTo-Json -Depth 3; break }
            $apps | Format-Table Name, Version, Publisher, Location -AutoSize | Out-String -Width 220 | Write-Host
        }
        'scan' {
            if (-not $target) { throw 'Say which app to scan.' }
            $scan = Invoke-MPScan -Source (Resolve-MPSource $target)
            if ($json) { $scan | ConvertTo-Json -Depth 5 } else { Write-Scan $scan }
        }
        'watch' {
            if (-not $target) { throw 'Say which app to watch.' }
            $scan = Invoke-MPScan -Source (Resolve-MPSource $target) -Quick
            $found = Add-WatchResults $scan
            if ($json) { $found | ConvertTo-Json -Depth 4 } else {
                Write-Host "The test run created:"
                if (-not $found.folders.Count -and -not $found.registry.Count) { Write-Host '  nothing new (it may have used folders that already existed)' }
                foreach ($f in $found.folders) { Write-Host "  %$($f.base)%\$($f.path)" }
                foreach ($k in $found.registry) { Write-Host "  $($k.key)" }
            }
        }
        'build' {
            if (-not $target) { throw 'Say which app to build.' }
            $out = Get-Opt '--out'
            if (-not $out) { throw 'Say where to put it with --out <folder> (for example your USB stick).' }
            $scan = Invoke-MPScan -Source (Resolve-MPSource $target)
            if (Test-Flag '--watch') { [void](Add-WatchResults $scan) }
            $p = @{ Scan = $scan; OutDir = $out; CopyCurrentData = -not (Test-Flag '--no-data'); NoRuntimes = (Test-Flag '--no-runtimes')
                    Force = (Test-Flag '--force'); Update = (Test-Flag '--update'); Progress = { param($m) if (-not $json) { Write-Host $m } } }
            if (Get-Opt '--name') { $p.Name = Get-Opt '--name' }
            if (Get-Opt '--exe')  { $p.Exe = Get-Opt '--exe' }
            if (Get-Opt '--args') { $p.Arguments = Get-Opt '--args' }
            $extraF = @(Get-Opts '--folder' | ForEach-Object { ConvertTo-MPFolderEntry $_ })
            $extraR = @(Get-Opts '--reg')
            if ((Test-Flag '--only')) { $p.Folders = $extraF; $p.Registry = $extraR }
            elseif ($extraF.Count -or $extraR.Count) {
                $p.Folders = @($scan.folders | Where-Object { $_.checked } | ForEach-Object { @{ base = $_.base; path = $_.path } }) + $extraF
                $p.Registry = @($scan.registry | Where-Object { $_.checked } | ForEach-Object key) + $extraR
            }
            if (-not $json) { Write-Scan $scan; Write-Host '' }
            $res = New-MPPortable @p
            if ($json) { $res | ConvertTo-Json -Depth 4 } else {
                Write-Host ''
                Write-Host "Portable copy ready: $($res.path)  ($(Format-MPSize $res.sizeBytes))" -ForegroundColor Green
                Write-Host "Start it with: `"$($res.path)\Start $($res.name).cmd`""
            }
        }
        default { Show-Usage; exit 2 }
    }
} catch {
    if ($json) { @{ error = $_.Exception.Message } | ConvertTo-Json } else { Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red }
    exit 1
}

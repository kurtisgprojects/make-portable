# End-to-end test on a real Windows PC.  Safe: it only touches its own test app
# (PMTestApp), its own temp folders and HKCU\Software\PMTestApp, and removes
# them all at the end.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Windows.ps1
#
# The test app is compiled here from C#.  It finds its settings folder the way
# native apps do (SHGetKnownFolderPath via Environment.GetFolderPath, which
# ignores %APPDATA%), counts its runs in a file there and in HKCU, and can be
# told to keep running so a crash can be simulated.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src\MakePortable.psm1') -Force -DisableNameChecking

$work = Join-Path $env:TEMP ("pm-test-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$appDir = Join-Path $work 'PMTestApp'
$stick = Join-Path $work 'stick'
$hostData = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'PMTestApp'
$regKey = 'HKCU:\Software\PMTestApp'
$runOnce = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
$pass = 0; $fail = 0

function Check([string]$what, [bool]$ok, [string]$detail = '') {
    if ($ok) { $script:pass++; Write-Host "  PASS  $what" -ForegroundColor Green }
    else { $script:fail++; Write-Host "  FAIL  $what  $detail" -ForegroundColor Red }
}
function Is-Junction($p) { try { [bool]([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) } catch { $false } }
function Read-Reg($f) { if (Test-Path $f) { Get-Content $f -Raw } else { '' } }
function Read-Count($dir) { $f = Join-Path $dir 'count.txt'; if (Test-Path $f) { (Get-Content $f -Raw).Trim() } else { '' } }
function Run-Launcher($root, [string[]]$extra = @()) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + (Join-Path $root 'Launcher\launch.ps1') + '"')) + $extra
    return Start-Process powershell.exe -ArgumentList $a -WindowStyle Hidden -PassThru
}

if ((Test-Path $hostData) -or (Test-Path $regKey)) { throw "PMTestApp data already exists on this PC; remove $hostData and $regKey first." }

try {
    Write-Host "Building the test app..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $appDir, $stick | Out-Null
    $cs = @'
using System; using System.IO; using System.Threading; using Microsoft.Win32;
public static class PMTestApp {
    public static int Main(string[] args) {
        string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "PMTestApp");
        Directory.CreateDirectory(dir);
        string f = Path.Combine(dir, "count.txt");
        int n = 0; if (File.Exists(f)) int.TryParse(File.ReadAllText(f).Trim(), out n);
        File.WriteAllText(f, (n + 1).ToString());
        using (RegistryKey k = Registry.CurrentUser.CreateSubKey(@"Software\PMTestApp")) {
            object v = k.GetValue("Runs"); int r = 0; if (v != null) int.TryParse(v.ToString(), out r);
            k.SetValue("Runs", (r + 1).ToString());
        }
        File.WriteAllText(Path.Combine(Path.GetTempPath(), "pmtestapp-temp.txt"), "x");
        int wait = 1; if (args.Length > 0) int.TryParse(args[0], out wait);
        Thread.Sleep(wait * 1000);
        return 0;
    }
}
'@
    Add-Type -TypeDefinition $cs -OutputAssembly (Join-Path $appDir 'PMTestApp.exe') -OutputType WindowsApplication

    # The PC's own copy of the app's data, which must survive untouched.
    New-Item -ItemType Directory -Force -Path $hostData | Out-Null
    Set-Content (Join-Path $hostData 'count.txt') 'host-copy'
    New-Item $regKey -Force | Out-Null; Set-ItemProperty $regKey -Name Runs -Value 'host-copy'

    Write-Host "Scan" -ForegroundColor Cyan
    $scan = Invoke-MPScan -Source (Resolve-MPSource $appDir)
    Check 'main program found' ($scan.mainExe -eq 'PMTestApp.exe') $scan.mainExe
    Check 'settings folder found' ([bool]($scan.folders | Where-Object { $_.base -eq 'APPDATA' -and $_.path -eq 'PMTestApp' }))
    Check 'registry key found' ([bool]($scan.registry | Where-Object { $_.key -eq 'HKCU\Software\PMTestApp' }))
    Check 'verdict is medium (uses registry)' ($scan.verdict -eq 'medium') $scan.verdict
    Check '.NET Framework app noted' ([bool]($scan.notes -match 'NET Framework'))

    Write-Host "Build" -ForegroundColor Cyan
    $res = New-MPPortable -Scan $scan -OutDir $stick -CopyCurrentData
    $root = $res.path
    Check 'portable folder made' (Test-Path (Join-Path $root 'Start PMTestApp.cmd'))
    Check 'app copied' (Test-Path (Join-Path $root 'App\PMTestApp.exe'))
    Check 'current settings copied' ((Read-Count (Join-Path $root 'Data\AppData\Roaming\PMTestApp')) -eq 'host-copy')
    # Start the stick copy fresh so counts are easy to check.
    Set-Content (Join-Path $root 'Data\AppData\Roaming\PMTestApp\count.txt') '0'
    Remove-Item (Join-Path $root 'Data\Registry\*') -Force

    Write-Host "Run 1" -ForegroundColor Cyan
    $p = Run-Launcher $root; $p.WaitForExit();
    $log = ''; if (Test-Path "$root\Data\launcher.log") { $log = Get-Content "$root\Data\launcher.log" -Raw }
    Check 'launcher exit code 0' ($p.ExitCode -eq 0) "code $($p.ExitCode); log: $log"
    Check 'stick count is 1' ((Read-Count (Join-Path $root 'Data\AppData\Roaming\PMTestApp')) -eq '1')
    Check 'host folder back, not a link' ((Test-Path $hostData) -and -not (Is-Junction $hostData))
    Check 'host data untouched' ((Read-Count $hostData) -eq 'host-copy')
    Check 'host registry untouched' ((Get-ItemProperty $regKey).Runs -eq 'host-copy')
    $regFile = Join-Path $root 'Data\Registry\HKCU_Software_PMTestApp.reg'
    Check 'registry saved to stick' ((Read-Reg $regFile) -match '"Runs"="1"')
    Check 'temp file went to the stick, not the PC' (-not (Test-Path (Join-Path $env:TEMP 'pmtestapp-temp.txt')))
    Check 'no RunOnce entry left' (-not (Get-ItemProperty $runOnce -Name "MakePortable-$($res.id)" -ErrorAction SilentlyContinue))
    Check 'no session left' (-not (Test-Path (Join-Path $env:TEMP "MakePortable\$($res.id)")))
    Check 'no host-backup folder left' (-not (Get-ChildItem (Split-Path $hostData) -Filter 'PMTestApp.pm-host-*' -Force))

    Write-Host "Run 2 (settings persist)" -ForegroundColor Cyan
    $p = Run-Launcher $root; $p.WaitForExit()
    Check 'stick count is 2' ((Read-Count (Join-Path $root 'Data\AppData\Roaming\PMTestApp')) -eq '2')
    Check 'registry on stick is 2' ((Read-Reg $regFile) -match '"Runs"="2"')
    Check 'host still untouched' (((Read-Count $hostData) -eq 'host-copy') -and ((Get-ItemProperty $regKey).Runs -eq 'host-copy'))

    Write-Host "Run 3a (started again while already open)" -ForegroundColor Cyan
    $p1 = Run-Launcher $root @('8')
    $deadline = (Get-Date).AddSeconds(20)
    while (-not (Is-Junction $hostData) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
    Start-Sleep -Seconds 2
    $p2 = Run-Launcher $root; [void]$p2.WaitForExit(15000)
    Check 'second start exits cleanly' ($p2.HasExited -and $p2.ExitCode -eq 0)
    Check 'first run still linked after second start' (Is-Junction $hostData)
    $p1.WaitForExit()
    Check 'both starts counted on the stick (4)' ((Read-Count (Join-Path $root 'Data\AppData\Roaming\PMTestApp')) -eq '4')
    Check 'host restored after both' ((-not (Is-Junction $hostData)) -and ((Read-Count $hostData) -eq 'host-copy') -and ((Get-ItemProperty $regKey).Runs -eq 'host-copy'))

    Write-Host "Run 4 (crash: launcher and app killed mid-run)" -ForegroundColor Cyan
    $p = Run-Launcher $root @('30')
    $deadline = (Get-Date).AddSeconds(20)
    while (-not (Is-Junction $hostData) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
    Start-Sleep -Seconds 2
    Check 'during the run the PC folder is a link to the stick' (Is-Junction $hostData)
    Stop-Process -Id $p.Id -Force
    Get-Process PMTestApp -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 1
    $sess = Join-Path $env:TEMP "MakePortable\$($res.id)"
    $ro = (Get-ItemProperty $runOnce -ErrorAction SilentlyContinue)."MakePortable-$($res.id)"
    Check 'self-repair entry armed in RunOnce' ([bool]$ro)
    Check 'session record kept on the PC' (Test-Path (Join-Path $sess 'session.json'))
    # What Windows would run at the next sign-in:
    $rp = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + (Join-Path $sess 'launch.ps1') + '"'), '-Recover', ('"' + $sess + '"')) -WindowStyle Hidden -PassThru
    $rp.WaitForExit()
    Check 'after repair: host folder back' ((Test-Path $hostData) -and -not (Is-Junction $hostData) -and ((Read-Count $hostData) -eq 'host-copy'))
    Check 'after repair: host registry back' ((Get-ItemProperty $regKey).Runs -eq 'host-copy')
    Check 'after repair: stick kept the crashed run (count 5)' ((Read-Count (Join-Path $root 'Data\AppData\Roaming\PMTestApp')) -eq '5')
    Check 'after repair: RunOnce cleared' (-not (Get-ItemProperty $runOnce -ErrorAction SilentlyContinue)."MakePortable-$($res.id)")
    Check 'after repair: session cleared' (-not (Test-Path $sess))

    Write-Host "Run 5 (PC without the app installed)" -ForegroundColor Cyan
    Remove-Item $hostData -Recurse -Force; Remove-Item $regKey -Recurse -Force
    $p = Run-Launcher $root; $p.WaitForExit()
    Check 'stick count is 6' ((Read-Count (Join-Path $root 'Data\AppData\Roaming\PMTestApp')) -eq '6')
    Check 'nothing left on the PC (folder)' (-not (Test-Path $hostData) -and -not (Is-Junction $hostData))
    Check 'nothing left on the PC (registry)' (-not (Test-Path $regKey))

    Write-Host "Command line" -ForegroundColor Cyan
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'src\mp.ps1') scan $appDir --json | Out-String
    $j = $out | ConvertFrom-Json
    Check 'mp scan --json works' ($j.mainExe -eq 'PMTestApp.exe') $out
    $cliOut = Join-Path $work 'cli'
    $o = & cmd.exe /d /c "`"$(Join-Path $repo 'mp.cmd')`" build `"$appDir`" --out `"$cliOut`" --name CliCopy --no-data 2>&1" | Out-String
    Check 'mp build --out works' (Test-Path (Join-Path $cliOut 'CliCopy\Start CliCopy.cmd')) $o
    # Other programs' RunOnce entries must survive a launch.
    Set-ItemProperty $runOnce -Name 'MPTestKeepMe' -Value 'cmd /c rem'
    $p = Run-Launcher $root; $p.WaitForExit()
    Check "other programs' RunOnce entries kept" ((Get-ItemProperty $runOnce -Name 'MPTestKeepMe' -ErrorAction SilentlyContinue).MPTestKeepMe -eq 'cmd /c rem')
    Remove-ItemProperty $runOnce -Name 'MPTestKeepMe' -ErrorAction SilentlyContinue
} finally {
    Get-Process PMTestApp -ErrorAction SilentlyContinue | Stop-Process -Force
    if (Is-Junction $hostData) { cmd /c rmdir "$hostData" | Out-Null }
    Get-ChildItem (Split-Path $hostData) -Filter 'PMTestApp*' -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force
    Remove-Item $regKey -Recurse -Force -ErrorAction SilentlyContinue
    Remove-ItemProperty $runOnce -Name 'MPTestKeepMe' -ErrorAction SilentlyContinue
    Get-Item $runOnce -ErrorAction SilentlyContinue | ForEach-Object { $_.GetValueNames() | Where-Object { $_ -like 'MakePortable-*' } | ForEach-Object { Remove-ItemProperty $runOnce -Name $_ } }
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $env:TEMP 'pmtestapp-temp.txt') -Force -ErrorAction SilentlyContinue
}
Write-Host ""
Write-Host "$pass passed, $fail failed" -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
exit $fail

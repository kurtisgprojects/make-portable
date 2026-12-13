# Make Portable

Turn an installed Windows desktop app into a copy that runs from a USB stick and
leaves nothing behind on the PC you plug it into.

Make Portable is plain PowerShell 5.1 and WinForms, which come with every
Windows 10 and 11 PC. There is nothing to install and no background service. It
uses almost no memory while your app runs.

## How it works

1. **Scan.** Point it at an installed app (or its folder or `.exe`). It finds the
   main program, reads each program file's import table, and looks for the app's
   settings folders in AppData, LocalLow, ProgramData, Documents and `~\.name`
   folders, and for its registry keys in `HKCU\Software`. Then it gives a verdict:

   | Verdict | Meaning |
   |---|---|
   | **Easy** | Folder-based app that keeps its settings in AppData (most Electron apps and many tools). Works well. |
   | **Doable** | Also keeps settings in the registry, has Explorer add-ons, uses ProgramData, or needs the Visual C++ runtime (copied in for you). Works, with notes. |
   | **Hard** | Installs a Windows service or drivers, or needs a runtime (Java, .NET 5+, other DLLs) that each PC must have installed. Not built unless you choose "Build anyway". |
   | **Cannot** | Microsoft Store (MSIX) apps, or folders with no program. |

2. **Watch a test run (optional).** If the scan cannot tell where the app keeps
   its data, Make Portable starts the app normally, you use it for a moment and
   close it, and it lists the folders and registry keys that run created.

3. **Build.** It writes a folder like this to your stick:

   ```
   <App>\
     Start <App>.cmd          start the app from here
     Clean up this PC.cmd     undo an interrupted run by hand
     portable.json            what to redirect (editable)
     README.txt
     App\                     copy of the program files
     Data\AppData\Roaming\    the app's settings, kept on the stick
     Data\AppData\Local\
     Data\AppData\LocalLow\
     Data\Home\               ~\.name folders and Documents
     Data\ProgramData\
     Data\Registry\           the app's HKCU keys as .reg files
     Data\Temp\               the app's temp files (emptied after each run)
     Launcher\launch.ps1
   ```

## What the launcher does on each run

1. Each data folder on the PC (for example `%APPDATA%\MyApp`) is moved aside if
   the PC has its own copy, and replaced by a directory junction pointing at the
   stick. This also catches apps that ignore `%APPDATA%` and ask Windows for the
   folder directly, which most native and Electron apps do.
2. Each registry key is swapped: the PC's copy is exported and removed, and the
   stick's copy is imported.
3. The app starts with `APPDATA`, `LOCALAPPDATA`, `TEMP` and `TMP` pointing at the
   stick.
4. The launcher waits until every process started from `App\` has exited, then
   reverses steps 1 and 2. The app's registry keys are saved back to the stick,
   and the PC's own folders and keys are put back exactly as they were.

**If the stick is pulled out mid-run, or the PC crashes:** every change is
recorded in a session file on the PC before it is made. A copy of the launcher
sits next to it, and a one-time `RunOnce` entry points at it. At the next Windows
sign-in, the PC repairs itself even without the stick. Starting the app from the
stick again, or running `Clean up this PC.cmd`, does the same.

No admin rights are needed. Machine-wide (`HKLM`) keys are only swapped when the
launcher runs as administrator.

## Use

Double-click **`Make Portable.cmd`**, pick the app, then click **Scan**. Tick what
to carry, choose the stick and click **Make portable**.

There is also a command line (`mp.cmd`) for scripts and for Nova:

```
mp list                                   installed apps
mp scan "Notepad++"                       verdict, program, data locations
mp scan "C:\Tools\MyApp" --json           the same as JSON
mp watch "MyApp"                          test run, lists what it created
mp build "MyApp" --out E:\PortableApps    make the portable copy
mp build "MyApp" --out E:\PortableApps --update   refresh the program, keep settings
```

`mp help` lists every option (`--folder`, `--reg`, `--exe`, `--args`,
`--no-data`, `--force` and more).

The engine is a PowerShell module (`src\MakePortable.psm1`). Its functions are
`Get-MPInstalledApps`, `Resolve-MPSource`, `Invoke-MPScan`, `Start-MPWatch`,
`Complete-MPWatch` and `New-MPPortable`. Other tools can reuse it.

## Limits

- Windows services, drivers, shell extensions, file associations, scheduled
  tasks and anything that needs installing into Windows cannot travel on a stick.
  The scan flags these instead of building something broken.
- Apps that need Java, the .NET 5+ runtime or other system runtimes only work
  on PCs that already have them installed. The Visual C++ runtime is the
  exception: Make Portable copies its DLLs in next to the app, which Microsoft
  allows.
- Windows' own usage records (recent files, jump lists, prefetch) are not touched.
- If the stick's drive letter changes, apps that store absolute paths in their
  settings may need to re-find their files.
- If the PC already has the same app open, close it first. The launcher will
  tell you if it cannot move the PC's copy aside.
- Close the app and wait about five seconds before you remove the stick.

## Testing

`tests\Test-Windows.ps1` builds a small test app, makes it portable, and checks
four things on a real PC: settings persist on the stick, the PC's own copy of the
app's data and registry is untouched, an interrupted run (launcher and app killed
mid-run) is repaired by the self-repair entry, and nothing is left on a PC that
never had the app.

```
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Windows.ps1
```

## Licence

ISC. See [LICENSE](LICENSE).

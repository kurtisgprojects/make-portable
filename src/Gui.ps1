# Make Portable window (WinForms, ships with Windows).
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'MakePortable.psm1') -Force -DisableNameChecking
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

$bg = [Drawing.Color]::FromArgb(22, 24, 29); $panel = [Drawing.Color]::FromArgb(32, 35, 42)
$fg = [Drawing.Color]::FromArgb(232, 234, 240); $dim = [Drawing.Color]::FromArgb(150, 156, 170)
$accent = [Drawing.Color]::FromArgb(0, 96, 224)
$verdictColours = @{ easy = [Drawing.Color]::FromArgb(46, 184, 92); medium = [Drawing.Color]::FromArgb(230, 170, 30)
                     hard = [Drawing.Color]::FromArgb(230, 90, 60); blocked = [Drawing.Color]::FromArgb(220, 50, 50) }
$verdictText = @{ easy = 'Easy - should work well from a stick'; medium = 'Doable - works, with the notes below'
                  hard = 'Hard - probably will not work properly'; blocked = 'Cannot be made portable' }
$font = New-Object Drawing.Font('Segoe UI', 9.5)

function New-Ctl($type, $x, $y, $w, $h, $text = '') {
    $c = New-Object "System.Windows.Forms.$type"
    $c.Location = New-Object Drawing.Point($x, $y); $c.Size = New-Object Drawing.Size($w, $h)
    if ($text) { $c.Text = $text }
    $c.Font = $font; $c.ForeColor = $fg
    if ($type -in 'TextBox', 'ComboBox', 'CheckedListBox') { $c.BackColor = $panel; if ($type -ne 'ComboBox') { $c.BorderStyle = 'FixedSingle' } }
    if ($type -eq 'Button') { $c.FlatStyle = 'Flat'; $c.BackColor = $panel; $c.FlatAppearance.BorderColor = [Drawing.Color]::FromArgb(60, 66, 80); $c.Cursor = 'Hand' }
    $form.Controls.Add($c)
    return $c
}

$form = New-Object Windows.Forms.Form
$form.Text = "Make Portable $(Get-MPVersion)"
$form.ClientSize = New-Object Drawing.Size(720, 640)
$form.BackColor = $bg; $form.ForeColor = $fg; $form.Font = $font
$form.FormBorderStyle = 'FixedSingle'; $form.MaximizeBox = $false; $form.StartPosition = 'CenterScreen'

$title = New-Ctl Label 20 14 500 30 'Make Portable'
$title.Font = New-Object Drawing.Font('Segoe UI Semibold', 15)
$sub = New-Ctl Label 22 46 680 20 'Turn an installed Windows app into a copy that runs from a USB stick and leaves nothing behind.'
$sub.ForeColor = $dim

New-Ctl Label 20 82 120 22 '1. Which app?' | Out-Null
$appBox = New-Ctl ComboBox 20 106 470 26
$appBox.DropDownStyle = 'DropDown'; $appBox.FlatStyle = 'Flat'
$browseApp = New-Ctl Button 498 105 100 28 'Folder...'
$scanBtn = New-Ctl Button 606 105 94 28 'Scan'
$scanBtn.BackColor = $accent; $scanBtn.FlatAppearance.BorderColor = $accent

$verdictLbl = New-Ctl Label 20 146 680 24 ''
$verdictLbl.Font = New-Object Drawing.Font('Segoe UI Semibold', 11)
$details = New-Ctl TextBox 20 172 680 96
$details.Multiline = $true; $details.ReadOnly = $true; $details.ScrollBars = 'Vertical'

New-Ctl Label 20 280 200 22 '2. Program to start' | Out-Null
$exeBox = New-Ctl ComboBox 20 304 680 26
$exeBox.DropDownStyle = 'DropDownList'; $exeBox.FlatStyle = 'Flat'

New-Ctl Label 20 342 400 22 '3. Settings and data to carry on the stick' | Out-Null
$dataList = New-Ctl CheckedListBox 20 366 560 120
$dataList.CheckOnClick = $true
$watchBtn = New-Ctl Button 588 366 112 28 'Watch a run...'
$addFolderBtn = New-Ctl Button 588 400 112 28 'Add folder...'
$addRegBtn = New-Ctl Button 588 434 112 28 'Add reg key...'
$copyChk = New-Ctl CheckBox 20 492 400 24 "Bring this PC's current settings along"
$copyChk.Checked = $true
$forceChk = New-Ctl CheckBox 430 492 270 24 'Build anyway (not recommended)'
$forceChk.Visible = $false

New-Ctl Label 20 526 200 22 '4. Where to put it' | Out-Null
$outBox = New-Ctl TextBox 20 550 470 26
$browseOut = New-Ctl Button 498 549 100 28 'Choose...'
$buildBtn = New-Ctl Button 606 549 94 28 'Make portable'
$buildBtn.BackColor = $accent; $buildBtn.FlatAppearance.BorderColor = $accent; $buildBtn.Enabled = $false

$status = New-Ctl Label 20 596 680 36 ''
$status.ForeColor = $dim

# Default output: first USB drive, else Documents.
$usb = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Removable' -and $_.IsReady })
$outBox.Text = $(if ($usb.Count) { Join-Path $usb[0].RootDirectory.FullName 'PortableApps' } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PortableApps' })

$script:apps = @()
$script:scan = $null
$script:items = New-Object Collections.ArrayList   # parallel to $dataList.Items

function Set-Status([string]$t) { $status.Text = $t; [Windows.Forms.Application]::DoEvents() }
function Set-Busy([bool]$b) {
    $form.UseWaitCursor = $b
    foreach ($c in $scanBtn, $buildBtn, $watchBtn, $browseApp, $addFolderBtn, $addRegBtn) { $c.Enabled = -not $b }
    if (-not $b) { $buildBtn.Enabled = [bool]$script:scan -and ($script:scan.verdict -in 'easy', 'medium' -or ($script:scan.verdict -eq 'hard' -and $forceChk.Checked)) }
    [Windows.Forms.Application]::DoEvents()
}

function Add-DataItem($kind, $obj) {
    if ($kind -eq 'folder') { $label = "Folder   %$($obj.base)%\$($obj.path)   ($(Format-MPSize $obj.sizeBytes); $($obj.why))" }
    else { $label = "Registry   $($obj.key)" }
    [void]$script:items.Add(@{ kind = $kind; obj = $obj })
    $i = $dataList.Items.Add($label)
    $dataList.SetItemChecked($i, [bool]$obj.checked)
}

function Show-Scan {
    $s = $script:scan
    $verdictLbl.Text = $verdictText[$s.verdict]
    $verdictLbl.ForeColor = $verdictColours[$s.verdict]
    $lines = @("$($s.name)  -  $($s.kind), $($s.arch), $(Format-MPSize $s.sizeBytes), $($s.fileCount) files")
    foreach ($x in $s.reasons)  { $lines += "- $x" }
    foreach ($x in $s.warnings) { $lines += "! $x" }
    foreach ($x in $s.notes)    { $lines += "  $x" }
    $details.Text = $lines -join "`r`n"
    $exeBox.Items.Clear()
    foreach ($e in $s.exes) { [void]$exeBox.Items.Add($e) }
    if ($s.mainExe) { $exeBox.SelectedItem = $s.mainExe }
    $dataList.Items.Clear(); $script:items.Clear()
    foreach ($f in $s.folders) { Add-DataItem 'folder' $f }
    foreach ($k in $s.registry) { Add-DataItem 'reg' $k }
    $forceChk.Visible = ($s.verdict -eq 'hard'); $forceChk.Checked = $false
    if (-not $s.folders.Count -and -not $s.registry.Count) { Set-Status 'No settings folders found yet. "Watch a run" lets Make Portable see where the app saves things.' }
    else { Set-Status 'Check what to carry, choose where to put it, then Make portable.' }
}

# Installed apps fill the drop-down (loaded after the window shows).
$form.Add_Shown({
    Set-Status 'Reading the list of installed apps...'
    $script:apps = @(Get-MPInstalledApps)
    foreach ($a in $script:apps) { [void]$appBox.Items.Add($a.Name) }
    Set-Status 'Pick an installed app, or choose its folder, then Scan.'
})

$browseApp.Add_Click({
    $d = New-Object Windows.Forms.FolderBrowserDialog
    $d.Description = "Choose the app's folder (where its .exe is)"
    if ($d.ShowDialog() -eq 'OK') { $appBox.Text = $d.SelectedPath }
})

$scanBtn.Add_Click({
    if (-not $appBox.Text.Trim()) { Set-Status 'Pick an app first.'; return }
    Set-Busy $true; Set-Status 'Scanning...'
    try {
        $script:scan = Invoke-MPScan -Source (Resolve-MPSource $appBox.Text)
        Show-Scan
    } catch { $script:scan = $null; $verdictLbl.Text = ''; $details.Text = ''; Set-Status "Error: $($_.Exception.Message)" }
    Set-Busy $false
})

$forceChk.Add_CheckedChanged({ Set-Busy $false })

$watchBtn.Add_Click({
    if (-not $script:scan) { Set-Status 'Scan an app first.'; return }
    $exe = Join-Path $script:scan.folder ([string]$exeBox.SelectedItem)
    $msg = "Make Portable will start $($script:scan.name) normally on this PC.`n`nUse it for a moment (change a setting, sign in if you want that carried), then close it completely. Make Portable will list the folders and registry keys it created."
    if ([Windows.Forms.MessageBox]::Show($msg, 'Watch a test run', 'OKCancel', 'Information') -ne 'OK') { return }
    Set-Busy $true; Set-Status "Waiting for $($script:scan.name) to close..."
    try {
        $before = Start-MPWatch
        Invoke-MPTestRun -Exe $exe -InstallDir $script:scan.folder -Pump { [Windows.Forms.Application]::DoEvents() }
        $found = Complete-MPWatch -Before $before -InstallDir $script:scan.folder
        $n = 0
        foreach ($f in $found.folders) {
            if (-not ($script:scan.folders | Where-Object { $_.base -eq $f.base -and $_.path -ieq $f.path })) { $script:scan.folders += $f; Add-DataItem 'folder' $f; $n++ }
        }
        foreach ($k in $found.registry) {
            if (-not ($script:scan.registry | Where-Object { $_.key -ieq $k.key })) { $script:scan.registry += $k; Add-DataItem 'reg' $k; $n++ }
        }
        Set-Status $(if ($n) { "The test run found $n new place(s); they are ticked above." } else { 'The test run created nothing new (the app may reuse folders already listed).' })
    } catch { Set-Status "Error: $($_.Exception.Message)" }
    Set-Busy $false
})

$addFolderBtn.Add_Click({
    if (-not $script:scan) { Set-Status 'Scan an app first.'; return }
    $d = New-Object Windows.Forms.FolderBrowserDialog
    $d.Description = 'Choose a folder the app keeps its settings in (inside AppData, your user folder, Documents or ProgramData)'
    $d.SelectedPath = [Environment]::GetFolderPath('ApplicationData')
    if ($d.ShowDialog() -ne 'OK') { return }
    try {
        $e = ConvertTo-MPFolderEntry $d.SelectedPath
        $f = [pscustomobject]@{ base = $e.base; path = $e.path; full = $d.SelectedPath; sizeBytes = (Get-MPFolderSize $d.SelectedPath); why = 'added by you'; checked = $true }
        $script:scan.folders += $f; Add-DataItem 'folder' $f
    } catch { Set-Status "Error: $($_.Exception.Message)" }
})

$addRegBtn.Add_Click({
    if (-not $script:scan) { Set-Status 'Scan an app first.'; return }
    $k = [Microsoft.VisualBasic.Interaction]::InputBox('Registry key to carry, for example HKCU\Software\MyApp', 'Add registry key', 'HKCU\Software\')
    $k = $k.Trim().TrimEnd('\')
    if (-not $k) { return }
    if ($k -notmatch '^(HKCU|HKEY_CURRENT_USER)\\.+') { Set-Status 'Only keys under HKCU can be carried without admin rights.'; return }
    $o = [pscustomobject]@{ key = ($k -replace '^HKEY_CURRENT_USER', 'HKCU'); checked = $true }
    $script:scan.registry += $o; Add-DataItem 'reg' $o
})

$browseOut.Add_Click({
    $d = New-Object Windows.Forms.FolderBrowserDialog
    $d.Description = 'Where should the portable copy go? (usually your USB stick)'
    if ($d.ShowDialog() -eq 'OK') { $outBox.Text = $d.SelectedPath }
})

$buildBtn.Add_Click({
    if (-not $script:scan) { return }
    $folders = @(); $regs = @()
    for ($i = 0; $i -lt $script:items.Count; $i++) {
        if (-not $dataList.GetItemChecked($i)) { continue }
        $it = $script:items[$i]
        if ($it.kind -eq 'folder') { $folders += @{ base = $it.obj.base; path = $it.obj.path } } else { $regs += $it.obj.key }
    }
    $out = $outBox.Text.Trim()
    if (-not $out) { Set-Status 'Choose where to put it.'; return }
    $update = $false
    $target = Join-Path $out (($script:scan.name -replace '[\\/:*?"<>|]', '').Trim(' ', '.'))
    if ((Test-Path -LiteralPath (Join-Path $target 'portable.json'))) {
        $a = [Windows.Forms.MessageBox]::Show("A portable copy already exists at $target.`n`nUpdate its program files and keep its settings?", 'Make Portable', 'YesNo', 'Question')
        if ($a -ne 'Yes') { return }
        $update = $true
    }
    Set-Busy $true
    try {
        $res = New-MPPortable -Scan $script:scan -OutDir $out -Exe ([string]$exeBox.SelectedItem) -Folders $folders -Registry $regs `
            -CopyCurrentData:($copyChk.Checked) -Force:($forceChk.Checked) -Update:$update -Progress { param($m) Set-Status $m }
        Set-Status "Ready: $($res.path)  ($(Format-MPSize $res.sizeBytes)). Start it with 'Start $($res.name).cmd'."
        if ([Windows.Forms.MessageBox]::Show("Done. Open the folder?`n`n$($res.path)", 'Make Portable', 'YesNo', 'Information') -eq 'Yes') {
            Start-Process explorer.exe -ArgumentList "`"$($res.path)`""
        }
    } catch { Set-Status "Error: $($_.Exception.Message)" }
    Set-Busy $false
})

[void]$form.ShowDialog()

<#
.SYNOPSIS
    PSADT Packaging Console - builds ready-to-deploy PSAppDeployToolkit 4.1.8 packages.

.DESCRIPTION
    A 5-step wizard for packaging administrators. It:
    - Copies this branded template into Packages\<Vendor_App_Version_Arch_Lang_Rx>\Source
    - Patches the official Invoke-AppDeployToolkit.ps1 (app details, context, processes, deferral,
      install / uninstall / repair code, optional "already installed" check)
    - Copies the installer files into the package's Files folder
    - Writes Intune\Detect-Application.ps1 (custom detection script) and Intune\Intune-Info.txt
    - Optionally builds the .intunewin (if IntuneWinAppUtil.exe is placed next to this script)

    The template script is never tokenised: it stays the official PSADT file, so upgrading to a newer
    PSADT release only means replacing the toolkit files (see README.md).

.NOTES
    Run with Windows PowerShell 5.1 (or PowerShell 7) on Windows. No elevation needed to build packages.
    Start it with Create-Shortcut.ps1 (recommended) or:
        powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\New-ADTPackage-GUI.ps1
#>

[CmdletBinding()]
param(
    # JSON spec written by Packager Studio: the wizard opens with every field filled in, ready to review.
    [string]$PrefillFile
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

#region ---------------------------------------------------------------- Paths & branding
$Root = $PSScriptRoot
if ([string]::IsNullOrEmpty($Root)) { $Root = (Get-Location).Path }

$TemplateScript = Join-Path -Path $Root -ChildPath 'Invoke-AppDeployToolkit.ps1'
$ConfigFile     = Join-Path -Path $Root -ChildPath 'Config\config.psd1'
$LogoFile       = Join-Path -Path $Root -ChildPath 'Assets\AppIcon.png'
$DefaultOutput  = Join-Path -Path $Root -ChildPath 'Packages'
$IntuneWinUtil  = Join-Path -Path $Root -ChildPath 'IntuneWinAppUtil.exe'

# Items of this folder that are tooling, not package content. Hard-coded on purpose
# (do not compute them with Split-Path -Leaf: that returns empty inside compiled launchers).
$ExcludedItems = @('New-ADTPackage-GUI.ps1', 'Create-Shortcut.ps1', 'README.md', 'Packages', 'IntuneWinAppUtil.exe', 'PackagerStudio', 'tests', '.github', '.git', '.gitignore', '.gitattributes', 'build', 'PackagerStudio.ico', 'unins000.exe', 'unins000.dat')

if (-not (Test-Path -LiteralPath $TemplateScript -PathType Leaf))
{
    [System.Windows.Forms.MessageBox]::Show("Invoke-AppDeployToolkit.ps1 was not found next to this tool:`r`n$Root", 'PSADT Packaging Console', 'OK', 'Error') | Out-Null
    return
}

$CompanyName = 'Your Company'
$AccentColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
try
{
    $cfg = Import-PowerShellDataFile -Path $ConfigFile
    if ($cfg.Toolkit.CompanyName) { $CompanyName = [string]$cfg.Toolkit.CompanyName }
    if ($null -ne $cfg.UI.FluentAccentColor)
    {
        $argb = [int64]$cfg.UI.FluentAccentColor
        if ($argb -lt 0) { $argb += 4294967296 }
        $AccentColor = [System.Drawing.Color]::FromArgb([int](($argb -shr 16) -band 0xFF), [int](($argb -shr 8) -band 0xFF), [int]($argb -band 0xFF))
    }
}
catch { }

$TemplateText = [System.IO.File]::ReadAllText($TemplateScript)
$PsadtVersion = 'unknown'
if ($TemplateText -match "DeployAppScriptVersion\s*=\s*'([^']+)'") { $PsadtVersion = $Matches[1] }
#endregion

#region ---------------------------------------------------------------- Helpers
function Q([string]$s)
{
    # PowerShell single-quoted literal
    return "'" + $s.Replace("'", "''") + "'"
}

function QPath([string]$s)
{
    # Allow PSADT/environment variables such as $envProgramFiles in paths
    if ($s -match '\$') { return '"' + $s.Replace('"', '`"') + '"' }
    return (Q $s)
}

function Test-IsGuid([string]$s)
{
    return ($s.Trim() -match '^\{?[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}?$')
}

function Format-Guid([string]$s)
{
    return '{' + $s.Trim().Trim('{', '}').ToUpper() + '}'
}

function Get-SafeName([string]$s)
{
    return ($s -replace '[^A-Za-z0-9\.\-\+]', '')
}

function Format-Indent([string]$code, [int]$spaces = 4)
{
    $pad = ' ' * $spaces
    $lines = foreach ($l in ($code -split "`r?`n")) { if ($l.Length -gt 0) { $pad + $l } else { '' } }
    return ($lines -join "`r`n")
}

function ConvertTo-PSRegPath([string]$s)
{
    $s = $s.Trim()
    $s = $s -replace '^(Computer\\)?HKEY_LOCAL_MACHINE\\', 'HKLM:\' -replace '^HKLM\\', 'HKLM:\'
    $s = $s -replace '^(Computer\\)?HKEY_CURRENT_USER\\', 'HKCU:\' -replace '^HKCU\\', 'HKCU:\'
    return $s
}

function Get-MsiProperties([string]$Path)
{
    $result = @{}
    $installer = New-Object -ComObject WindowsInstaller.Installer
    try
    {
        $db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($Path, 0))
        foreach ($prop in 'ProductCode', 'ProductName', 'ProductVersion', 'Manufacturer', 'UpgradeCode')
        {
            $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT Value FROM Property WHERE Property='$prop'"))
            $view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null) | Out-Null
            $rec = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
            if ($null -ne $rec) { $result[$prop] = $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1) }
            $view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) | Out-Null
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        }
        [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($db)
    }
    finally
    {
        [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
    }
    return $result
}

function New-Ctl
{
    param([string]$Type, $Parent, [int]$X, [int]$Y, [int]$W = 0, [int]$H = 0, [string]$Text = '')
    $c = New-Object -TypeName "System.Windows.Forms.$Type"
    $c.Location = New-Object System.Drawing.Point($X, $Y)
    if ($Type -in @('Label', 'CheckBox', 'RadioButton') -and $W -le 0) { $c.AutoSize = $true }
    if ($W -gt 0)
    {
        if ($H -le 0) { $H = $c.Height }
        $c.Size = New-Object System.Drawing.Size($W, $H)
    }
    if ($Text) { $c.Text = $Text }
    $Parent.Controls.Add($c)
    return $c
}

function New-Preview($Parent, [int]$Y, [int]$H)
{
    $t = New-Ctl -Type TextBox -Parent $Parent -X 15 -Y $Y -W 860 -H $H
    $t.Multiline = $true
    $t.ReadOnly = $true
    $t.ScrollBars = 'Both'
    $t.WordWrap = $false
    $t.Font = New-Object System.Drawing.Font('Consolas', 9)
    $t.BackColor = [System.Drawing.Color]::FromArgb(245, 245, 245)
    return $t
}
#endregion

#region ---------------------------------------------------------------- Form & header
$form = New-Object System.Windows.Forms.Form
$form.Text = "$CompanyName - PSADT Packaging Console (PSADT $PsadtVersion)"
$form.Size = New-Object System.Drawing.Size(920, 800)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.AutoScaleMode = 'Dpi'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$header = New-Ctl -Type Panel -Parent $form -X 0 -Y 0 -W 920 -H 70
$header.BackColor = $AccentColor
if (Test-Path -LiteralPath $LogoFile)
{
    $pic = New-Ctl -Type PictureBox -Parent $header -X 12 -Y 7 -W 56 -H 56
    $pic.SizeMode = 'Zoom'
    $pic.BackColor = [System.Drawing.Color]::Transparent
    $pic.Image = [System.Drawing.Image]::FromStream((New-Object System.IO.MemoryStream (, [System.IO.File]::ReadAllBytes($LogoFile))))
}
$lblTitle = New-Ctl -Type Label -Parent $header -X 80 -Y 10 -Text "$CompanyName - Packaging Console"
$lblTitle.Font = New-Object System.Drawing.Font('Segoe UI', 15, [System.Drawing.FontStyle]::Bold)
$lblTitle.ForeColor = [System.Drawing.Color]::White
$lblSub = New-Ctl -Type Label -Parent $header -X 82 -Y 43 -Text "PSAppDeployToolkit $PsadtVersion  |  Template: $Root"
$lblSub.ForeColor = [System.Drawing.Color]::White

$tabs = New-Ctl -Type TabControl -Parent $form -X 8 -Y 78 -W 890 -H 470
$tabApp    = New-Object System.Windows.Forms.TabPage; $tabApp.Text    = '1. Application'
$tabCtx    = New-Object System.Windows.Forms.TabPage; $tabCtx.Text    = '2. Context and Source'
$tabInst   = New-Object System.Windows.Forms.TabPage; $tabInst.Text   = '3. Install'
$tabDetect = New-Object System.Windows.Forms.TabPage; $tabDetect.Text = '4. Detection'
$tabUninst = New-Object System.Windows.Forms.TabPage; $tabUninst.Text = '5. Uninstall'
foreach ($tp in $tabApp, $tabCtx, $tabInst, $tabDetect, $tabUninst) { $tabs.TabPages.Add($tp) }
#endregion

#region ---------------------------------------------------------------- Tab 1: Application
$L = 15; $I = 200; $y = 20
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Vendor *' | Out-Null
$txtVendor = New-Ctl -Type TextBox -Parent $tabApp -X $I -Y $y -W 300
$y += 32
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Application name *' | Out-Null
$txtAppName = New-Ctl -Type TextBox -Parent $tabApp -X $I -Y $y -W 300
$y += 32
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Version *' | Out-Null
$txtVersion = New-Ctl -Type TextBox -Parent $tabApp -X $I -Y $y -W 150
$y += 32
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Architecture' | Out-Null
$cmbArch = New-Ctl -Type ComboBox -Parent $tabApp -X $I -Y $y -W 100
$cmbArch.DropDownStyle = 'DropDownList'
[void]$cmbArch.Items.AddRange(@('x64', 'x86', 'ARM64', 'Neutral'))
$cmbArch.SelectedIndex = 0
$y += 32
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Language' | Out-Null
$cmbLang = New-Ctl -Type ComboBox -Parent $tabApp -X $I -Y $y -W 100
[void]$cmbLang.Items.AddRange(@('FR', 'EN', 'ML', 'NL', 'DE', 'ES', 'IT'))
$cmbLang.Text = 'FR'
New-Ctl -Type Label -Parent $tabApp -X ($I + 110) -Y ($y + 3) -Text '(ML = multilingual)' | Out-Null
$y += 32
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Revision' | Out-Null
$numRev = New-Ctl -Type NumericUpDown -Parent $tabApp -X $I -Y $y -W 60
$numRev.Minimum = 1; $numRev.Maximum = 99; $numRev.Value = 1
$y += 32
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Packager' | Out-Null
$txtAuthor = New-Ctl -Type TextBox -Parent $tabApp -X $I -Y $y -W 200
$txtAuthor.Text = $env:USERNAME
$y += 32
New-Ctl -Type Label -Parent $tabApp -X $L -Y ($y + 3) -Text 'Processes to close' | Out-Null
$txtProcs = New-Ctl -Type TextBox -Parent $tabApp -X $I -Y $y -W 400
New-Ctl -Type Label -Parent $tabApp -X ($I + 410) -Y ($y + 3) -Text 'e.g.  excel, winword   (no .exe)' | Out-Null
$y += 45
$lblPkgName = New-Ctl -Type Label -Parent $tabApp -X $L -Y $y -Text 'Package name:'
$lblPkgName.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$y += 35
$lblMsiHint = New-Ctl -Type Label -Parent $tabApp -X $L -Y $y -W 850 -H 40 -Text 'Tip: for an MSI, pick the source folder (step 2) and the MSI (step 3), then click "Read MSI info" - vendor, name, version and Product Code are filled in for you.'
$lblMsiHint.ForeColor = [System.Drawing.Color]::DimGray
#endregion

#region ---------------------------------------------------------------- Tab 2: Context & Source
$y = 15
$grpCtx = New-Ctl -Type GroupBox -Parent $tabCtx -X 15 -Y $y -W 855 -H 85 -Text 'Deployment context'
$rbSystem = New-Ctl -Type RadioButton -Parent $grpCtx -X 15 -Y 22 -Text 'System  - installs for all users (Intune "Install behavior: System", RequireAdmin = $true)'
$rbUser = New-Ctl -Type RadioButton -Parent $grpCtx -X 15 -Y 50 -Text 'User  - installs for the signed-in user only (Intune "Install behavior: User", RequireAdmin = $false)'
$rbSystem.Checked = $true
$y += 100
New-Ctl -Type Label -Parent $tabCtx -X 15 -Y ($y + 3) -Text 'Installer source folder' | Out-Null
$txtSource = New-Ctl -Type TextBox -Parent $tabCtx -X 170 -Y $y -W 560
$btnSource = New-Ctl -Type Button -Parent $tabCtx -X 740 -Y ($y - 1) -W 60 -H 25 -Text 'Browse'
$btnRefresh = New-Ctl -Type Button -Parent $tabCtx -X 805 -Y ($y - 1) -W 65 -H 25 -Text 'Refresh'
$y += 30
$lstFiles = New-Ctl -Type ListBox -Parent $tabCtx -X 170 -Y $y -W 700 -H 110
$y += 120
New-Ctl -Type Label -Parent $tabCtx -X 15 -Y ($y + 3) -Text 'Output folder' | Out-Null
$txtOutput = New-Ctl -Type TextBox -Parent $tabCtx -X 170 -Y $y -W 560
$txtOutput.Text = $DefaultOutput
$btnOutput = New-Ctl -Type Button -Parent $tabCtx -X 740 -Y ($y - 1) -W 60 -H 25 -Text 'Browse'
$y += 40
$grpUx = New-Ctl -Type GroupBox -Parent $tabCtx -X 15 -Y $y -W 855 -H 95 -Text 'User experience (only shown when a user is logged on - Auto mode)'
$chkDefer = New-Ctl -Type CheckBox -Parent $grpUx -X 15 -Y 25 -Text 'Allow the user to defer the installation, max times:'
$numDefer = New-Ctl -Type NumericUpDown -Parent $grpUx -X 330 -Y 23 -W 50
$numDefer.Minimum = 1; $numDefer.Maximum = 10; $numDefer.Value = 3
$chkEndMsg = New-Ctl -Type CheckBox -Parent $grpUx -X 15 -Y 58 -Text 'Show a message at the end:'
$txtEndMsg = New-Ctl -Type TextBox -Parent $grpUx -X 200 -Y 56 -W 640
$txtEndMsg.Text = "L'installation est terminée."
#endregion

#region ---------------------------------------------------------------- Tab 3: Install
$y = 15
$rbInstMsi = New-Ctl -Type RadioButton -Parent $tabInst -X 15 -Y $y -Text 'MSI  (Start-ADTMsiProcess)'
$rbInstExe = New-Ctl -Type RadioButton -Parent $tabInst -X 260 -Y $y -Text 'EXE / script  (Start-ADTProcess)'
$rbInstMsi.Checked = $true
$y += 35
New-Ctl -Type Label -Parent $tabInst -X 15 -Y ($y + 3) -Text 'Installer file *' | Out-Null
$cmbInstFile = New-Ctl -Type ComboBox -Parent $tabInst -X 170 -Y $y -W 480
$btnReadMsi = New-Ctl -Type Button -Parent $tabInst -X 660 -Y ($y - 1) -W 110 -H 25 -Text 'Read MSI info'
$y += 32
$lblMst = New-Ctl -Type Label -Parent $tabInst -X 15 -Y ($y + 3) -Text 'Transform (.mst)'
$cmbMst = New-Ctl -Type ComboBox -Parent $tabInst -X 170 -Y $y -W 480
$y += 32
$lblInstArgs = New-Ctl -Type Label -Parent $tabInst -X 15 -Y ($y + 3) -Text 'Parameters'
$txtInstArgs = New-Ctl -Type TextBox -Parent $tabInst -X 170 -Y $y -W 700
$y += 32
New-Ctl -Type Label -Parent $tabInst -X 15 -Y ($y + 4) -Text 'Presets' | Out-Null
$presets = [ordered]@{
    'NSIS  /S'          = '/S'
    'Generic /quiet'    = '/quiet /norestart'
    'Inno Setup'        = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    'InstallShield'     = '/s /v"/qn REBOOT=ReallySuppress"'
    'MSI: ALLUSERS=1'   = 'ALLUSERS=1'
}
$px = 170
foreach ($k in $presets.Keys)
{
    $b = New-Ctl -Type Button -Parent $tabInst -X $px -Y $y -W 125 -H 26 -Text $k
    $b.Tag = $presets[$k]
    $b.Add_Click({ param($s, $e) $txtInstArgs.Text = [string]$s.Tag })
    $px += 132
}
$y += 34
$lblInstNote = New-Ctl -Type Label -Parent $tabInst -X 170 -Y $y -W 700 -H 20 -Text 'MSI: REBOOT=ReallySuppress /QN and verbose logging are added automatically by PSADT - only add extra properties.'
$lblInstNote.ForeColor = [System.Drawing.Color]::DimGray
$y += 28
$txtInstPreview = New-Preview -Parent $tabInst -Y $y -H (420 - $y)
#endregion

#region ---------------------------------------------------------------- Tab 4: Detection
$y = 12
$rbDetMsi  = New-Ctl -Type RadioButton -Parent $tabDetect -X 15  -Y $y -Text 'MSI Product Code'
$rbDetName = New-Ctl -Type RadioButton -Parent $tabDetect -X 175 -Y $y -Text 'Installed app (Programs list)'
$rbDetFile = New-Ctl -Type RadioButton -Parent $tabDetect -X 395 -Y $y -Text 'File (+ version)'
$rbDetReg  = New-Ctl -Type RadioButton -Parent $tabDetect -X 545 -Y $y -Text 'Registry value'
$rbDetMsi.Checked = $true
$y += 32
$lblDet1 = New-Ctl -Type Label -Parent $tabDetect -X 15 -Y ($y + 3) -W 150 -Text 'Product Code'
$txtDet1 = New-Ctl -Type TextBox -Parent $tabDetect -X 170 -Y $y -W 700
$y += 32
$lblDet2 = New-Ctl -Type Label -Parent $tabDetect -X 15 -Y ($y + 3) -W 150 -Text ''
$txtDet2 = New-Ctl -Type TextBox -Parent $tabDetect -X 170 -Y $y -W 300
$y += 32
$lblDet3 = New-Ctl -Type Label -Parent $tabDetect -X 15 -Y ($y + 3) -W 150 -Text ''
$txtDet3 = New-Ctl -Type TextBox -Parent $tabDetect -X 170 -Y $y -W 300
$y += 32
$chkSkipIfPresent = New-Ctl -Type CheckBox -Parent $tabDetect -X 170 -Y $y -Text 'Also skip the installation if the app is already detected (check added to Pre-Install)'
$chkSkipIfPresent.Checked = $true
$y += 28
$txtDetPreview = New-Preview -Parent $tabDetect -Y $y -H (420 - $y)
#endregion

#region ---------------------------------------------------------------- Tab 5: Uninstall
$y = 12
$rbUnName = New-Ctl -Type RadioButton -Parent $tabUninst -X 15  -Y $y -Text 'By name (Uninstall-ADTApplication)'
$rbUnMsi  = New-Ctl -Type RadioButton -Parent $tabUninst -X 265 -Y $y -Text 'MSI Product Code / MSI file'
$rbUnExe  = New-Ctl -Type RadioButton -Parent $tabUninst -X 470 -Y $y -Text 'EXE uninstaller'
$rbUnMsi.Checked = $true
$y += 32
$lblUn1 = New-Ctl -Type Label -Parent $tabUninst -X 15 -Y ($y + 3) -W 150 -Text ''
$cmbUn1 = New-Ctl -Type ComboBox -Parent $tabUninst -X 170 -Y $y -W 700
$y += 32
$lblUn2 = New-Ctl -Type Label -Parent $tabUninst -X 15 -Y ($y + 3) -W 150 -Text ''
$txtUn2 = New-Ctl -Type TextBox -Parent $tabUninst -X 170 -Y $y -W 700
$y += 32
$lblUnMatch = New-Ctl -Type Label -Parent $tabUninst -X 15 -Y ($y + 3) -W 150 -Text 'Name match'
$cmbUnMatch = New-Ctl -Type ComboBox -Parent $tabUninst -X 170 -Y $y -W 120
$cmbUnMatch.DropDownStyle = 'DropDownList'
[void]$cmbUnMatch.Items.AddRange(@('Contains', 'Exact', 'Wildcard', 'Regex'))
$cmbUnMatch.SelectedIndex = 0
$y += 32
$lblUnHint = New-Ctl -Type Label -Parent $tabUninst -X 170 -Y $y -W 700 -H 34 -Text ''
$lblUnHint.ForeColor = [System.Drawing.Color]::DimGray
$y += 38
$txtUnPreview = New-Preview -Parent $tabUninst -Y $y -H (420 - $y)
#endregion

#region ---------------------------------------------------------------- Bottom: log & build
$txtLog = New-Ctl -Type TextBox -Parent $form -X 12 -Y 555 -W 882 -H 145
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)

$chkIntuneWin = New-Ctl -Type CheckBox -Parent $form -X 14 -Y 715 -Text 'Build .intunewin'
$chkOpen = New-Ctl -Type CheckBox -Parent $form -X 150 -Y 715 -Text 'Open the package folder when done'
$chkOpen.Checked = $true
if (Test-Path -LiteralPath $IntuneWinUtil -PathType Leaf) { $chkIntuneWin.Checked = $true }
else
{
    $chkIntuneWin.Enabled = $false
    $chkIntuneWin.Text = 'Build .intunewin (copy IntuneWinAppUtil.exe next to this tool to enable)'
    $chkOpen.Location = New-Object System.Drawing.Point(470, 715)
}

$btnCreate = New-Ctl -Type Button -Parent $form -X 744 -Y 708 -W 150 -H 34 -Text 'Create package'
$btnCreate.BackColor = $AccentColor
$btnCreate.ForeColor = [System.Drawing.Color]::White
$btnCreate.FlatStyle = 'Flat'
$btnCreate.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
#endregion

#region ---------------------------------------------------------------- Logic
function Write-Log([string]$Message)
{
    # String interpolation on purpose: '-f' inside a method call's parentheses breaks.
    $stamp = Get-Date -Format 'HH:mm:ss'
    $txtLog.AppendText("[$stamp] $Message`r`n")
}

function Get-PackageName
{
    $parts = @(
        (Get-SafeName $txtVendor.Text)
        (Get-SafeName $txtAppName.Text)
        (Get-SafeName $txtVersion.Text)
        $cmbArch.Text
        (Get-SafeName $cmbLang.Text).ToUpper()
        ('R' + [int]$numRev.Value)
    )
    return ($parts -join '_')
}

function Get-ProcessList
{
    $list = foreach ($p in ($txtProcs.Text -split '[,;\s]+')) { if ($p) { $p -replace '\.exe$', '' } }
    return @($list)
}

function Get-SourceFiles([string[]]$Extensions)
{
    $src = $txtSource.Text.Trim()
    if (-not $src -or -not (Test-Path -LiteralPath $src -PathType Container)) { return @() }
    $full = (Resolve-Path -LiteralPath $src).ProviderPath.TrimEnd('\')
    $files = Get-ChildItem -LiteralPath $full -Recurse -File -ErrorAction SilentlyContinue
    $rel = foreach ($f in $files)
    {
        if (-not $Extensions -or $Extensions -contains $f.Extension.ToLower()) { $f.FullName.Substring($full.Length + 1) }
    }
    return @($rel)
}

function Set-ComboItems($Combo, [string[]]$Items)
{
    $keep = $Combo.Text
    $Combo.Items.Clear()
    foreach ($i in $Items) { [void]$Combo.Items.Add($i) }
    $Combo.Text = $keep
    if (-not $keep -and $Items.Count -eq 1) { $Combo.Text = $Items[0] }
}

function Update-FileLists
{
    $all = Get-SourceFiles
    $lstFiles.Items.Clear()
    foreach ($f in $all) { [void]$lstFiles.Items.Add($f) }
    if ($rbInstMsi.Checked) { Set-ComboItems $cmbInstFile (Get-SourceFiles @('.msi')) }
    else { Set-ComboItems $cmbInstFile (Get-SourceFiles @('.exe', '.cmd', '.bat', '.ps1')) }
    Set-ComboItems $cmbMst (Get-SourceFiles @('.mst'))
    if ($rbUnMsi.Checked) { Set-ComboItems $cmbUn1 (Get-SourceFiles @('.msi')) }
    elseif ($rbUnExe.Checked) { Set-ComboItems $cmbUn1 (Get-SourceFiles @('.exe', '.cmd', '.bat')) }
    else { $cmbUn1.Items.Clear() }
}

function Get-InstallCode
{
    $file = $cmbInstFile.Text.Trim()
    $args_ = $txtInstArgs.Text.Trim()
    if (-not $file) { return '# <select the installer file>' }
    if ($rbInstMsi.Checked)
    {
        $cmd = 'Start-ADTMsiProcess -Action Install -FilePath ' + (Q $file)
        if ($cmbMst.Text.Trim()) { $cmd += ' -Transforms ' + (Q $cmbMst.Text.Trim()) }
        if ($args_) { $cmd += ' -AdditionalArgumentList ' + (Q $args_) }
    }
    else
    {
        $cmd = 'Start-ADTProcess -FilePath ' + (Q $file)
        if ($args_) { $cmd += ' -ArgumentList ' + (Q $args_) }
    }
    return $cmd
}

function Get-RepairCode
{
    if ($rbInstMsi.Checked -and $cmbInstFile.Text.Trim())
    {
        return ('Start-ADTMsiProcess -Action Repair -FilePath ' + (Q $cmbInstFile.Text.Trim()))
    }
    return $null
}

function Get-UninstallCode
{
    $v1 = $cmbUn1.Text.Trim()
    $v2 = $txtUn2.Text.Trim()
    if ($rbUnName.Checked)
    {
        if (-not $v1) { return '# <enter the application name as shown in Programs and Features>' }
        $base = 'Uninstall-ADTApplication -Name ' + (Q $v1) + ' -NameMatch ' + $cmbUnMatch.Text
        if (-not $v2) { return $base }
        # Custom switches must only apply to EXE entries, otherwise they would replace the MSI /x parameters.
        return ($base + ' -ApplicationType MSI' + "`r`n" + $base + ' -ApplicationType EXE -ArgumentList ' + (Q $v2))
    }
    if ($rbUnMsi.Checked)
    {
        if (-not $v1) { return '# <enter the Product Code or select the MSI>' }
        # Start-ADTMsiProcess -FilePath rejects a bare GUID: Product Codes must go to -ProductCode.
        if (Test-IsGuid $v1) { $cmd = 'Start-ADTMsiProcess -Action Uninstall -ProductCode ' + (Q (Format-Guid $v1)) }
        else { $cmd = 'Start-ADTMsiProcess -Action Uninstall -FilePath ' + (Q $v1) }
        if ($v2) { $cmd += ' -AdditionalArgumentList ' + (Q $v2) }
        return $cmd
    }
    if (-not $v1) { return '# <enter the uninstaller path>' }
    $cmd = 'Start-ADTProcess -FilePath ' + (QPath $v1)
    if ($v2) { $cmd += ' -ArgumentList ' + (Q $v2) }
    return $cmd
}

function Get-UninstallKeyList
{
    $keys = @(
        "'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'"
        "'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'"
    )
    if ($rbUser.Checked) { $keys += "'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'" }
    return ($keys -join ', ')
}

function Get-DetectionCheck
{
    # Returns plain PowerShell (no PSADT dependency) that sets $detected. Used by the Intune
    # detection script AND the optional Pre-Install check, so both always agree.
    $v1 = $txtDet1.Text.Trim()
    $v2 = $txtDet2.Text.Trim()
    $v3 = $txtDet3.Text.Trim()
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('$detected = $false')
    if ($rbDetMsi.Checked)
    {
        if (-not (Test-IsGuid $v1)) { return '# <enter a valid MSI Product Code, e.g. {12345678-ABCD-...}>' }
        [void]$sb.AppendLine('$productCode = ' + (Q (Format-Guid $v1)))
        [void]$sb.AppendLine('foreach ($key in @(' + (Get-UninstallKeyList) + '))')
        [void]$sb.AppendLine('{')
        [void]$sb.AppendLine('    if (Test-Path -LiteralPath "$key\$productCode") { $detected = $true }')
        [void]$sb.Append('}')
    }
    elseif ($rbDetName.Checked)
    {
        if (-not $v1) { return '# <enter the display name as shown in Programs and Features>' }
        [void]$sb.AppendLine('$displayName = ' + (Q $v1))
        [void]$sb.AppendLine('$minVersion = ' + (Q $v2))
        [void]$sb.AppendLine('$keys = foreach ($k in @(' + (Get-UninstallKeyList) + ')) { "$k\*" }')
        [void]$sb.AppendLine('foreach ($app in @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue))')
        [void]$sb.AppendLine('{')
        [void]$sb.AppendLine('    if (-not $app.PSObject.Properties[''DisplayName''] -or $app.DisplayName -notlike $displayName) { continue }')
        [void]$sb.AppendLine('    if (-not $minVersion) { $detected = $true; break }')
        [void]$sb.AppendLine('    try { if ([version]$app.DisplayVersion -ge [version]$minVersion) { $detected = $true; break } } catch { }')
        [void]$sb.Append('}')
    }
    elseif ($rbDetFile.Checked)
    {
        if (-not $v1) { return '# <enter the full file path, e.g. %ProgramFiles%\Vendor\App\app.exe>' }
        [void]$sb.AppendLine('$path = [System.Environment]::ExpandEnvironmentVariables(' + (Q $v1) + ')')
        [void]$sb.AppendLine('$minVersion = ' + (Q $v2))
        [void]$sb.AppendLine('if (Test-Path -LiteralPath $path -PathType Leaf)')
        [void]$sb.AppendLine('{')
        [void]$sb.AppendLine('    if (-not $minVersion) { $detected = $true }')
        [void]$sb.AppendLine('    else')
        [void]$sb.AppendLine('    {')
        [void]$sb.AppendLine('        $vi = (Get-Item -LiteralPath $path).VersionInfo')
        [void]$sb.AppendLine('        $fileVersion = [version]"$($vi.FileMajorPart).$($vi.FileMinorPart).$($vi.FileBuildPart).$($vi.FilePrivatePart)"')
        [void]$sb.AppendLine('        if ($fileVersion -ge [version]$minVersion) { $detected = $true }')
        [void]$sb.AppendLine('    }')
        [void]$sb.Append('}')
    }
    else
    {
        if (-not $v1) { return '# <enter the registry key, e.g. HKLM:\SOFTWARE\Vendor\App>' }
        [void]$sb.AppendLine('$regKey = ' + (Q (ConvertTo-PSRegPath $v1)))
        [void]$sb.AppendLine('$valueName = ' + (Q $v2))
        [void]$sb.AppendLine('$expected = ' + (Q $v3))
        [void]$sb.AppendLine('if (Test-Path -LiteralPath $regKey)')
        [void]$sb.AppendLine('{')
        [void]$sb.AppendLine('    if (-not $valueName) { $detected = $true }')
        [void]$sb.AppendLine('    else')
        [void]$sb.AppendLine('    {')
        [void]$sb.AppendLine('        $item = Get-ItemProperty -LiteralPath $regKey -ErrorAction SilentlyContinue')
        [void]$sb.AppendLine('        if ($item -and $item.PSObject.Properties[$valueName])')
        [void]$sb.AppendLine('        {')
        [void]$sb.AppendLine('            $actual = [string]$item.$valueName')
        [void]$sb.AppendLine('            if (-not $expected -or $actual -eq $expected) { $detected = $true }')
        [void]$sb.AppendLine('            else { try { if ([version]$actual -ge [version]$expected) { $detected = $true } } catch { } }')
        [void]$sb.AppendLine('        }')
        [void]$sb.AppendLine('    }')
        [void]$sb.Append('}')
    }
    return ($sb.ToString() -replace "`r?`n", "`r`n")
}

function Get-DetectionScript
{
    $lines = @(
        '<#'
        "    Intune custom detection script - $(Get-PackageName)"
        "    Generated by the $CompanyName PSADT Packaging Console on $(Get-Date -Format 'yyyy-MM-dd')."
        '    Intune > App > Detection rules > "Use a custom detection script".'
        '    Run script as 32-bit process on 64-bit clients: No   |   Enforce script signature check: No (unless signed)'
        '    Detected = text written to STDOUT and exit code 0.'
        '#>'
        '$ErrorActionPreference = ''SilentlyContinue'''
        ''
        (Get-DetectionCheck)
        ''
        'if ($detected) { Write-Output ''Detected''; exit 0 }'
        'exit 0'
    )
    return ($lines -join "`r`n")
}

function Get-DetectionSummary
{
    if ($rbDetMsi.Checked) { return 'MSI Product Code ' + (Format-Guid $txtDet1.Text) + '  (Intune built-in rule type "MSI" also works)' }
    if ($rbDetName.Checked) { return "Programs list entry like '$($txtDet1.Text)'" + $(if ($txtDet2.Text) { " with version >= $($txtDet2.Text)" } else { '' }) }
    if ($rbDetFile.Checked) { return "File '$($txtDet1.Text)'" + $(if ($txtDet2.Text) { " with version >= $($txtDet2.Text)" } else { ' exists' }) }
    return "Registry '$(ConvertTo-PSRegPath $txtDet1.Text)'" + $(if ($txtDet2.Text) { " value '$($txtDet2.Text)'" } else { '' }) + $(if ($txtDet3.Text) { " = / >= '$($txtDet3.Text)'" } else { '' })
}

function Update-UiState
{
    $isMsi = $rbInstMsi.Checked
    $lblMst.Enabled = $isMsi; $cmbMst.Enabled = $isMsi; $btnReadMsi.Enabled = $isMsi
    if ($isMsi) { $lblInstArgs.Text = 'Extra MSI properties' } else { $lblInstArgs.Text = 'Parameters' }
    $numDefer.Enabled = $chkDefer.Checked
    $txtEndMsg.Enabled = $chkEndMsg.Checked

    if ($rbDetMsi.Checked) { $lblDet1.Text = 'Product Code *'; $lblDet2.Text = ''; $lblDet3.Text = '' }
    elseif ($rbDetName.Checked) { $lblDet1.Text = 'Display name * (* wildcard)'; $lblDet2.Text = 'Minimum version'; $lblDet3.Text = '' }
    elseif ($rbDetFile.Checked) { $lblDet1.Text = 'File path * (%ProgramFiles%..)'; $lblDet2.Text = 'Minimum file version'; $lblDet3.Text = '' }
    else { $lblDet1.Text = 'Registry key *'; $lblDet2.Text = 'Value name'; $lblDet3.Text = 'Value / min version' }
    $txtDet2.Enabled = [bool]$lblDet2.Text
    $txtDet3.Enabled = [bool]$lblDet3.Text

    $lblUnMatch.Enabled = $rbUnName.Checked; $cmbUnMatch.Enabled = $rbUnName.Checked
    if ($rbUnName.Checked)
    {
        $lblUn1.Text = 'Display name *'; $lblUn2.Text = 'EXE silent switches'
        $lblUnHint.Text = 'Removes every matching entry of the Programs list (all versions). MSI entries use msiexec /x automatically; switches are only used for EXE entries (e.g. /S, /VERYSILENT).'
    }
    elseif ($rbUnMsi.Checked)
    {
        $lblUn1.Text = 'Product Code or .msi *'; $lblUn2.Text = 'Extra MSI properties'
        $lblUnHint.Text = 'A GUID is sent to -ProductCode automatically, a file name to -FilePath.'
    }
    else
    {
        $lblUn1.Text = 'Uninstaller path *'; $lblUn2.Text = 'Parameters'
        $lblUnHint.Text = 'Full path of the installed uninstaller, e.g. $envProgramFiles\Vendor\App\uninst.exe  -  or a file name from the package Files folder.'
    }
}

$script:Updating = $false
function Update-Previews
{
    if ($script:Updating) { return }
    $script:Updating = $true
    try
    {
        Update-UiState
        $lblPkgName.Text = 'Package name:   ' + (Get-PackageName)
        $txtInstPreview.Text = "## Install`r`n" + (Get-InstallCode)
        $txtUnPreview.Text = "## Uninstall`r`n" + (Get-UninstallCode)
        $txtDetPreview.Text = Get-DetectionScript
    }
    catch { }
    finally { $script:Updating = $false }
}

function Set-SessionValue([string]$Text, [string]$Name, [string]$Literal)
{
    $rx = New-Object System.Text.RegularExpressions.Regex("(?m)^(\s*$Name\s*=\s*)('[^']*'|\`$true|\`$false|@\([^)\r\n]*\))")
    if (-not $rx.IsMatch($Text)) { Write-Log "WARNING: '$Name' not found in the template script - left unchanged."; return $Text }
    $eval = [System.Text.RegularExpressions.MatchEvaluator]({ param($m) $m.Groups[1].Value + $Literal }.GetNewClosure())
    return $rx.Replace($Text, $eval, 1)
}

function Add-AfterMarker([string]$Text, [string]$Marker, [string]$Code)
{
    $idx = $Text.IndexOf($Marker)
    if ($idx -lt 0) { Write-Log "WARNING: marker '$Marker' not found in the template script."; return $Text }
    $end = $idx + $Marker.Length
    return $Text.Substring(0, $end) + "`r`n" + $Code + $Text.Substring($end)
}

function New-DeploymentScript
{
    $t = $TemplateText
    $procs = Get-ProcessList
    $procLiteral = '@(' + (($procs | ForEach-Object { Q $_ }) -join ', ') + ')'

    $t = Set-SessionValue $t 'AppVendor' (Q $txtVendor.Text.Trim())
    $t = Set-SessionValue $t 'AppName' (Q $txtAppName.Text.Trim())
    $t = Set-SessionValue $t 'AppVersion' (Q $txtVersion.Text.Trim())
    $t = Set-SessionValue $t 'AppArch' (Q $cmbArch.Text)
    $t = Set-SessionValue $t 'AppLang' (Q $cmbLang.Text.ToUpper())
    $t = Set-SessionValue $t 'AppRevision' (Q ('{0:D2}' -f [int]$numRev.Value))
    $t = Set-SessionValue $t 'AppProcessesToClose' $procLiteral
    $t = Set-SessionValue $t 'AppScriptDate' (Q (Get-Date -Format 'yyyy-MM-dd'))
    $t = Set-SessionValue $t 'AppScriptAuthor' (Q $txtAuthor.Text.Trim())
    $t = Set-SessionValue $t 'RequireAdmin' $(if ($rbSystem.Checked) { '$true' } else { '$false' })

    # Deferral
    if ($chkDefer.Checked) { $t = $t.Replace('DeferTimes = 3', 'DeferTimes = ' + [int]$numDefer.Value) }
    else { $t = $t.Replace('AllowDefer = $true', 'AllowDefer = $false') }

    # End-of-install message (stock template shows a demo text - remove or replace it)
    $rxEnd = New-Object System.Text.RegularExpressions.Regex('\r?\n[ \t]*## Display a message at the end of the install\.\r?\n[ \t]*if \(!\$adtSession\.UseDefaultMsi\)\r?\n[ \t]*\{\r?\n[ \t]*Show-ADTInstallationPrompt[^\r\n]*\r?\n[ \t]*\}')
    if ($chkEndMsg.Checked -and $txtEndMsg.Text.Trim())
    {
        $endCode = "`r`n    ## [$CompanyName] Message at the end of the install (not shown in silent mode).`r`n    Show-ADTInstallationPrompt -Message " + (Q $txtEndMsg.Text.Trim()) + " -ButtonRightText 'OK' -NoWait"
    }
    else { $endCode = '' }
    $t = $rxEnd.Replace($t, [System.Text.RegularExpressions.MatchEvaluator]({ param($m) $endCode }.GetNewClosure()), 1)

    # Already-installed check at the very start of Pre-Install (first occurrence = Install-ADTDeployment)
    if ($chkSkipIfPresent.Checked)
    {
        $check = @(
            "## [$CompanyName] Skip the installation if the application is already present (same logic as the Intune detection)."
            (Get-DetectionCheck)
            'if ($detected)'
            '{'
            '    Write-ADTLogEntry -Message "[$($adtSession.InstallName)] is already installed - nothing to do."'
            '    return'
            '}'
        ) -join "`r`n"
        $t = Add-AfterMarker $t '$adtSession.InstallPhase = "Pre-$($adtSession.DeploymentType)"' ("`r`n" + (Format-Indent $check))
    }

    $t = Add-AfterMarker $t '## <Perform Installation tasks here>' (Format-Indent (Get-InstallCode))
    $t = Add-AfterMarker $t '## <Perform Uninstallation tasks here>' (Format-Indent (Get-UninstallCode))
    $repair = Get-RepairCode
    if ($repair) { $t = Add-AfterMarker $t '## <Perform Repair tasks here>' (Format-Indent $repair) }
    return $t
}

function New-IntuneInfo([string]$PackageName, [string]$PackageFolder)
{
    $behavior = if ($rbSystem.Checked) { 'System' } else { 'User' }
    $lines = @(
        "Package          : $PackageName"
        "Application      : $($txtVendor.Text) $($txtAppName.Text) $($txtVersion.Text) ($($cmbArch.Text), $($cmbLang.Text))"
        "Built by         : $($txtAuthor.Text) on $(Get-Date -Format 'yyyy-MM-dd HH:mm') with PSADT $PsadtVersion"
        ''
        '--- Intune Win32 app -----------------------------------------------------------'
        'Install command  : Invoke-AppDeployToolkit.exe -DeploymentType Install'
        'Uninstall command: Invoke-AppDeployToolkit.exe -DeploymentType Uninstall'
        "Install behavior : $behavior"
        'Device restart   : Determine behavior based on return codes'
        'Return codes     : 0 Success | 1707 Success | 3010 Soft reboot | 1641 Hard reboot | 1618 Retry'
        '                   1602 = user deferred (add as "Retry" if deferral is enabled)'
        "Detection        : Custom script  ->  Intune\Detect-Application.ps1"
        "                   ($(Get-DetectionSummary))"
        ''
        '--- Package the content manually (if the .intunewin was not built) -------------'
        "IntuneWinAppUtil.exe -c `"$PackageFolder\Source`" -s Invoke-AppDeployToolkit.exe -o `"$PackageFolder\Intune`" -q"
        ''
        '--- Logs on the device ----------------------------------------------------------'
        'System context   : C:\Windows\Logs\Software'
        'User context     : C:\ProgramData\Logs\Software'
        ''
        '--- Test locally (elevated prompt, from the Source folder) ---------------------'
        '.\Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Interactive'
        '.\Invoke-AppDeployToolkit.exe -DeploymentType Uninstall -DeployMode Silent'
    )
    return ($lines -join "`r`n")
}

function Test-Input
{
    $errors = New-Object System.Collections.Generic.List[string]
    if (-not $txtVendor.Text.Trim()) { $errors.Add('Vendor is required (tab 1).') }
    if (-not $txtAppName.Text.Trim()) { $errors.Add('Application name is required (tab 1).') }
    if (-not $txtVersion.Text.Trim()) { $errors.Add('Version is required (tab 1).') }
    $src = $txtSource.Text.Trim()
    if (-not $src -or -not (Test-Path -LiteralPath $src -PathType Container)) { $errors.Add('Installer source folder not found (tab 2).') }
    if (-not $cmbInstFile.Text.Trim()) { $errors.Add('Select the installer file (tab 3).') }
    elseif ($src -and -not (Test-Path -LiteralPath (Join-Path $src $cmbInstFile.Text.Trim()))) { $errors.Add("Installer file '$($cmbInstFile.Text)' is not in the source folder (tab 3).") }
    if ($rbInstMsi.Checked -and $cmbInstFile.Text.Trim() -and $cmbInstFile.Text.Trim() -notmatch '\.msi$') { $errors.Add('MSI type selected but the installer file is not a .msi (tab 3).') }
    if ((Get-DetectionCheck).StartsWith('# <')) { $errors.Add('Complete the detection rule (tab 4).') }
    if ((Get-UninstallCode).StartsWith('# <')) { $errors.Add('Complete the uninstall settings (tab 5).') }
    return ,$errors
}

function New-PackageMetadata([string]$PackageName)
{
    # Package.json: read by Packager Studio (quality check, review sheet, update watcher).
    $wingetId = if (Get-Variable -Name PrefillWinGetId -Scope Script -ErrorAction SilentlyContinue) { $script:PrefillWinGetId } else { '' }
    [ordered]@{
        PackageName  = $PackageName
        Vendor       = $txtVendor.Text.Trim()
        AppName      = $txtAppName.Text.Trim()
        Version      = $txtVersion.Text.Trim()
        Architecture = $cmbArch.Text
        Language     = $cmbLang.Text
        Revision     = "R$($numRev.Value)"
        Context      = $(if ($rbSystem.Checked) { 'System' } else { 'User' })
        InstallType  = $(if ($rbInstMsi.Checked) { 'MSI' } else { 'EXE' })
        InstallFile  = $cmbInstFile.Text
        Detection    = (Get-DetectionSummary)
        WinGetId     = [string]$wingetId
        Author       = $txtAuthor.Text.Trim()
        Created      = (Get-Date -Format 'yyyy-MM-dd HH:mm')
        PsadtVersion = $PsadtVersion
    }
}

function Set-PrefillValues
{
    <#
    .SYNOPSIS
        Fills the wizard from a Packager Studio spec (object with Vendor, AppName, Version, Architecture, Language,
        Context, SourceFolder, InstallType, InstallFile, InstallArgs, DetectionType, DetectionValue, DetectionVersion,
        UninstallType, UninstallValue, UninstallArgs, Processes).
    #>
    param([Parameter(Mandatory = $true)]$Spec)

    $get = { param($n) if ($Spec.PSObject.Properties[$n] -and $null -ne $Spec.$n) { [string]$Spec.$n } else { '' } }
    $script:PrefillWinGetId = & $get 'WinGetId'
    $txtVendor.Text = & $get 'Vendor'
    $txtAppName.Text = & $get 'AppName'
    $txtVersion.Text = & $get 'Version'
    if (& $get 'Architecture') { $cmbArch.Text = & $get 'Architecture' }
    if (& $get 'Language') { $cmbLang.Text = & $get 'Language' }
    if (& $get 'Processes') { $txtProcs.Text = & $get 'Processes' }
    if ((& $get 'Context') -eq 'User') { $rbUser.Checked = $true; $rbSystem.Checked = $false } else { $rbSystem.Checked = $true; $rbUser.Checked = $false }

    $txtSource.Text = & $get 'SourceFolder'
    $isMsi = (& $get 'InstallType') -eq 'MSI'
    $rbInstMsi.Checked = $isMsi; $rbInstExe.Checked = -not $isMsi
    Update-FileLists
    $cmbInstFile.Text = & $get 'InstallFile'
    $txtInstArgs.Text = & $get 'InstallArgs'

    $detType = & $get 'DetectionType'
    $rbDetMsi.Checked = ($detType -eq 'MSI'); $rbDetName.Checked = ($detType -eq 'Name')
    $rbDetFile.Checked = ($detType -eq 'File'); $rbDetReg.Checked = ($detType -eq 'Registry')
    $txtDet1.Text = & $get 'DetectionValue'
    $txtDet2.Text = & $get 'DetectionVersion'
    $txtDet3.Text = ''

    $unType = & $get 'UninstallType'
    $rbUnMsi.Checked = ($unType -eq 'MSI'); $rbUnName.Checked = ($unType -eq 'Name'); $rbUnExe.Checked = ($unType -eq 'EXE')
    Update-FileLists
    $cmbUn1.Text = & $get 'UninstallValue'
    $txtUn2.Text = & $get 'UninstallArgs'
    Update-Previews
    Write-Log "Pre-filled by Packager Studio: $(& $get 'Vendor') $(& $get 'AppName') $(& $get 'Version'). Review every tab, then click Create package."
}

function Invoke-CreatePackage
{
    $errors = Test-Input
    if ($errors.Count -gt 0)
    {
        [System.Windows.Forms.MessageBox]::Show(($errors -join "`r`n"), 'Missing information', 'OK', 'Warning') | Out-Null
        return
    }

    $pkgName = Get-PackageName
    $outRoot = $txtOutput.Text.Trim()
    if (-not $outRoot) { $outRoot = $DefaultOutput }
    $pkgFolder = Join-Path -Path $outRoot -ChildPath $pkgName
    $srcFolder = Join-Path -Path $pkgFolder -ChildPath 'Source'
    $intuneFolder = Join-Path -Path $pkgFolder -ChildPath 'Intune'

    if (Test-Path -LiteralPath $pkgFolder)
    {
        $answer = [System.Windows.Forms.MessageBox]::Show("The package folder already exists:`r`n$pkgFolder`r`n`r`nReplace it?", 'Package exists', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { Write-Log 'Cancelled - existing package kept.'; return }
        Remove-Item -LiteralPath $pkgFolder -Recurse -Force
    }

    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $btnCreate.Enabled = $false
    try
    {
        Write-Log "Creating $pkgName ..."
        New-Item -ItemType Directory -Path $srcFolder -Force | Out-Null
        New-Item -ItemType Directory -Path $intuneFolder -Force | Out-Null

        # 1. Toolkit content (everything except the tooling)
        Get-ChildItem -LiteralPath $Root -Force | Where-Object { $ExcludedItems -notcontains $_.Name -and $_.Extension -ne '.lnk' } | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $srcFolder -Recurse -Force
        }
        Write-Log 'Toolkit and branding copied.'

        # 2. Installer files
        $filesDir = Join-Path -Path $srcFolder -ChildPath 'Files'
        Get-ChildItem -LiteralPath $filesDir -Filter '*.txt' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Add * Here.txt' } | Remove-Item -Force
        $supportDir = Join-Path -Path $srcFolder -ChildPath 'SupportFiles'
        Get-ChildItem -LiteralPath $supportDir -Filter '*.txt' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Add * Here.txt' } | Remove-Item -Force
        Get-ChildItem -LiteralPath $txtSource.Text.Trim() -Force | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $filesDir -Recurse -Force
        }
        Write-Log "Installer files copied to Source\Files ($((Get-ChildItem -LiteralPath $filesDir -Recurse -File).Count) file(s))."

        # 3. Deployment script (UTF-8 with BOM so accents survive Windows PowerShell 5.1)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText((Join-Path $srcFolder 'Invoke-AppDeployToolkit.ps1'), (New-DeploymentScript), $utf8Bom)
        Write-Log 'Invoke-AppDeployToolkit.ps1 generated.'

        # 4. Intune helpers
        [System.IO.File]::WriteAllText((Join-Path $intuneFolder 'Detect-Application.ps1'), (Get-DetectionScript), $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $intuneFolder 'Intune-Info.txt'), (New-IntuneInfo -PackageName $pkgName -PackageFolder $pkgFolder), $utf8Bom)
        Write-Log 'Intune\Detect-Application.ps1 and Intune\Intune-Info.txt written.'
        [System.IO.File]::WriteAllText((Join-Path $pkgFolder 'Package.json'), ((New-PackageMetadata -PackageName $pkgName) | ConvertTo-Json), $utf8Bom)

        # 5. Optional .intunewin
        if ($chkIntuneWin.Checked -and $chkIntuneWin.Enabled)
        {
            Write-Log 'Building .intunewin (this can take a while for large installers)...'
            [System.Windows.Forms.Application]::DoEvents()
            $argList = "-c `"$srcFolder`" -s Invoke-AppDeployToolkit.exe -o `"$intuneFolder`" -q"
            $p = Start-Process -FilePath $IntuneWinUtil -ArgumentList $argList -Wait -PassThru -WindowStyle Hidden
            $built = Join-Path $intuneFolder 'Invoke-AppDeployToolkit.intunewin'
            if ($p.ExitCode -eq 0 -and (Test-Path -LiteralPath $built))
            {
                Rename-Item -LiteralPath $built -NewName "$pkgName.intunewin" -Force
                Write-Log "Intune\$pkgName.intunewin created."
            }
            else { Write-Log "WARNING: IntuneWinAppUtil exited with code $($p.ExitCode)." }
        }

        Write-Log "DONE: $pkgFolder"
        if ($chkOpen.Checked) { Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$pkgFolder`"" }
    }
    catch
    {
        Write-Log "ERROR: $($_.Exception.Message)"
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Package creation failed', 'OK', 'Error') | Out-Null
    }
    finally
    {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        $btnCreate.Enabled = $true
    }
}
#endregion

#region ---------------------------------------------------------------- Events
$btnSource.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Folder that contains the installer (its whole content is copied to Files)'
    if ($txtSource.Text -and (Test-Path -LiteralPath $txtSource.Text)) { $dlg.SelectedPath = $txtSource.Text }
    if ($dlg.ShowDialog() -eq 'OK') { $txtSource.Text = $dlg.SelectedPath; Update-FileLists; Write-Log "Source: $($dlg.SelectedPath)" }
})
$btnRefresh.Add_Click({ Update-FileLists; Update-Previews })
$btnOutput.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Where to create the package folder'
    if ($dlg.ShowDialog() -eq 'OK') { $txtOutput.Text = $dlg.SelectedPath }
})
$txtSource.Add_Leave({ Update-FileLists })

$btnReadMsi.Add_Click({
    try
    {
        $msi = Join-Path $txtSource.Text.Trim() $cmbInstFile.Text.Trim()
        if (-not ($cmbInstFile.Text.Trim() -match '\.msi$') -or -not (Test-Path -LiteralPath $msi -PathType Leaf)) { Write-Log 'Select an existing .msi first.'; return }
        $props = Get-MsiProperties -Path $msi
        if ($props.Manufacturer -and -not $txtVendor.Text) { $txtVendor.Text = $props.Manufacturer }
        if ($props.ProductName -and -not $txtAppName.Text) { $txtAppName.Text = $props.ProductName }
        if ($props.ProductVersion -and -not $txtVersion.Text) { $txtVersion.Text = $props.ProductVersion }
        if ($props.ProductCode)
        {
            $rbDetMsi.Checked = $true; $txtDet1.Text = $props.ProductCode
            $rbUnMsi.Checked = $true; $cmbUn1.Text = $props.ProductCode
        }
        Write-Log "MSI: $($props.ProductName) $($props.ProductVersion) | $($props.Manufacturer) | ProductCode $($props.ProductCode) | UpgradeCode $($props.UpgradeCode)"
        Write-Log 'Detection and uninstall set to the Product Code. Shorten the vendor/name on tab 1 if needed.'
    }
    catch { Write-Log "Could not read the MSI: $($_.Exception.Message)" }
})

$btnCreate.Add_Click({ Invoke-CreatePackage })

foreach ($r in $rbInstMsi, $rbInstExe, $rbUnName, $rbUnMsi, $rbUnExe)
{
    $r.Add_CheckedChanged({ param($s, $e) if ($s.Checked) { Update-FileLists; Update-Previews } })
}
$watch = @($txtVendor, $txtAppName, $txtVersion, $cmbArch, $cmbLang, $numRev, $txtProcs, $rbSystem, $rbUser,
    $chkDefer, $numDefer, $chkEndMsg, $txtEndMsg, $cmbInstFile, $cmbMst, $txtInstArgs,
    $rbDetMsi, $rbDetName, $rbDetFile, $rbDetReg, $txtDet1, $txtDet2, $txtDet3, $chkSkipIfPresent,
    $cmbUn1, $txtUn2, $cmbUnMatch)
foreach ($c in $watch)
{
    if ($c -is [System.Windows.Forms.RadioButton] -or $c -is [System.Windows.Forms.CheckBox]) { $c.Add_CheckedChanged({ Update-Previews }) }
    elseif ($c -is [System.Windows.Forms.NumericUpDown]) { $c.Add_ValueChanged({ Update-Previews }) }
    elseif ($c -is [System.Windows.Forms.ComboBox]) { $c.Add_TextChanged({ Update-Previews }); $c.Add_SelectedIndexChanged({ Update-Previews }) }
    else { $c.Add_TextChanged({ Update-Previews }) }
}
#endregion

Update-Previews
Write-Log "Ready. Template: PSADT $PsadtVersion, company '$CompanyName'. Packages go to: $DefaultOutput"
if ($PrefillFile -and (Test-Path -LiteralPath $PrefillFile))
{
    try { Set-PrefillValues -Spec (Get-Content -LiteralPath $PrefillFile -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { Write-Log "Could not pre-fill from Packager Studio: $($_.Exception.Message)" }
}
[void]$form.ShowDialog()
$form.Dispose()

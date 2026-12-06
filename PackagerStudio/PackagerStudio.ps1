<#
.SYNOPSIS
    Packager Studio - the packaging team's desktop app (WPF).

.DESCRIPTION
    Analyze installers, look apps up in the WinGet catalogue (description, latest version, silent switches,
    official download with SHA256 check), ask the AI assistant, reuse proven PSADT v4 scripts, read logs and
    explain exit codes, and open the PSADT package wizard.

    All logic lives in PackagerStudio.Core.psm1 (tested); this file is only the user interface.

.NOTES
    Start it from the Start Menu shortcut (Create-Shortcut.ps1) or:
        powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\PackagerStudio\PackagerStudio.ps1
#>
[CmdletBinding()]
param(
    # CI: build and briefly show the window, then exit 0 (no dialogs). Catches startup bugs the XAML test cannot.
    [switch]$SmokeTest
)

# WPF needs a single-threaded apartment
if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne 'STA')
{
    # Do NOT use Start-Process -WindowStyle Hidden here: Windows would apply it to the WPF window too.
    $exe = (Get-Process -Id $PID).Path
    Start-Process -FilePath $exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
    return
}

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

# Any startup error is shown and logged (the console window is hidden, so it would otherwise be invisible).
$StartupLog = Join-Path ([System.Environment]::GetFolderPath('LocalApplicationData')) 'PackagerStudio\startup.log'
trap
{
    $msg = "Packager Studio could not start.`r`n`r`n$($_.Exception.Message)`r`n`r`nScript line $($_.InvocationInfo.ScriptLineNumber): $("$($_.InvocationInfo.Line)".Trim())`r`n`r`nLog: $StartupLog"
    try
    {
        New-Item -ItemType Directory -Path (Split-Path $StartupLog -Parent) -Force | Out-Null
        Add-Content -LiteralPath $StartupLog -Value "$(Get-Date -Format s)  PS $($PSVersionTable.PSVersion)  $($_.Exception.GetType().FullName)`r`n$msg`r`n$($_.ScriptStackTrace)`r`n"
    }
    catch { $null = $_ }
    if ($SmokeTest) { Write-Output "SMOKE FAIL: $msg"; exit 1 }
    [void][System.Windows.Forms.MessageBox]::Show($msg, 'Packager Studio', 'OK', 'Error')
    exit 1
}

#region ------------------------------------------------------------ Paths, settings, branding
$AppRoot = $PSScriptRoot
$CoreModule = Join-Path $AppRoot 'PackagerStudio.Core.psm1'
$ScriptsPath = Join-Path $AppRoot 'Scripts'
Import-Module $CoreModule -Force
$Settings = Get-PKSSettings

function Get-TemplateRoot
{
    if ($Settings.TemplatePath -and (Test-Path -LiteralPath (Join-Path $Settings.TemplatePath 'Invoke-AppDeployToolkit.ps1'))) { return $Settings.TemplatePath }
    return (Split-Path -Path $AppRoot -Parent)
}
$TemplateRoot = Get-TemplateRoot

[xml]$xaml = Get-Content -LiteralPath (Join-Path $AppRoot 'UI\MainWindow.xaml') -Raw -Encoding UTF8
$window = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($node in $xaml.SelectNodes('//*[@*[local-name()="Name"]]'))
{
    $name = ($node.Attributes | Where-Object { $_.LocalName -eq 'Name' } | Select-Object -First 1).Value
    $ctl = $window.FindName($name)
    if ($ctl) { $ui[$name] = $ctl }
}

$PsadtVersion = 'unknown'
try
{
    $cfg = Import-PowerShellDataFile -Path (Join-Path $TemplateRoot 'Config\config.psd1')
    if ($null -ne $cfg.UI.FluentAccentColor)
    {
        $argb = [int64]$cfg.UI.FluentAccentColor; if ($argb -lt 0) { $argb += 4294967296 }
        $color = [System.Windows.Media.Color]::FromRgb([byte](($argb -shr 16) -band 0xFF), [byte](($argb -shr 8) -band 0xFF), [byte]($argb -band 0xFF))
        # ::new, not New-Object: New-Object wraps the brush in a PSObject that WPF cannot use as a Brush.
        $window.Resources['Accent'] = [System.Windows.Media.SolidColorBrush]::new($color)
    }
    $tpl = [System.IO.File]::ReadAllText((Join-Path $TemplateRoot 'Invoke-AppDeployToolkit.ps1'))
    if ($tpl -match "DeployAppScriptVersion\s*=\s*'([^']+)'") { $PsadtVersion = $Matches[1] }
}
catch { Write-Verbose "Branding not loaded: $($_.Exception.Message)" }

$logo = Join-Path $TemplateRoot 'Assets\AppIcon.png'
if (Test-Path -LiteralPath $logo)
{
    $bmp = [System.Windows.Media.Imaging.BitmapImage]::new()
    $bmp.BeginInit(); $bmp.CacheOption = 'OnLoad'; $bmp.UriSource = [System.Uri]::new($logo); $bmp.EndInit()
    $ui.ImgLogo.Source = $bmp
    $window.Icon = $bmp
}
$ui.TxtVersion.Text = "PSADT $PsadtVersion  |  Packager Studio 0.6"
$window.Title = 'Packager Studio'
#endregion

#region ------------------------------------------------------------ Helpers
function Set-Status([string]$Text) { $ui.TxtStatus.Text = $Text }

function Show-Error([string]$Text)
{
    Set-Status "Error: $Text"
    [void][System.Windows.MessageBox]::Show($window, $Text, 'Packager Studio', 'OK', 'Warning')
}

function Copy-Text([string]$Text, [string]$What = 'Text')
{
    if ($Text) { [System.Windows.Clipboard]::SetText($Text); Set-Status "$What copied to the clipboard." }
}

function Format-Description([string]$Text, [int]$Max = 600)
{
    if (-not $Text) { return '' }
    $t = ($Text -replace '(\r?\n){3,}', "`n`n").Trim()
    if ($t.Length -le $Max) { return $t }
    return $t.Substring(0, $Max).TrimEnd() + ' ...'
}

function Open-Url([string]$Url)
{
    if ($Url -match '^https?://') { Start-Process $Url } else { Set-Status 'No link available.' }
}

# Background work so the window never freezes: each job runs in its own runspace with the core module.
$script:Jobs = New-Object System.Collections.ArrayList
$script:Timer = New-Object System.Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:Timer.Add_Tick({
        foreach ($job in @($script:Jobs))
        {
            if (-not $job.Handle.IsCompleted) { continue }
            [void]$script:Jobs.Remove($job)
            $result = $null; $err = $null
            try
            {
                $result = $job.PS.EndInvoke($job.Handle)
                if ($job.PS.Streams.Error.Count -gt 0 -and -not $result) { $err = $job.PS.Streams.Error[0].Exception.Message }
            }
            catch
            {
                $err = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
            }
            finally { $job.PS.Dispose() }
            try { & $job.OnDone $result $err } catch { Show-Error $_.Exception.Message }
        }
        if ($script:Jobs.Count -eq 0) { $script:Timer.Stop(); $ui.Busy.Visibility = 'Collapsed' }
    })

function Start-Work
{
    param([string]$Status, [scriptblock]$Work, [hashtable]$Params = @{}, [scriptblock]$OnDone)
    $ps = [System.Management.Automation.PowerShell]::Create()
    [void]$ps.AddScript({
            param($ModulePath, $WorkText, $Params)
            $ProgressPreference = 'SilentlyContinue'
            Import-Module $ModulePath
            & ([scriptblock]::Create($WorkText)) @Params
        }).AddArgument($CoreModule).AddArgument($Work.ToString()).AddArgument($Params)
    [void]$script:Jobs.Add([pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); OnDone = $OnDone })
    $ui.Busy.Visibility = 'Visible'
    Set-Status $Status
    $script:Timer.Start()
}

$Pages = @{ Home = 'PageHome'; Analyze = 'PageAnalyze'; Catalog = 'PageCatalog'; Ai = 'PageAi'; Scripts = 'PageScripts'; Logs = 'PageLogs'; Package = 'PagePackage'; Reverse = 'PageReverse'; Qa = 'PageQa'; Updates = 'PageUpdates'; Settings = 'PageSettings' }
function Show-Page([string]$Name)
{
    if ($Name -eq 'Qa' -and $ui.CmbQaPackage -and -not $ui.CmbQaPackage.ItemsSource) { Update-QaPackageList }
    foreach ($p in $Pages.Keys) { $ui[$Pages[$p]].Visibility = if ($p -eq $Name) { 'Visible' } else { 'Collapsed' } }
    $nav = $ui["Nav$Name"]
    if ($nav -and -not $nav.IsChecked) { $nav.IsChecked = $true }
}
foreach ($p in $Pages.Keys)
{
    $ui["Nav$p"].Tag = $p
    $ui["Nav$p"].Add_Checked({ param($s, $e) Show-Page $s.Tag })
}

$script:LastInstaller = $null
$script:LastManifest = $null
$script:LastAdvice = $null
$script:WizardOverrides = $null
$script:CurrentLog = @()
#endregion

#region ------------------------------------------------------------ Home
$ui.TxtWelcome.Text = "Welcome, $([System.Environment]::UserName)"
$wingetOk = [bool](Get-Command -Name winget.exe -ErrorAction SilentlyContinue) -or [bool](Get-Command -Name Find-WinGetPackage -ErrorAction SilentlyContinue)
$ui.TxtEnv.Text = @(
    "Template: $TemplateRoot  (PSADT $PsadtVersion)"
    "Windows $([System.Environment]::OSVersion.Version)  |  PowerShell $($PSVersionTable.PSVersion)"
    "WinGet catalogue: $(if ($wingetOk) { 'available' } else { 'winget not found - install App Installer to use the catalogue' })"
    "AI assistant: $(if ($Settings.AiProvider -and $Settings.AiProvider -ne 'None') { $Settings.AiProvider } else { 'off (Settings)' })"
) -join "`n"
$ui.TileAnalyze.Add_Click({ Show-Page Analyze })
$ui.TileCatalog.Add_Click({ Show-Page Catalog; $ui.TxtSearch.Focus() })
$ui.TileAi.Add_Click({ Show-Page Ai })
$ui.TileScripts.Add_Click({ Show-Page Scripts })
$ui.TileLogs.Add_Click({ Show-Page Logs })
$ui.TilePackage.Add_Click({ Show-Page Package })
#endregion

#region ------------------------------------------------------------ Analyze
function Start-Analysis([string]$Path)
{
    Start-Work -Status "Analyzing $([System.IO.Path]::GetFileName($Path))..." -Params @{ Path = $Path } -Work {
        param($Path) Get-PKSInstallerInfo -Path $Path
    } -OnDone {
        param($r, $err)
        if ($err) { Show-Error $err; return }
        $i = @($r)[0]
        $script:LastInstaller = $i
        $ui.CardAnalysis.Visibility = 'Visible'
        $ui.TxtAnTitle.Text = "$($i.FileName)  ($($i.SizeMB) MB)"
        $ui.AnType.Text = $i.TypeName
        $ui.AnProduct.Text = (@($i.ProductName, $i.ProductVersion, $(if ($i.CompanyName) { "- $($i.CompanyName)" })) -join ' ').Trim()
        $ui.AnProductCode.Text = if ($i.ProductCode) { "$($i.ProductCode)   (UpgradeCode $($i.UpgradeCode))" } else { 'n/a' }
        $ui.AnSwitches.Text = $i.InstallSwitches
        $ui.AnUninstall.Text = $i.UninstallHint
        $ui.AnNotes.Text = $i.Notes
        $ui.AnEvidence.Text = $i.Evidence
        $ui.AnCode.Text = "## Install`r`n$($i.PsadtInstall)`r`n`r`n## Uninstall`r`n$($i.PsadtUninstall)" +
        $(if ($i.ProductCode) { "`r`n`r`n## Detection (Intune): MSI Product Code $($i.ProductCode)" } else { '' })
        Set-Status "Detected: $($i.TypeName)."
    }
}
$ui.DropZone.Add_DragOver({ param($s, $e) $e.Effects = 'Copy'; $e.Handled = $true })
$ui.DropZone.Add_Drop({
        param($s, $e)
        $files = $e.Data.GetData([System.Windows.DataFormats]::FileDrop)
        if ($files) { Start-Analysis -Path @($files)[0] }
    })
$ui.BtnBrowseInstaller.Add_Click({
        $dlg = New-Object Microsoft.Win32.OpenFileDialog
        $dlg.Filter = 'Installers (*.msi;*.exe;*.msix;*.appx;*.msp)|*.msi;*.exe;*.msix;*.appx;*.msp|All files (*.*)|*.*'
        if ($dlg.ShowDialog($window)) { Start-Analysis -Path $dlg.FileName }
    })
$ui.BtnAnCopy.Add_Click({ Copy-Text $ui.AnCode.Text 'PSADT code' })
$ui.BtnAnWinget.Add_Click({
        $i = $script:LastInstaller
        $q = if ($i -and $i.ProductName) { $i.ProductName -replace '\s+\d[\d\.]*.*$', '' } elseif ($i) { [System.IO.Path]::GetFileNameWithoutExtension($i.FileName) -replace '[-_ ]?v?\d[\d\.]*.*$', '' } else { '' }
        Show-Page Catalog; $ui.TxtSearch.Text = $q; Start-Search
    })
$ui.BtnAnAi.Add_Click({
        $i = $script:LastInstaller
        Show-Page Ai
        if ($i) { $ui.TxtAiQuestion.Text = "How do I silently install and uninstall $(if ($i.ProductName) { $i.ProductName } else { $i.FileName }) ($($i.TypeName)) with PSADT v4, and how should Intune detect it?" }
    })
#endregion

#region ------------------------------------------------------------ Catalogue
foreach ($a in 'x64', 'x86', 'arm64') { [void]$ui.CmbArch.Items.Add($a) }
$ui.CmbArch.SelectedItem = if ($Settings.Architecture) { $Settings.Architecture } else { 'x64' }

function Start-Search
{
    $q = $ui.TxtSearch.Text.Trim()
    if (-not $q) { return }
    Start-Work -Status "Searching the catalogue for '$q'..." -Params @{ Query = $q } -Work {
        param($Query) Find-PKSWingetPackage -Query $Query
    } -OnDone {
        param($r, $err)
        if ($err) { Show-Error $err; return }
        $ui.LstResults.ItemsSource = @($r)
        Set-Status "$(@($r).Count) result(s)."
    }
}

function Show-Advice
{
    $m = $script:LastManifest
    if (-not $m) { return }
    $a = Get-PKSPackagingAdvice -Manifest $m -Architecture $ui.CmbArch.SelectedItem
    $script:LastAdvice = $a
    if (-not $a.Installer) { $ui.AdvSummary.Text = 'No installer in the catalogue.'; return }
    $ui.AdvSummary.Text = "Installer: $($a.Installer.Architecture) $($a.Installer.Type) ($($a.FileName))  |  Context: $($a.Context)  |  Silent: $($a.SilentSwitches)`nDetection: $($a.Detection)"
    $ui.AdvCode.Text = "## Install`r`n$($a.PsadtInstall)`r`n`r`n## Uninstall`r`n$($a.PsadtUninstall)`r`n`r`n## Notes: $($a.Notes)"
    $ui.AdvWarnings.Text = (@($a.Warnings) | ForEach-Object { "! $_" }) -join "`n"
}

$ui.BtnSearch.Add_Click({ Start-Search })
$ui.TxtSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Start-Search } })
$ui.CmbArch.Add_SelectionChanged({ Show-Advice })
$ui.LstResults.Add_SelectionChanged({
        $sel = $ui.LstResults.SelectedItem
        if (-not $sel) { return }
        Start-Work -Status "Reading the catalogue entry of $($sel.Id)..." -Params @{ Id = $sel.Id; Version = $sel.Version } -Work {
            param($Id, $Version)
            $v = if ($Version -and $Version -notmatch '^(Unknown|<|$)') { $Version } else { $null }
            Get-PKSWingetManifest -Id $Id -Version $v
        } -OnDone {
            param($r, $err)
            if ($err) { Show-Error "Could not read the catalogue entry: $err"; return }
            $m = @($r)[0]
            $script:LastManifest = $m
            $script:WizardOverrides = $null
            $ui.PanelApp.Visibility = 'Visible'
            $ui.AppTitle.Text = "$($m.Name) $($m.Version)"
            $ui.AppMeta.Text = "$($m.Publisher)  |  $($m.Id)  |  License: $($m.License)  |  Released: $($m.ReleaseDate)"
            $ui.AppDesc.Text = Format-Description $m.Description
            $ui.GridInstallers.ItemsSource = @($m.Installers)
            Show-Advice
            Set-Status "Latest version in the catalogue: $($m.Version)."
            Start-Research -Name $m.Name -Manifest $m
        }
    })
$ui.BtnAppHome.Add_Click({ if ($script:LastManifest) { Open-Url $script:LastManifest.Homepage } })
$ui.BtnAppNotes.Add_Click({ if ($script:LastManifest) { Open-Url $script:LastManifest.ReleaseNotesUrl } })
$ui.BtnAdvCopy.Add_Click({ Copy-Text $ui.AdvCode.Text 'PSADT code' })
$ui.BtnAppAi.Add_Click({
        $m = $script:LastManifest
        Show-Page Ai
        if ($m) { $ui.TxtAiQuestion.Text = "How do I package $($m.Name) $($m.Version) for Intune with PSADT v4 (silent install, uninstall, detection, pitfalls)?" }
    })
function Get-DownloadPath
{
    $a = $script:LastAdvice; $m = $script:LastManifest
    Join-Path ([System.Environment]::GetFolderPath('UserProfile')) "Downloads\PackagerStudio\$($m.Id)\$($m.Version)\$($a.FileName)"
}

function Open-PackageWizard([string]$InstallerPath)
{
    $wizard = Join-Path $TemplateRoot 'New-ADTPackage-GUI.ps1'
    if (-not (Test-Path -LiteralPath $wizard)) { Show-Error "Package wizard not found in $TemplateRoot - set the template folder in Settings."; return }
    $spec = New-PKSPackageSpec -Manifest $script:LastManifest -Advice $script:LastAdvice -InstallerPath $InstallerPath -Architecture ([string]$ui.CmbArch.SelectedItem)
    if ($script:WizardOverrides)
    {
        foreach ($k in $script:WizardOverrides.Keys) { if ($script:WizardOverrides[$k]) { $spec | Add-Member -NotePropertyName $k -NotePropertyValue $script:WizardOverrides[$k] -Force } }
        $script:WizardOverrides = $null
    }
    $specDir = Join-Path ([System.IO.Path]::GetTempPath()) 'PackagerStudio'
    New-Item -ItemType Directory -Path $specDir -Force | Out-Null
    $specFile = Join-Path $specDir ("spec-{0:yyyyMMdd-HHmmss}.json" -f (Get-Date))
    $spec | ConvertTo-Json | Set-Content -LiteralPath $specFile -Encoding UTF8
    $exe = (Get-Process -Id $PID).Path
    Start-Process -FilePath $exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Minimized -File `"$wizard`" -PrefillFile `"$specFile`""
    Set-Status "Package wizard opened, pre-filled for $($spec.AppName) $($spec.Version) - review the tabs, then click Create package."
}

function Start-InstallerDownload([switch]$ThenPackage)
{
    $a = $script:LastAdvice; $m = $script:LastManifest
    if (-not $a -or -not $a.Installer.Url -or $a.Installer.Url -notmatch '^https://') { Show-Error 'No HTTPS download link for this installer.'; return }
    $script:PackageAfterDownload = [bool]$ThenPackage
    Start-Work -Status "Downloading $($a.FileName)..." -Params @{ Url = $a.Installer.Url; Sha = $a.Installer.Sha256; Dest = (Get-DownloadPath) } -Work {
        param($Url, $Sha, $Dest)
        New-Item -ItemType Directory -Path (Split-Path $Dest -Parent) -Force | Out-Null
        Invoke-WebRequest -Uri $Url -OutFile $Dest -UseBasicParsing -UserAgent 'PackagerStudio'
        $hash = (Get-FileHash -LiteralPath $Dest -Algorithm SHA256).Hash
        [pscustomobject]@{ Path = $Dest; Hash = $hash; Ok = ($Sha -and $hash -eq $Sha.ToUpper()) }
    } -OnDone {
        param($r, $err)
        if ($err) { Show-Error "Download failed: $err"; return }
        $d = @($r)[0]
        if (-not $d.Ok)
        {
            Remove-Item -LiteralPath $d.Path -Force -ErrorAction SilentlyContinue
            Show-Error "The downloaded file's SHA256 does NOT match the catalogue - it was deleted. Do not package it."
            return
        }
        Set-Status "Downloaded and verified (SHA256 matches the catalogue): $($d.Path)"
        if ($script:PackageAfterDownload) { Open-PackageWizard -InstallerPath $d.Path }
        else { Start-Process explorer.exe -ArgumentList "/select,`"$($d.Path)`"" }
    }
}

$ui.BtnDownload.Add_Click({ Start-InstallerDownload })
$ui.BtnCreatePkg.Add_Click({
        if (-not $script:LastAdvice -or -not $script:LastAdvice.Installer) { Show-Error 'Select an app in the WinGet results first.'; return }
        $path = Get-DownloadPath
        if (Test-Path -LiteralPath $path)
        {
            $expected = [string]$script:LastAdvice.Installer.Sha256
            $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
            if ($expected -and $hash -ne $expected.ToUpper()) { Remove-Item -LiteralPath $path -Force; Start-InstallerDownload -ThenPackage; return }
            Open-PackageWizard -InstallerPath $path
        }
        else { Start-InstallerDownload -ThenPackage }
    })
#endregion

#region ------------------------------------------------------------ App research (free sources)
function Start-Research([string]$Name, $Manifest)
{
    if (-not $Name) { return }
    $ui.ResSummary.Text = "Searching every free source for '$Name'..."
    $ui.GridResearch.ItemsSource = $null
    $ui.BtnInstallEvergreen.Visibility = 'Collapsed'
    Start-Work -Status "Researching $Name (WinGet, vendor site, Chocolatey, GitHub)..." -Params @{ Name = $Name; Manifest = $Manifest; Arch = [string]$ui.CmbArch.SelectedItem } -Work {
        param($Name, $Manifest, $Arch) Invoke-PKSAppResearch -Name $Name -Manifest $Manifest -Architecture $Arch
    } -OnDone {
        param($r, $err)
        if ($err) { $ui.ResSummary.Text = "Research failed: $err"; return }
        $x = @($r)[0]
        $ui.GridResearch.ItemsSource = @($x.Results)
        $ui.ResSummary.Text = if ($x.Latest)
        {
            "Newest version found: $($x.Latest)  ($($x.LatestSources -join ', '))" +
            $(if ($x.WingetBehind) { "`nThe WinGet catalogue is behind - package the newer version from the vendor download (check its hash/signature)." } else { '' })
        }
        else { 'No version found in the free sources. Check the vendor website.' }
        if (-not $script:LastManifest)
        {
            $ui.AppTitle.Text = $x.Name
            $ui.AppMeta.Text = "Not taken from WinGet - results from the other free sources$(if ($x.Homepage) { "  |  $($x.Homepage)" })"
        }
        # Research only returns descriptions of the same app, so a fuller one may replace a one-line WinGet summary
        if ($x.Description -and $x.Description.Length -gt $ui.AppDesc.Text.Length) { $ui.AppDesc.Text = Format-Description $x.Description }
        $evergreenMissing = @($x.Results | Where-Object { $_.Source -like '*Evergreen*' -and $_.Details -like '*not installed*' }).Count -gt 0
        $ui.BtnInstallEvergreen.Visibility = if ($evergreenMissing) { 'Visible' } else { 'Collapsed' }
        Set-Status $(if ($x.Latest) { "Newest version found: $($x.Latest)." } else { 'Research finished - no version found.' })
    }
}

$ui.BtnResearch.Add_Click({
        $q = $ui.TxtSearch.Text.Trim()
        if (-not $q) { $ui.TxtSearch.Focus(); return }
        $script:LastManifest = $null; $script:LastAdvice = $null
        $ui.PanelApp.Visibility = 'Visible'
        $ui.AppTitle.Text = $q; $ui.AppMeta.Text = ''; $ui.AppDesc.Text = ''
        $ui.GridInstallers.ItemsSource = $null
        $ui.AdvSummary.Text = 'Select an app in the WinGet results for packaging advice.'; $ui.AdvCode.Text = ''; $ui.AdvWarnings.Text = ''
        Start-Research -Name $q -Manifest $null
    })
$ui.BtnResOpen.Add_Click({
        $row = $ui.GridResearch.SelectedItem
        if ($row -and $row.Link) { Open-Url $row.Link } else { Set-Status 'Select a source that has a link.' }
    })
$ui.BtnInstallEvergreen.Add_Click({
        Start-Work -Status 'Installing Evergreen (free, PowerShell Gallery, current user)...' -Work {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
            if (-not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue)) { Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null }
            Install-Module -Name Evergreen -Scope CurrentUser -Force -AllowClobber
            (Get-Module -ListAvailable -Name Evergreen | Sort-Object Version -Descending | Select-Object -First 1).Version.ToString()
        } -OnDone {
            param($r, $err)
            if ($err) { Show-Error "Evergreen could not be installed: $err`n`nYour network may block the PowerShell Gallery - ask your IT team, or skip it: the other sources still work."; return }
            Set-Status "Evergreen $(@($r)[-1]) installed."
            $ui.BtnInstallEvergreen.Visibility = 'Collapsed'
            $name = if ($script:LastManifest) { $script:LastManifest.Name } else { $ui.TxtSearch.Text.Trim() }
            Start-Research -Name $name -Manifest $script:LastManifest
        }
    })
#endregion

#region ------------------------------------------------------------ AI assistant
function Update-AiStatus
{
    $ui.TxtAiStatus.Text = if ($Settings.AiProvider -and $Settings.AiProvider -ne 'None') {
        "Provider: $($Settings.AiProvider) $(if ($Settings.AiModel) { "($($Settings.AiModel))" }). Only your question and the app metadata are sent. Always test what the assistant suggests."
    } else { 'The AI assistant is off. Choose the AI service approved by your company in Settings.' }
}
Update-AiStatus
function Start-Ask([string]$Question)
{
    if (-not $Question.Trim()) { return }
    if (-not $Settings.AiProvider -or $Settings.AiProvider -eq 'None')
    {
        $ui.TxtAiAnswer.Text = "The AI assistant is off, so nothing was sent.`r`n`r`n" +
        "To turn it on: Settings > AI assistant > choose the provider approved by your company (for example your company's Azure OpenAI), enter its endpoint, model and API key, then Save.`r`n`r`n" +
        "Without AI you can already get most answers from the App catalogue (latest version, official installer, silent switches, ProductCode) and from Analyze installer."
        Set-Status 'AI assistant is off - see Settings.'
        return
    }
    $ui.TxtAiAnswer.Text = 'Thinking...'
    Start-Work -Status 'Asking the AI assistant...' -Params @{
        Question = $Question
        Installer = $(if ($ui.ChkAiInstaller.IsChecked) { $script:LastInstaller })
        Manifest = $(if ($ui.ChkAiApp.IsChecked) { $script:LastManifest })
        Settings = $Settings
    } -Work {
        param($Question, $Installer, $Manifest, $Settings)
        Invoke-PKSAIAssist -Question $Question -InstallerInfo $Installer -Manifest $Manifest -Settings $Settings
    } -OnDone {
        param($r, $err)
        if ($err) { $ui.TxtAiAnswer.Text = ''; Show-Error $err; return }
        $ui.TxtAiAnswer.Text = (@($r) -join "`n") -replace "`r?`n", "`r`n"
        Set-Status 'Answer received - review and test before use.'
    }
}
$ui.BtnAsk.Add_Click({ Start-Ask $ui.TxtAiQuestion.Text })
$ui.BtnQ1.Add_Click({ $ui.TxtAiQuestion.Text = 'What are the silent install and uninstall commands, and the PSADT v4 code?'; Start-Ask $ui.TxtAiQuestion.Text })
$ui.BtnQ2.Add_Click({ $ui.TxtAiQuestion.Text = 'What is the most reliable Intune detection method for this app?'; Start-Ask $ui.TxtAiQuestion.Text })
$ui.BtnQ3.Add_Click({ $ui.TxtAiQuestion.Text = 'What are the known pitfalls when installing this app as SYSTEM via Intune (per-user settings, licences, services, reboots)?'; Start-Ask $ui.TxtAiQuestion.Text })
$ui.BtnAiCopy.Add_Click({ Copy-Text $ui.TxtAiAnswer.Text 'Answer' })
#endregion

#region ------------------------------------------------------------ Script library
$script:AllScripts = @(Get-PKSScriptLibrary -Path $ScriptsPath | Select-Object *, @{ n = 'Display'; e = { "[$($_.Category)]  $($_.Title)" } })
$ui.LstScripts.DisplayMemberPath = 'Display'
function Update-ScriptList
{
    $f = $ui.TxtScriptFilter.Text.Trim()
    $ui.LstScripts.ItemsSource = @($script:AllScripts | Where-Object { -not $f -or $_.Title -like "*$f*" -or $_.Category -like "*$f*" -or $_.Content -like "*$f*" })
}
Update-ScriptList
$ui.TxtScriptFilter.Add_TextChanged({ Update-ScriptList })
$ui.LstScripts.Add_SelectionChanged({
        $s = $ui.LstScripts.SelectedItem
        if (-not $s) { return }
        $ui.ScriptTitle.Text = $s.Title
        $ui.ScriptMeta.Text = "$($s.Category)  |  Phase: $($s.Phase)  |  $($s.Description)"
        $ui.ScriptCode.Text = (($s.Content -split "`r?`n") | Where-Object { $_ -notmatch '^#\s*(Title|Category|Phase|Description):' }) -join "`r`n"
    })
$ui.BtnScriptCopy.Add_Click({ Copy-Text $ui.ScriptCode.Text.Trim() 'Script' })
$ui.BtnScriptFolder.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$ScriptsPath`"" })
#endregion

#region ------------------------------------------------------------ Logs & exit codes
function Update-LogView
{
    $f = $ui.TxtLogFilter.Text.Trim()
    $errOnly = [bool]$ui.ChkErrorsOnly.IsChecked
    $ui.GridLog.ItemsSource = @($script:CurrentLog | Where-Object {
            (-not $errOnly -or $_.Severity -ne 'Info') -and (-not $f -or $_.Message -like "*$f*" -or $_.Component -like "*$f*")
        })
}
function Open-Log([string]$Folder)
{
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Logs (*.log;*.txt)|*.log;*.txt|All files (*.*)|*.*'
    if ($Folder -and (Test-Path -LiteralPath $Folder)) { $dlg.InitialDirectory = $Folder }
    if (-not $dlg.ShowDialog($window)) { return }
    Start-Work -Status "Reading $($dlg.SafeFileName)..." -Params @{ Path = $dlg.FileName } -Work {
        param($Path) Read-PKSCMTraceLog -Path $Path -Tail 20000
    } -OnDone {
        param($r, $err)
        if ($err) { Show-Error $err; return }
        $script:CurrentLog = @($r)
        Update-LogView
        $errors = @($script:CurrentLog | Where-Object { $_.Severity -like 'Error*' }).Count
        Set-Status "$($script:CurrentLog.Count) lines, $errors error line(s)."
    }
}
$ui.BtnLogOpen.Add_Click({ Open-Log "$env:SystemRoot\Logs\Software" })
$ui.BtnLogPsadt.Add_Click({ Open-Log "$env:SystemRoot\Logs\Software" })
$ui.BtnLogIme.Add_Click({ Open-Log "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs" })
$ui.TxtLogFilter.Add_TextChanged({ Update-LogView })
$ui.ChkErrorsOnly.Add_Click({ Update-LogView })
$ui.BtnExplain.Add_Click({
        $code = 0
        if (-not [int64]::TryParse($ui.TxtExitCode.Text.Trim(), [ref]$code))
        {
            try { $code = [int64][System.Convert]::ToInt32($ui.TxtExitCode.Text.Trim(), 16) } catch { $ui.TxtExitMeaning.Text = 'Enter a number (e.g. 1603) or hexadecimal (e.g. 0x80070005).'; return }
        }
        $info = Get-PKSExitCodeInfo -ExitCode $code
        $ui.TxtExitMeaning.Text = "$(if ($info.IsSuccess) { 'SUCCESS - ' })$($info.Meaning)"
    })
$ui.TxtExitCode.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $ui.BtnExplain.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Button]::ClickEvent))) } })
$ui.BtnMarkers.Add_Click({
        $rows = foreach ($hive in 'HKLM', 'HKCU')
        {
            $root = "$($hive):\SOFTWARE\PSADT-Deployments"
            if (-not (Test-Path $root)) { continue }
            foreach ($k in Get-ChildItem $root)
            {
                $p = Get-ItemProperty $k.PSPath
                [pscustomobject]@{
                    Line = $hive; Time = $p.Date; Component = $p.DeploymentType
                    Severity = switch ($p.Result) { 'Success' { 'Info' } 'Failed' { 'Error' } default { 'Warning' } }
                    Message = "$($p.AppVendor) $($p.AppName) $($p.AppVersion) - $($p.Result) (exit code $($p.ExitCode))"
                }
            }
        }
        $script:CurrentLog = @($rows | Sort-Object Time -Descending)
        Update-LogView
        Set-Status "$($script:CurrentLog.Count) deployment result(s) recorded on this PC."
    })
#endregion

#region ------------------------------------------------------------ New package
function Update-PackagePage
{
    $wizard = Join-Path $TemplateRoot 'New-ADTPackage-GUI.ps1'
    $ui.TxtTemplatePath.Text = if (Test-Path -LiteralPath $wizard) { "Template: $TemplateRoot  (PSADT $PsadtVersion)" } else { "Package wizard not found in $TemplateRoot - set the template folder in Settings." }
    $ui.BtnOpenWizard.IsEnabled = Test-Path -LiteralPath $wizard
}
Update-PackagePage
$ui.BtnOpenWizard.Add_Click({
        $exe = (Get-Process -Id $PID).Path
        Start-Process -FilePath $exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Minimized -File `"$(Join-Path $TemplateRoot 'New-ADTPackage-GUI.ps1')`""
        Set-Status 'Package wizard opened.'
    })
$ui.BtnOpenPackages.Add_Click({ $p = Join-Path $TemplateRoot 'Packages'; if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p | Out-Null }; Start-Process explorer.exe -ArgumentList "`"$p`"" })
$ui.BtnOpenTemplate.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$TemplateRoot`"" })
#endregion

#region ------------------------------------------------------------ Reverse engineer
$script:ReReport = $null
$script:ReSession = $null
function Start-Reverse([string]$Path)
{
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { Show-Error 'Pick the setup file first.'; return }
    Show-Page Reverse
    $ui.TxtReFile.Text = $Path
    Start-Work -Status "Inspecting $([System.IO.Path]::GetFileName($Path))..." -Params @{ Path = $Path } -Work { param($Path) Get-PKSReverseReport -Path $Path } -OnDone {
        param($r, $err)
        if ($err) { Show-Error "Inspection failed: $err"; return }
        $rep = @($r)[0]
        $script:ReReport = $rep
        $i = $rep.Info
        $ui.ReSummary.Text = "$($rep.Summary)`n$($i.ProductName) $($i.ProductVersion)  |  $($i.CompanyName)  |  $($i.SizeMB) MB"
        $ui.GridRePayload.ItemsSource = @($rep.Payloads)
        $ui.GridReHints.ItemsSource = @($rep.SwitchHints)
        $ui.GridReExtract.ItemsSource = @($rep.Extraction)
        $ui.TxtReProbe.Text = ($rep.ProbeSwitches -join "`r`n")
        $id = $rep.Identity
        $ui.ReIdentity.Text = @(
            "Description: $($id.FileDescription)   Original name: $($id.OriginalFilename)   Version: $($id.FileVersion)"
            "Signed: $($id.SignatureStatus) $(if ($id.Signer) { "by $($id.Signer)" })   Admin rights: $(if ($id.ExecutionLevel) { $id.ExecutionLevel } else { 'not declared' })"
            "SHA256: $($id.SHA256)"
        ) -join "`n"
        $ui.BtnReRecord.IsEnabled = [bool]$rep.Record
        $ui.BtnReRecord.ToolTip = if ($rep.Record) { "Records $($rep.Record.AnswerFile) while you click through, then replays it silently" } else { 'Answer files exist for InstallShield, Inno Setup and InstallAnywhere setups' }
        if ($i.Type -eq 'MSI') { $ui.TxtReMsi.Text = $i.FullName; Start-MsiInspect }
        $ui.ReExtractResult.Text = ''
        Set-Status "Inspected: $(@($rep.Payloads).Count) payload type(s), $(@($rep.SwitchHints).Count) switch hint(s)."
    }
}
$ui.BtnReBrowse.Add_Click({
        $dlg = New-Object Microsoft.Win32.OpenFileDialog
        $dlg.Filter = 'Installers (*.exe;*.msi)|*.exe;*.msi|All files (*.*)|*.*'
        if ($dlg.ShowDialog($window)) { Start-Reverse -Path $dlg.FileName }
    })
$ui.BtnReAnalyze.Add_Click({ Start-Reverse -Path $ui.TxtReFile.Text.Trim('" ') })
$ui.ReDrop.Add_PreviewDrop({ param($s, $e) $f = $e.Data.GetData([System.Windows.DataFormats]::FileDrop); if ($f) { $e.Handled = $true; Start-Reverse -Path @($f)[0] } })
$ui.ReDrop.Add_PreviewDragOver({ param($s, $e) $e.Effects = 'Copy'; $e.Handled = $true })
$ui.BtnAnReverse.Add_Click({ if ($script:LastInstaller) { Start-Reverse -Path $script:LastInstaller.FullName } else { Show-Page Reverse } })
$ui.BtnReCopyCmd.Add_Click({ $sel = $ui.GridReExtract.SelectedItem; if ($sel) { Copy-Text $sel.Command 'Command' } else { Show-Error 'Select a method in the list.' } })
function Show-HostExtraction($x, [string]$What)
{
    $ui.ReExtractResult.Text = "$What`n$($x.Count) file(s) in $($x.Folder)`n" + $(if ($x.Interesting) { "Interesting:`n  " + ($x.Interesting -join "`n  ") } else { 'No MSI / EXE / CAB inside.' })
    Start-Process explorer.exe -ArgumentList "`"$($x.Folder)`""
    if ($x.Msi) { $ui.TxtReMsi.Text = $x.Msi; Start-MsiInspect }
}
$ui.BtnReExtract.Add_Click({
        $path = $ui.TxtReFile.Text.Trim('" ')
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Show-Error 'Pick the setup file first.'; return }
        $type = if ($script:ReReport -and $script:ReReport.Info.FullName -eq $path) { $script:ReReport.Info.Type } else { $null }
        $dest = Join-Path ([System.Environment]::GetFolderPath('UserProfile')) ("Downloads\PackagerStudio\Extract\{0}" -f [System.IO.Path]::GetFileNameWithoutExtension($path))
        Start-Work -Status 'Extracting with the tool for this technology (read-only on this PC)...' -Params @{ Path = $path; Type = $type; Dest = $dest } -Work {
            param($Path, $Type, $Dest)
            $plan = Get-PKSExtractPlan -Path $Path -Type $Type
            $res = if ($plan.Host) { Invoke-PKSHostExtraction -Plan $plan -Path $Path -Destination $Dest } else { [pscustomobject]@{ Ok = $false; Log = @() } }
            [pscustomobject]@{ Plan = $plan; Result = $res }
        } -OnDone {
            param($r, $err)
            if ($err) { Show-Error "Extraction failed: $err"; return }
            $o = @($r)[0]; $plan = $o.Plan; $x = $o.Result
            $head = (@("Technology: $($plan.Type)") + @($plan.Notes) + @($x.Log)) -join "`n"
            if ($x.Ok) { Show-HostExtraction $x "$head`nExtracted with $($x.Tool)."; Set-Status "Extracted with $($x.Tool)."; return }
            $ui.ReExtractResult.Text = $head
            if (-not $plan.Sandbox) { Set-Status 'No extraction method worked - try "Watch a manual install" to catch what the setup unpacks.'; return }
            $steps = ($plan.Sandbox | ForEach-Object { "  $($plan.FileName) $($_.Arguments)`n    $($_.Description)" }) -join "`n"
            $answer = [System.Windows.MessageBox]::Show($window, "This technology extracts itself: the setup must run with these switches.`n`n$steps`n`nRun them in Windows Sandbox now? (the setup never runs on your PC)", 'Extract in Windows Sandbox', 'YesNo', 'Question')
            if ($answer -ne 'Yes') { return }
            Start-ReSandbox -Mode Extract -Switches @($plan.Sandbox | ForEach-Object Arguments)
        }
    })
$ui.BtnRe7z.Add_Click({
        $path = $ui.TxtReFile.Text.Trim('" ')
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Show-Error 'Pick the setup file first.'; return }
        $sevenZip = @("$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $sevenZip) { Show-Error '7-Zip is not installed on this PC (C:\Program Files\7-Zip\7z.exe). Install it, or use another method from the list.'; return }
        $dest = Join-Path ([System.Environment]::GetFolderPath('UserProfile')) ("Downloads\PackagerStudio\Extract\{0}" -f [System.IO.Path]::GetFileNameWithoutExtension($path))
        Start-Work -Status '7-Zip is extracting (read-only, nothing is executed)...' -Params @{ SevenZip = $sevenZip; Path = $path; Dest = $dest } -Work {
            param($SevenZip, $Path, $Dest)
            New-Item -ItemType Directory -Path $Dest -Force | Out-Null
            $out = & $SevenZip x $Path "-o$Dest" -y 2>&1 | Out-String
            $files = @(Get-ChildItem -LiteralPath $Dest -Recurse -File -ErrorAction SilentlyContinue)
            [pscustomobject]@{
                Ok = ($LASTEXITCODE -le 1 -and $files.Count -gt 0); Dest = $Dest; Count = $files.Count; Output = $out
                Msi = ($files | Where-Object Extension -EQ '.msi' | Sort-Object Length -Descending | Select-Object -First 1 | ForEach-Object FullName)
                Interesting = @($files | Where-Object { $_.Extension -in '.msi', '.mst', '.msp', '.cab', '.iss', '.exe' } | Sort-Object Length -Descending | Select-Object -First 12 | ForEach-Object { "$($_.FullName.Substring($Dest.Length + 1))  ($([math]::Round($_.Length / 1MB, 1)) MB)" })
            }
        } -OnDone {
            param($r, $err)
            if ($err) { Show-Error "Extraction failed: $err"; return }
            $x = @($r)[0]
            if (-not $x.Ok) { $ui.ReExtractResult.Text = '7-Zip could not open this file - try another method or the Sandbox capture.'; Set-Status '7-Zip: not an archive it understands.'; return }
            $ui.ReExtractResult.Text = "$($x.Count) file(s) extracted to $($x.Dest)`n" + $(if ($x.Interesting) { "Interesting:`n  " + ($x.Interesting -join "`n  ") } else { 'No MSI/EXE/CAB inside.' })
            Start-Process explorer.exe -ArgumentList "`"$($x.Dest)`""
            if ($x.Msi) { $ui.TxtReMsi.Text = $x.Msi; Start-MsiInspect }
            Set-Status 'Extracted. If there is an MSI inside, analyze it (Analyze installer) and package it directly.'
        }
    })

$script:ReTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ReTimer.Interval = [TimeSpan]::FromSeconds(3)
$script:ReTimer.Add_Tick({
        $t = $script:ReSession
        if (-not $t) { $script:ReTimer.Stop(); return }
        try { if (Test-Path -LiteralPath $t.ProgressFile) { $ui.ReStatus.Text = "Windows Sandbox: $((Get-Content -LiteralPath $t.ProgressFile -Raw).Trim())" } } catch { $null = $_ }
        if (-not (Test-Path -LiteralPath $t.ResultFile)) { return }
        try { $cap = Get-Content -LiteralPath $t.ResultFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return }
        $script:ReTimer.Stop()
        $res = ConvertFrom-PKSCapture -Capture $cap
        $ui.GridReFindings.ItemsSource = @($res.Findings)
        $ui.ReCode.Text = $res.Code
        $ui.BtnReOpenPayload.IsEnabled = $true
        $msiFile = Get-ChildItem -LiteralPath $t.PayloadFolder -Filter *.msi -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1
        if (-not $msiFile -and $t.ExtractFolder) { $msiFile = Get-ChildItem -LiteralPath $t.ExtractFolder -Filter *.msi -Recurse -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1 }
        if ($msiFile) { $ui.TxtReMsi.Text = $msiFile.FullName; Start-MsiInspect }
        if ($t.Mode -eq 'Extract' -and (Test-Path -LiteralPath $t.ExtractFolder)) { Start-Process explorer.exe -ArgumentList "`"$($t.ExtractFolder)`"" }
        $ui.ReStatus.Text = if ($t.Mode -eq 'Extract') { if ($res.Extracted) { "Extracted in the sandbox with '$($res.Extracted.Switches)' - folder opened." } else { 'The setup did not extract anything - see the attempts below.' } } elseif ($t.Mode -eq 'Help') { "Help screens captured: $(@($cap.Help).Count) - read them below." } elseif ($t.Mode -eq 'Record' -and $res.AnswerFile) { "Answer file recorded: $($res.AnswerFile.Name) - the replay line is below." } elseif ($res.Winner) { "Found it: '$($res.Winner.Switches)' installs silently." } elseif ($res.Installed) { "Captured: $($res.Installed.DisplayName) $($res.Installed.DisplayVersion) installed - see the command lines and captured files." } else { 'Nothing was installed - see the attempts below.' }
        if ($res.UninstallWinner) { $ui.ReStatus.Text += "  Silent uninstall verified: $($res.UninstallWinner.Command)" }
        Set-Status "Sandbox $($t.Mode.ToLower()) finished. You can close the sandbox window."
    })
function Start-ReSandbox([string]$Mode, [string[]]$Switches)
{
    $path = $ui.TxtReFile.Text.Trim('" ')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Show-Error 'Pick the setup file first.'; return }
    if (-not (Test-PKSSandboxAvailable)) { Show-Error "Windows Sandbox is not enabled on this PC.`n`nIn an elevated PowerShell run:`nEnable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All`n`nthen restart (Windows 11 Pro/Enterprise, virtualization on)."; return }
    if (Get-Process -Name WindowsSandbox, WindowsSandboxClient, WindowsSandboxRemoteSession -ErrorAction SilentlyContinue) { Show-Error 'A Windows Sandbox is already running - close it first.'; return }
    $switches = if ($Switches) { $Switches } else { @($ui.TxtReProbe.Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if ($Mode -eq 'Probe' -and -not $switches) { Show-Error 'Type at least one switch to try (one per line).'; return }
    $timeout = 120; [void][int]::TryParse($ui.TxtReTimeout.Text, [ref]$timeout)
    $extra = @{}
    if ($Mode -eq 'Help') { $switches = @('/?', '/help', '-h', '--help', '-?', '/h') }
    if ($Mode -eq 'Record')
    {
        if (-not $script:ReReport -or -not $script:ReReport.Record) { Show-Error 'Inspect the file first - answer files exist for InstallShield, Inno Setup and InstallAnywhere.'; return }
        $extra = @{ Arguments = $script:ReReport.Record.Arguments; Replay = $script:ReReport.Record.Replay; RecordType = $script:ReReport.Info.Type; RecordUninstall = ([bool]$ui.ChkReRecUninstall.IsChecked -and $script:ReReport.Info.Type -eq 'InstallShield') }
    }
    $script:ReSession = New-PKSCaptureSession -InstallerPath $path -Mode $Mode -Switches $switches -TimeoutSeconds ([System.Math]::Max($timeout, 20)) -NoNetwork:([bool]$ui.ChkReNoNet.IsChecked) -ProbeUninstall:([bool]$ui.ChkReUninstall.IsChecked -and $Mode -ne 'Record') @extra
    $ui.GridReFindings.ItemsSource = $null; $ui.ReCode.Text = ''; $ui.BtnReOpenPayload.IsEnabled = $false
    $ui.ReStatus.Text = if ($Mode -eq 'Capture') { 'Starting Windows Sandbox - when the setup opens there, click through it normally.' } elseif ($Mode -eq 'Record') { 'Starting Windows Sandbox - click through the setup choosing the options you want; your answers are recorded.' + $(if ($extra.RecordUninstall) { ' Then the uninstall starts: click through it too (uninstall.iss).' } else { '' }) } elseif ($Mode -eq 'Help') { 'Starting Windows Sandbox - reading the help screens (/? /help -h --help).' } elseif ($Mode -eq 'Extract') { 'Starting Windows Sandbox - the setup extracts itself into the Extract folder.' } else { "Starting Windows Sandbox - trying $($switches.Count) switch combination(s), up to $timeout s each." }
    Start-Process -FilePath $script:ReSession.WsbPath
    $script:ReTimer.Start()
}
$ui.BtnReCapture.Add_Click({ Start-ReSandbox -Mode Capture })
$ui.BtnReProbe.Add_Click({ Start-ReSandbox -Mode Probe })
$ui.BtnReHelp.Add_Click({ Start-ReSandbox -Mode Help })
$ui.BtnReRecord.Add_Click({ Start-ReSandbox -Mode Record })

# MSI inspector & transform
$script:MsiReport = $null
function Start-MsiInspect
{
    $msi = $ui.TxtReMsi.Text.Trim('" ')
    if (-not (Test-Path -LiteralPath $msi -PathType Leaf)) { Show-Error 'Pick an .msi file.'; return }
    Start-Work -Status "Reading the MSI tables of $([System.IO.Path]::GetFileName($msi))..." -Params @{ Path = $msi } -Work { param($Path) Get-PKSMsiDetails -Path $Path } -OnDone {
        param($r, $err)
        if ($err) { Show-Error "Could not read the MSI: $err"; return }
        $m = @($r)[0]
        $script:MsiReport = $m
        $ui.MsiSummary.Text = (@(
                "$($m.ProductName) $($m.ProductVersion)  |  $($m.Manufacturer)  |  $($m.Platform)  |  ProductCode $($m.ProductCode)  |  UpgradeCode $($m.UpgradeCode)"
                "$($m.FileCount) files, $($m.RegistryCount) registry values, $(@($m.Services).Count) service(s), $(@($m.Shortcuts).Count) shortcut(s), $(@($m.CustomActions).Count) custom action(s)$(if ($m.AddLocalHint) { "  |  Default features: $($m.AddLocalHint)" })"
            ) + @($m.Warnings | ForEach-Object { "! $_" })) -join "`n"
        $ui.GridMsiCa.ItemsSource = @($m.CustomActions)
        $ui.GridMsiFeatures.ItemsSource = @($m.Features)
        $ui.GridMsiProps.ItemsSource = @($m.PublicProperties)
        $lines = @('# Edit the values, delete what you do not need. Applied with TRANSFORMS=<file>.mst')
        if ($m.AllUsers -ne '1') { $lines += 'ALLUSERS=1' }
        $lines += @($m.InterestingProperties | ForEach-Object { "$($_.Property)=$($_.Value)" })
        $ui.TxtMstProps.Text = $lines -join "`r`n"
        $ui.MstResult.Text = ''
        Set-Status "MSI read: $(@($m.CustomActions | Where-Object Risk -EQ 'High').Count) high-risk custom action(s), $(@($m.Warnings).Count) warning(s)."
    }
}
$ui.BtnReMsiBrowse.Add_Click({
        $dlg = New-Object Microsoft.Win32.OpenFileDialog
        $dlg.Filter = 'Windows Installer (*.msi)|*.msi'
        if ($dlg.ShowDialog($window)) { $ui.TxtReMsi.Text = $dlg.FileName; Start-MsiInspect }
    })
$ui.BtnReMsiInspect.Add_Click({ Start-MsiInspect })
$ui.BtnMstCreate.Add_Click({
        $msi = $ui.TxtReMsi.Text.Trim('" ')
        if (-not (Test-Path -LiteralPath $msi -PathType Leaf)) { Show-Error 'Pick and inspect an .msi file first.'; return }
        try { $props = ConvertFrom-PKSPropertyLines -Text $ui.TxtMstProps.Text } catch { Show-Error $_.Exception.Message; return }
        if ($props.Count -eq 0) { Show-Error 'Add at least one PROPERTY=Value line.'; return }
        $dlg = New-Object Microsoft.Win32.SaveFileDialog
        $dlg.Filter = 'Transform (*.mst)|*.mst'
        $dlg.InitialDirectory = Split-Path $msi -Parent
        $dlg.FileName = [System.IO.Path]::GetFileNameWithoutExtension($msi) + '.mst'
        if (-not $dlg.ShowDialog($window)) { return }
        try
        {
            $mst = New-PKSMsiTransform -MsiPath $msi -Properties $props -OutputPath $dlg.FileName
            $ui.MstResult.Text = "Created: $mst`nPSADT: Start-ADTMsiProcess -Action Install -FilePath '$([System.IO.Path]::GetFileName($msi))' -Transforms '$([System.IO.Path]::GetFileName($mst))'`n(put both files in Files - the package wizard also lists .mst files)"
            Set-Status "Transform created with $($props.Count) propert$(if ($props.Count -eq 1) { 'y' } else { 'ies' })."
        }
        catch { Show-Error "Could not create the transform: $($_.Exception.Message)" }
    })
$ui.BtnMsiCopyCode.Add_Click({
        $msi = $ui.TxtReMsi.Text.Trim('" ')
        if (-not $msi) { return }
        try { $props = ConvertFrom-PKSPropertyLines -Text $ui.TxtMstProps.Text } catch { Show-Error $_.Exception.Message; return }
        $argText = ($props.GetEnumerator() | ForEach-Object { if ($_.Value -match '\s') { "$($_.Key)=`"$($_.Value)`"" } else { "$($_.Key)=$($_.Value)" } }) -join ' '
        Copy-Text ("Start-ADTMsiProcess -Action Install -FilePath '$([System.IO.Path]::GetFileName($msi))'" + $(if ($argText) { " -AdditionalArgumentList '$argText'" } else { '' })) 'PSADT line'
    })
$ui.BtnReCopyCode.Add_Click({ Copy-Text $ui.ReCode.Text 'PSADT code' })
$ui.BtnReOpenPayload.Add_Click({ if ($script:ReSession) { Start-Process explorer.exe -ArgumentList "`"$($script:ReSession.PayloadFolder)`"" } })
#endregion

#region ------------------------------------------------------------ Check & test
function Get-PackagesRoot { Join-Path $TemplateRoot 'Packages' }
function Update-QaPackageList([string]$Select)
{
    $items = @(Get-PKSPackageInventory -Root (Get-PackagesRoot) -ErrorAction SilentlyContinue)
    if ($Select -and -not ($items | Where-Object Path -EQ $Select)) { $items = @(Get-PKSPackageInfo -Path $Select) + $items }
    $ui.CmbQaPackage.ItemsSource = $items
    $pick = if ($Select) { $items | Where-Object Path -EQ $Select | Select-Object -First 1 } else { $items | Sort-Object Created -Descending | Select-Object -First 1 }
    if ($pick) { $ui.CmbQaPackage.SelectedItem = $pick }
}
function Get-QaPackagePath
{
    $p = $ui.CmbQaPackage.SelectedItem
    if (-not $p) { Show-Error 'Pick a package first (or Browse to a package folder).'; return $null }
    return $p.Path
}
function Start-QaChecks
{
    $path = Get-QaPackagePath; if (-not $path) { return }
    Start-Work -Status "Checking $(Split-Path $path -Leaf)..." -Params @{ Path = $path } -Work { param($Path) Test-PKSPackage -Path $Path } -OnDone {
        param($r, $err)
        if ($err) { Show-Error "Checks failed to run: $err"; return }
        $rows = @($r)
        $script:LastQa = $rows
        $ui.GridQa.ItemsSource = $rows
        $f = @($rows | Where-Object Status -EQ 'Fail').Count; $w = @($rows | Where-Object Status -EQ 'Warning').Count
        $ui.QaSummary.Text = if ($f) { "NOT READY - $f blocking issue(s), $w warning(s)." } elseif ($w) { "Ready with $w warning(s) to review." } else { 'All checks passed.' }
        $ui.QaSummary.Foreground = if ($f) { '#C42B1C' } elseif ($w) { '#9D5D00' } else { '#0F7B0F' }
        Set-Status "Quality check done: $f fail, $w warning."
    }
}
$script:LastQa = $null
$script:Sandbox = $null
$ui.BtnQaRefresh.Add_Click({ Update-QaPackageList })
$ui.BtnQaBrowse.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Package folder (the one that contains Source and Intune)'
        $dlg.SelectedPath = Get-PackagesRoot
        if ($dlg.ShowDialog() -ne 'OK') { return }
        if (-not (Test-Path -LiteralPath (Join-Path $dlg.SelectedPath 'Source\Invoke-AppDeployToolkit.ps1'))) { Show-Error 'This folder has no Source\Invoke-AppDeployToolkit.ps1 - pick the package folder.'; return }
        Update-QaPackageList -Select $dlg.SelectedPath
    })
$ui.CmbQaPackage.Add_SelectionChanged({ $ui.GridQa.ItemsSource = $null; $ui.QaSummary.Text = 'Click Run checks.'; $ui.QaSummary.ClearValue([System.Windows.Controls.TextBlock]::ForegroundProperty) })
$ui.BtnQaRun.Add_Click({ Start-QaChecks })
$ui.BtnQaOpen.Add_Click({ $p = Get-QaPackagePath; if ($p) { Start-Process explorer.exe -ArgumentList "`"$p`"" } })
$ui.BtnQaReview.Add_Click({
        $path = Get-QaPackagePath; if (-not $path) { return }
        try
        {
            $sheet = New-PKSReviewSheet -Path $path -Results (Test-PKSPackage -Path $path)
            Start-Process $sheet
            Set-Status "Review sheet created: $sheet (open it in the browser and Print > Save as PDF to send it)."
        }
        catch { Show-Error "Could not create the review sheet: $($_.Exception.Message)" }
    })

# Sandbox: launch, then poll progress.txt / result.json every 3 seconds.
$script:SbTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:SbTimer.Interval = [TimeSpan]::FromSeconds(3)
$script:SbTimer.Add_Tick({
        $t = $script:Sandbox
        if (-not $t) { $script:SbTimer.Stop(); return }
        try { if (Test-Path -LiteralPath $t.ProgressFile) { $ui.TxtSandbox.Text = "Running in Windows Sandbox: $((Get-Content -LiteralPath $t.ProgressFile -Raw).Trim())..." } } catch { $null = $_ }
        $r = $null
        try { $r = Read-PKSSandboxResult -ResultFile $t.ResultFile -PackagePath $t.PackagePath } catch { return }   # file still being written
        if (-not $r) { return }
        $script:SbTimer.Stop()
        $ui.GridSandbox.ItemsSource = @($r.Steps | ForEach-Object { [pscustomobject]@{ Step = $_.Step; Result = $(if ($_.Ok) { 'OK' } else { 'FAILED' }); Seconds = $_.Seconds; Detail = $_.Detail } })
        $ui.TxtSandbox.Text = if ($r.Overall -eq 'Pass') { "PASSED - install, detection and uninstall all work ($($r.Finished))." } else { "FAILED - see the steps below and the logs ($($r.Finished))." }
        $ui.TxtSandbox.Foreground = if ($r.Overall -eq 'Pass') { '#0F7B0F' } else { '#C42B1C' }
        $ui.BtnSbLogs.IsEnabled = $true
        Set-Status "Sandbox test $($r.Overall). Result saved in the package (Intune\SandboxTest.json) for the checks and the review sheet."
        if ($ui.GridQa.ItemsSource) { Start-QaChecks }
    })
$ui.BtnQaSandbox.Add_Click({
        $path = Get-QaPackagePath; if (-not $path) { return }
        if (-not (Test-PKSSandboxAvailable))
        {
            Show-Error "Windows Sandbox is not enabled on this PC.`n`nIn an elevated PowerShell run:`nEnable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All`n`nthen restart. It needs Windows 11 Pro/Enterprise and virtualization enabled in the BIOS."
            return
        }
        if (Get-Process -Name WindowsSandbox, WindowsSandboxClient, WindowsSandboxRemoteSession -ErrorAction SilentlyContinue)
        {
            Show-Error 'A Windows Sandbox is already running - close it first (only one can run at a time).'
            return
        }
        $script:Sandbox = New-PKSSandboxTest -PackagePath $path -CloseWhenDone:([bool]$ui.ChkSbClose.IsChecked) -NoNetwork:([bool]$ui.ChkSbNoNet.IsChecked)
        Remove-Item -LiteralPath (Join-Path $path 'Intune\SandboxTest.json') -Force -ErrorAction SilentlyContinue
        $ui.GridSandbox.ItemsSource = $null
        $ui.BtnSbLogs.IsEnabled = $false
        $ui.TxtSandbox.ClearValue([System.Windows.Controls.TextBlock]::ForegroundProperty)
        $ui.TxtSandbox.Text = 'Starting Windows Sandbox (first start can take a minute)...'
        Start-Process -FilePath $script:Sandbox.WsbPath
        $script:SbTimer.Start()
        Set-Status 'Windows Sandbox started - the test runs by itself, results appear here.'
    })
$ui.BtnSbLogs.Add_Click({ if ($script:Sandbox) { Start-Process explorer.exe -ArgumentList "`"$($script:Sandbox.LogFolder)`"" } })
#endregion

#region ------------------------------------------------------------ Updates
function Start-UpdateCheck
{
    Start-Work -Status 'Checking the latest versions in WinGet...' -Params @{ Root = (Get-PackagesRoot) } -Work {
        param($Root)
        Get-PKSUpdateStatus -Inventory @(Get-PKSPackageInventory -Root $Root)
    } -OnDone {
        param($r, $err)
        if ($err) { Show-Error "Update check failed: $err"; return }
        $rows = @($r | Sort-Object @{ Expression = { @{ 'Update available' = 0; 'Lookup failed' = 1; 'No WinGet Id' = 2; 'Up to date' = 3 }[$_.Status] } }, AppName)
        $ui.GridUpd.ItemsSource = $rows
        $n = @($rows | Where-Object Status -EQ 'Update available').Count
        $ui.UpdSummary.Text = "$($rows.Count) packaged app(s) - $n update(s) available, $(@($rows | Where-Object Status -EQ 'No WinGet Id').Count) not linked to WinGet."
        Set-Status "Update check done: $n update(s) available."
    }
}
$ui.BtnUpdRefresh.Add_Click({ Start-UpdateCheck })
$ui.GridUpd.Add_SelectionChanged({ $s = $ui.GridUpd.SelectedItem; if ($s) { $ui.TxtUpdId.Text = $s.WinGetId } })
$ui.BtnUpdLink.Add_Click({
        $s = $ui.GridUpd.SelectedItem
        $id = $ui.TxtUpdId.Text.Trim()
        if (-not $s -or -not $id) { Show-Error 'Select a package and type its WinGet Id (find it in App catalogue).'; return }
        Set-PKSPackageWinGetId -Path $s.Path -WinGetId $id
        Start-UpdateCheck
    })
$ui.BtnUpdPackage.Add_Click({
        $s = $ui.GridUpd.SelectedItem
        if (-not $s) { Show-Error 'Select an app in the list.'; return }
        if (-not $s.WinGetId) { Show-Error 'Link this package to its WinGet Id first.'; return }
        $version = if ($s.Latest) { $s.Latest } else { $null }
        Start-Work -Status "Reading $($s.WinGetId) $version from the catalogue..." -Params @{ Id = $s.WinGetId; Version = $version } -Work {
            param($Id, $Version)
            Get-PKSWingetManifest -Id $Id -Version $Version
        } -OnDone {
            param($r, $err)
            if ($err) { Show-Error "Could not read the catalogue entry: $err"; return }
            $sel = $ui.GridUpd.SelectedItem
            $m = @($r)[0]
            $arch = ([string]$sel.Architecture).ToLower()
            $script:LastManifest = $m
            $script:LastAdvice = Get-PKSPackagingAdvice -Manifest $m -Architecture $arch
            if (-not $script:LastAdvice.Installer) { Show-Error "No $arch installer for $($m.Name) $($m.Version) in the catalogue."; return }
            $script:WizardOverrides = @{ Architecture = $sel.Architecture; Language = $sel.Language; Context = $sel.Context }
            Start-InstallerDownload -ThenPackage
        }
    })
#endregion

#region ------------------------------------------------------------ Settings
foreach ($p in 'None', 'AzureOpenAI', 'Anthropic', 'OpenAICompatible') { [void]$ui.CmbAiProvider.Items.Add($p) }
foreach ($a in 'x64', 'x86', 'arm64') { [void]$ui.CmbSetArch.Items.Add($a) }
function Show-Settings
{
    $ui.CmbAiProvider.SelectedItem = if ($Settings.AiProvider) { $Settings.AiProvider } else { 'None' }
    $ui.TxtAiEndpoint.Text = $Settings.AiEndpoint
    $ui.TxtAiModel.Text = $Settings.AiModel
    $ui.TxtSetTemplate.Text = $Settings.TemplatePath
    $ui.CmbSetArch.SelectedItem = if ($Settings.Architecture) { $Settings.Architecture } else { 'x64' }
}
Show-Settings
$ui.BtnSaveSettings.Add_Click({
        $Settings.AiProvider = [string]$ui.CmbAiProvider.SelectedItem
        $Settings.AiEndpoint = $ui.TxtAiEndpoint.Text.Trim()
        $Settings.AiModel = $ui.TxtAiModel.Text.Trim()
        $Settings.TemplatePath = $ui.TxtSetTemplate.Text.Trim()
        $Settings.Architecture = [string]$ui.CmbSetArch.SelectedItem
        Save-PKSSettings -Settings $Settings -ApiKey $ui.PwdAiKey.SecurePassword
        $ui.PwdAiKey.Clear()
        $script:TemplateRoot = Get-TemplateRoot
        Update-AiStatus; Update-PackagePage
        Set-Status 'Settings saved.'
    })
$ui.BtnTestAi.Add_Click({ Show-Page Ai; $ui.TxtAiQuestion.Text = 'Reply with one sentence: which PSADT v4 function installs an MSI?'; Start-Ask $ui.TxtAiQuestion.Text })
#endregion

$window.Dispatcher.Add_UnhandledException({ param($s, $e) $e.Handled = $true; Show-Error $e.Exception.Message })
# Always open in front, never minimized or behind other windows.
$window.Add_Loaded({
        $window.WindowState = 'Normal'
        $window.Activate() | Out-Null
        $window.Topmost = $true
        $window.Topmost = $false
        $window.Focus() | Out-Null
    })
Show-Page Home
if ($SmokeTest)
{
    if ($window.Resources['Accent'] -isnot [System.Windows.Media.Brush]) { throw "Accent resource is a $($window.Resources['Accent'].GetType().FullName), not a Brush." }
    $window.ShowActivated = $false
    $window.Show()
    $window.Dispatcher.Invoke([System.Action] { }, [System.Windows.Threading.DispatcherPriority]::ApplicationIdle)
    $window.Close()
    Write-Output 'SMOKE OK'
    exit 0
}
[void]$window.ShowDialog()

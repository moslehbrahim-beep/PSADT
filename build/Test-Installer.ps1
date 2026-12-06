<#
.SYNOPSIS
    CI test of the setup EXE: silent install (per user), files and shortcuts, Packager Studio starts, silent uninstall.
#>
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$Setup)

$ErrorActionPreference = 'Stop'
$script:failures = 0
function Assert-True([bool]$Condition, [string]$Message)
{
    if ($Condition) { Write-Host "  [PASS] $Message" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Message" -ForegroundColor Red; Write-Host "::error title=Setup EXE::$Message"; $script:failures++ }
}

$app = Join-Path $env:LOCALAPPDATA 'Programs\PackagerStudio'
$group = Join-Path ([Environment]::GetFolderPath('Programs')) 'Packager Studio'
$log = Join-Path $env:RUNNER_TEMP 'setup.log'

Write-Host "== Install $Setup"
$p = Start-Process -FilePath $Setup -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG=`"$log`"" -Wait -PassThru
Assert-True ($p.ExitCode -eq 0) "Setup exit code 0 (got $($p.ExitCode))"
foreach ($f in 'Invoke-AppDeployToolkit.exe', 'Invoke-AppDeployToolkit.ps1', 'PSAppDeployToolkit\PSAppDeployToolkit.psm1', 'Config\config.psd1', 'Assets\AppIcon.png',
    'New-ADTPackage-GUI.ps1', 'PackagerStudio\PackagerStudio.ps1', 'PackagerStudio\PackagerStudio.Core.psm1', 'PackagerStudio\UI\MainWindow.xaml', 'PackagerStudio.ico', 'unins000.exe')
{
    Assert-True (Test-Path -LiteralPath (Join-Path $app $f)) "Installed: $f"
}
foreach ($f in 'tests', 'build', '.github', 'Create-Shortcut.ps1') { Assert-True (-not (Test-Path -LiteralPath (Join-Path $app $f))) "Not installed: $f" }
Assert-True (Test-Path -LiteralPath (Join-Path $app 'Packages')) 'Packages folder created'
foreach ($f in 'PSAppDeployToolkit\PSAppDeployToolkit.psm1', 'Invoke-AppDeployToolkit.exe')
{
    Assert-True ((Get-AuthenticodeSignature -FilePath (Join-Path $app $f)).Status -eq 'Valid') "Official PSADT signature still valid after install: $f"
}

$shell = New-Object -ComObject WScript.Shell
foreach ($n in 'Packager Studio', 'Packaging Console')
{
    $lnkPath = Join-Path $group "$n.lnk"
    Assert-True (Test-Path -LiteralPath $lnkPath) "Start Menu shortcut: $n"
    if (Test-Path -LiteralPath $lnkPath)
    {
        $lnk = $shell.CreateShortcut($lnkPath)
        Assert-True ($lnk.TargetPath -match '\\WindowsPowerShell\\v1\.0\\powershell\.exe$') "$n starts Windows PowerShell ($($lnk.TargetPath))"
        Assert-True ($lnk.IconLocation -match 'PackagerStudio\.ico') "$n uses the app icon"
    }
}
Assert-True (-not (Test-Path -LiteralPath (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Packager Studio.lnk'))) 'No desktop shortcut'

Write-Host '== Start Packager Studio from the installed copy'
$out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File (Join-Path $app 'PackagerStudio\PackagerStudio.ps1') -SmokeTest 2>&1 | Out-String
Write-Host $out
Assert-True ($out -match 'SMOKE OK') 'Packager Studio window loads from the installed copy'

Write-Host '== Uninstall'
New-Item -ItemType File -Path (Join-Path $app 'Packages\keep-me.txt') -Force | Out-Null
Start-Process -FilePath (Join-Path $app 'unins000.exe') -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' -Wait
# The uninstaller re-launches itself from TEMP: wait until the files are gone.
for ($i = 0; $i -lt 60 -and (Test-Path -LiteralPath (Join-Path $app 'PackagerStudio\PackagerStudio.ps1')); $i++) { Start-Sleep -Seconds 2 }
Assert-True (-not (Test-Path -LiteralPath (Join-Path $app 'PackagerStudio\PackagerStudio.ps1'))) 'Program files removed'
Assert-True (-not (Test-Path -LiteralPath (Join-Path $group 'Packager Studio.lnk'))) 'Shortcuts removed'
Assert-True (Test-Path -LiteralPath (Join-Path $app 'Packages\keep-me.txt')) "The user's Packages folder is kept"

if ($script:failures) { Write-Host "$($script:failures) check(s) failed"; exit 1 }
Write-Host 'Setup EXE: all checks passed'
exit 0

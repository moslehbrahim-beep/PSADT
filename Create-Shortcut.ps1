<#
.SYNOPSIS
    Creates shortcuts to the PSADT Packaging Console (in this folder and in your Start Menu).

.DESCRIPTION
    Recommended instead of compiling the GUI with PS2EXE: PS2EXE binaries are reliably flagged by
    Microsoft Defender for Endpoint. The shortcut simply starts the signed Windows PowerShell with the script.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Create-Shortcut.ps1
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Create-Shortcut.ps1 -NoStartMenu
#>
[CmdletBinding()]
param([switch]$NoStartMenu)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$gui = Join-Path -Path $root -ChildPath 'New-ADTPackage-GUI.ps1'
if (-not (Test-Path -LiteralPath $gui)) { throw "New-ADTPackage-GUI.ps1 not found in $root" }

$company = 'Your Company'
try { $company = (Import-PowerShellDataFile -Path (Join-Path $root 'Config\config.psd1')).Toolkit.CompanyName } catch { }
$name = "$company Packaging Console"

# Files copied from a share or a zip are often blocked (Mark of the Web).
Get-ChildItem -LiteralPath $root -Filter '*.ps1' | Unblock-File

$ps = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Minimized -File `"$gui`""

$targets = @(Join-Path -Path $root -ChildPath "$name.lnk")
if (-not $NoStartMenu) { $targets += Join-Path -Path ([Environment]::GetFolderPath('Programs')) -ChildPath "$name.lnk" }

$shell = New-Object -ComObject WScript.Shell
foreach ($lnkPath in $targets)
{
    $lnk = $shell.CreateShortcut($lnkPath)
    $lnk.TargetPath = $ps
    $lnk.Arguments = $arguments
    $lnk.WorkingDirectory = $root
    $lnk.IconLocation = "$ps,0"
    $lnk.Description = "$name - build PSAppDeployToolkit packages"
    $lnk.Save()
    Write-Host "Shortcut created: $lnkPath"
}

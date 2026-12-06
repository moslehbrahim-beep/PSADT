<#
.SYNOPSIS
    Creates the Start Menu shortcuts for the packaging tools (Packager Studio and the package wizard).

.DESCRIPTION
    Recommended instead of compiling the GUIs with PS2EXE: PS2EXE binaries are reliably flagged by
    Microsoft Defender for Endpoint. The shortcuts simply start the signed Windows PowerShell with the scripts.
    Shortcuts go to the Start Menu only (company policy: no desktop shortcuts), plus a copy in this folder.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Create-Shortcut.ps1
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Create-Shortcut.ps1 -NoStartMenu
#>
[CmdletBinding()]
param([switch]$NoStartMenu)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

$company = 'Your Company'
try { $company = (Import-PowerShellDataFile -Path (Join-Path $root 'Config\config.psd1')).Toolkit.CompanyName } catch { Write-Verbose 'Company name not found in config.psd1 - using the default.' }

# Files copied from a share or a zip are often blocked (Mark of the Web).
Get-ChildItem -LiteralPath $root -Recurse -Include '*.ps1', '*.psm1', '*.psd1', '*.xaml' -File | Unblock-File

$ps = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
$tools = @(
    # Packager Studio shows its own error dialog, so its console can be hidden.
    @{ Name = 'Packager Studio'; Script = Join-Path $root 'PackagerStudio\PackagerStudio.ps1'; WindowStyle = 'Hidden'; Description = 'Analyze installers, find apps and switches, AI assistant, scripts, logs' }
    @{ Name = "$company Packaging Console"; Script = Join-Path $root 'New-ADTPackage-GUI.ps1'; WindowStyle = 'Minimized'; Description = 'Build PSAppDeployToolkit packages' }
)

# Remove shortcuts left by earlier versions ("<Company> Packager Studio").
foreach ($dir in @($root) + $(if (-not $NoStartMenu) { [Environment]::GetFolderPath('Programs') }))
{
    Get-ChildItem -LiteralPath $dir -Filter '* Packager Studio.lnk' -File -ErrorAction SilentlyContinue | Remove-Item -Force
}

$shell = New-Object -ComObject WScript.Shell
foreach ($tool in $tools)
{
    if (-not (Test-Path -LiteralPath $tool.Script)) { Write-Warning "Not found, skipped: $($tool.Script)"; continue }
    $targets = @(Join-Path -Path $root -ChildPath "$($tool.Name).lnk")
    if (-not $NoStartMenu) { $targets += Join-Path -Path ([Environment]::GetFolderPath('Programs')) -ChildPath "$($tool.Name).lnk" }
    foreach ($lnkPath in $targets)
    {
        $lnk = $shell.CreateShortcut($lnkPath)
        $lnk.TargetPath = $ps
        $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle $($tool.WindowStyle) -File `"$($tool.Script)`""
        $lnk.WorkingDirectory = Split-Path -Path $tool.Script -Parent
        $lnk.IconLocation = "$ps,0"
        $lnk.Description = $tool.Description
        $lnk.Save()
        Write-Output "Shortcut created: $lnkPath"
    }
}

<#
.SYNOPSIS
    Builds PackagerStudio-Setup-<version>.exe: Packager Studio, the package wizard and the PSADT 4.1.8 template in one setup.

.DESCRIPTION
    1. Stages the repository files (without tests, CI, build files, Packages and local shortcuts).
    2. Optionally overlays YOUR branding (config.psd1 and logos) from a local folder - keep that folder
       out of the public repository.
    3. Compiles build\PackagerStudio.iss with Inno Setup (free: winget install JRSoftware.InnoSetup).

.PARAMETER Version
    Setup version (x.y.z). Default: the tag of the GitHub Actions run, else the Packager Studio version + .0.

.PARAMETER BrandingPath
    Folder with Config\config.psd1 and/or Assets\*.png (AppIcon.png, AppIcon.Dark.png, Banner.Classic.png).

.EXAMPLE
    .\build\Build-Installer.ps1
.EXAMPLE
    .\build\Build-Installer.ps1 -Version 1.0.1 -BrandingPath C:\Branding\MyCompany
#>
[CmdletBinding()]
param(
    [string]$Version,
    [string]$BrandingPath,
    [string]$OutputDir = (Join-Path $PSScriptRoot 'out'),
    [string]$IsccPath
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Path $PSScriptRoot -Parent

if (-not $Version)
{
    if ($env:GITHUB_REF_TYPE -eq 'tag' -and $env:GITHUB_REF_NAME -match '^v?(\d+\.\d+\.\d+)$') { $Version = $Matches[1] }
    else
    {
        $studio = [System.IO.File]::ReadAllText((Join-Path $repo 'PackagerStudio\PackagerStudio.ps1'))
        $Version = if ($studio -match 'Packager Studio (\d+)\.(\d+)') { "$($Matches[1]).$($Matches[2]).0" } else { '1.0.0' }
    }
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Version must be x.y.z (got '$Version')." }

# 1. Stage
$stage = Join-Path $OutputDir 'stage'
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Path $stage -Force | Out-Null
$exclude = @('.git', '.github', 'tests', 'build', 'Packages', '.gitignore', '.gitattributes', 'Create-Shortcut.ps1')
Get-ChildItem -LiteralPath $repo -Force | Where-Object { $exclude -notcontains $_.Name -and $_.Extension -ne '.lnk' } | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $stage -Recurse -Force
}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'PackagerStudio.ico') -Destination $stage -Force

# 2. Branding (local only)
if ($BrandingPath)
{
    if (-not (Test-Path -LiteralPath $BrandingPath)) { throw "Branding folder not found: $BrandingPath" }
    $cfg = Join-Path $BrandingPath 'Config\config.psd1'
    if (Test-Path -LiteralPath $cfg)
    {
        [void](Import-PowerShellDataFile -Path $cfg)   # fails early on a broken file
        Copy-Item -LiteralPath $cfg -Destination (Join-Path $stage 'Config\config.psd1') -Force
        Write-Output "Branding: config.psd1 from $cfg"
    }
    $assets = Join-Path $BrandingPath 'Assets'
    if (Test-Path -LiteralPath $assets)
    {
        Get-ChildItem -LiteralPath $assets -File -Include '*.png', '*.ico' -Recurse | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $stage 'Assets') -Force
            Write-Output "Branding: Assets\$($_.Name)"
        }
    }
}

# 3. Compile
if (-not $IsccPath)
{
    $IsccPath = @(
        "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
        "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
        "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
}
if (-not $IsccPath) { throw 'Inno Setup 6 not found. Install it (free) with: winget install JRSoftware.InnoSetup' }
& $IsccPath "/DAppVersion=$Version" "/DStage=$stage" "/O$OutputDir" (Join-Path $PSScriptRoot 'PackagerStudio.iss')
if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed with exit code $LASTEXITCODE." }

$setup = Join-Path $OutputDir "PackagerStudio-Setup-$Version.exe"
Write-Output "Setup: $setup ($([math]::Round((Get-Item $setup).Length / 1MB, 1)) MB)"

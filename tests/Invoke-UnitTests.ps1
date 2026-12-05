<#
.SYNOPSIS
    Runs the Pester unit tests (used by CI in both Windows PowerShell 5.1 and PowerShell 7).
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-UnitTests.ps1
#>
[CmdletBinding()]
param([string]$ResultPath = 'testResults.xml')

$ErrorActionPreference = 'Stop'
Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
if (-not (Get-Module -ListAvailable Pester | Where-Object Version -ge '5.5.0'))
{
    # Non-interactive bootstrap (Windows PowerShell 5.1 would otherwise prompt for NuGet / untrusted repo)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if (-not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue)) { Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null }
    Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
    Install-Module Pester -MinimumVersion 5.5.0 -Force -SkipPublisherCheck -Scope CurrentUser -AllowClobber
}
Import-Module Pester -MinimumVersion 5.5.0

$cfg = New-PesterConfiguration
$cfg.Run.Path = $PSScriptRoot
$cfg.Run.PassThru = $true
$cfg.Output.Verbosity = 'Detailed'
$cfg.TestResult.Enabled = $true
$cfg.TestResult.OutputPath = $ResultPath
$result = Invoke-Pester -Configuration $cfg

# Report failures as GitHub annotations (visible on the run page without signing in)
foreach ($t in $result.Failed)
{
    $msg = ($t.ErrorRecord | Select-Object -First 1).Exception.Message -replace '[\r\n]+', ' '
    Write-Host "::error title=Unit test failed ($($PSVersionTable.PSEdition))::$($t.ExpandedPath) -> $msg"
}
foreach ($c in $result.Containers | Where-Object Result -eq 'Failed')
{
    $msg = ($c.ErrorRecord | Select-Object -First 1).Exception.Message -replace '[\r\n]+', ' '
    if ($msg) { Write-Host "::error title=Test file failed to load ($($PSVersionTable.PSEdition))::$msg" }
}
$summary = "### Unit tests ($($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion))`n$($result.PassedCount) passed, $($result.FailedCount) failed, $($result.SkippedCount) skipped"
if ($env:GITHUB_STEP_SUMMARY) { $summary | Out-File $env:GITHUB_STEP_SUMMARY -Append }
if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed') { exit 1 }
exit 0

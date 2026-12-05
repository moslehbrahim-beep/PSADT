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

# Report failures as GitHub annotations (visible on the run page without signing in).
# The error text goes into the TITLE, because the run page collapses annotation bodies.
$edition = $PSVersionTable.PSEdition
$failures = @()
foreach ($c in $result.Containers) { foreach ($er in @($c.ErrorRecord)) { if ($er) { $failures += [pscustomobject]@{ Test = "[file] $($c.Item)"; Error = "$($er.Exception.Message) @ $($er.InvocationInfo.ScriptName):$($er.InvocationInfo.ScriptLineNumber)" } } } }
foreach ($b in $result.Failed) { $er = @($b.ErrorRecord)[0]; $failures += [pscustomobject]@{ Test = $b.ExpandedPath; Error = "$($er.Exception.Message) @ $($er.InvocationInfo.ScriptName):$($er.InvocationInfo.ScriptLineNumber)" } }
foreach ($g in ($failures | Group-Object Error))
{
    $text = ($g.Name -replace '[\r\n]+', ' | ' -replace '::', ': ')
    if ($text.Length -gt 230) { $text = $text.Substring(0, 230) + '...' }
    $tests = ($g.Group.Test | Select-Object -First 5) -join '; '
    Write-Host "::error title=[$edition] $($g.Count) failure(s): $($text -replace ',', ' ')::$tests"
    Write-Host "$($g.Count) x $($g.Name)`n    $tests"
}
$summary = "### Unit tests ($($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion))`n$($result.PassedCount) passed, $($result.FailedCount) failed, $($result.SkippedCount) skipped"
if ($env:GITHUB_STEP_SUMMARY) { $summary | Out-File $env:GITHUB_STEP_SUMMARY -Append }
if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed') { exit 1 }
exit 0

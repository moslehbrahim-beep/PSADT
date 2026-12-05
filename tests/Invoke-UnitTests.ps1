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
    Install-Module Pester -MinimumVersion 5.5.0 -Force -SkipPublisherCheck -Scope CurrentUser
}
Import-Module Pester -MinimumVersion 5.5.0

$cfg = New-PesterConfiguration
$cfg.Run.Path = $PSScriptRoot
$cfg.Run.Exit = $true
$cfg.Output.Verbosity = 'Detailed'
$cfg.TestResult.Enabled = $true
$cfg.TestResult.OutputPath = $ResultPath
Invoke-Pester -Configuration $cfg

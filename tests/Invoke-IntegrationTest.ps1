<#
.SYNOPSIS
    End-to-end test on a real Windows machine (GitHub Actions windows-latest runner, elevated).

.DESCRIPTION
    Uses the real Packaging Console code (headless, mocked controls) to build a package for 7-Zip, then:
      1. installs it with Invoke-AppDeployToolkit.exe (silent)          -> exit code 0/3010
      2. runs the generated Intune detection script                    -> "Detected"
      3. installs again                                                -> skipped ("already installed")
      4. uninstalls                                                    -> exit code 0/3010
      5. runs the detection script again                               -> nothing detected
    Scenario Msi: MSI install, Product Code detection + uninstall (values read from the MSI).
    Scenario Exe: EXE install /S, "Programs list" detection, uninstall by name with /S.

.EXAMPLE
    .\tests\Invoke-IntegrationTest.ps1 -Scenario Msi -InstallerPath C:\temp\7z2409-x64.msi
#>
[CmdletBinding()]
param
(
    [Parameter(Mandatory)][ValidateSet('Msi', 'Exe')][string]$Scenario,
    [Parameter(Mandatory)][string]$InstallerPath,
    [string]$WorkDir = (Join-Path $env:RUNNER_TEMP "psadt-it-$Scenario")
)

$ErrorActionPreference = 'Stop'
trap
{
    Write-Host "::error title=Integration ($Scenario) crashed::$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim()))"
    exit 1
}
Add-Type -AssemblyName System.Windows.Forms
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')

$script:failures = 0
function Assert-True([bool]$Condition, [string]$Message)
{
    if ($Condition) { Write-Host "  [PASS] $Message" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Message" -ForegroundColor Red; Write-Host "::error title=Integration ($Scenario)::$Message"; $script:failures++ }
}

function Invoke-Package([string]$Type)
{
    $exe = Join-Path $script:srcFolder 'Invoke-AppDeployToolkit.exe'
    Write-Host "`n>> $exe -DeploymentType $Type -DeployMode Silent"
    $p = Start-Process -FilePath $exe -ArgumentList "-DeploymentType $Type -DeployMode Silent" -Wait -PassThru
    Write-Host "   exit code: $($p.ExitCode)"
    return $p.ExitCode
}

function Test-Detection
{
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:intuneFolder 'Detect-Application.ps1')
    return (($out -join '') -match 'Detected')
}

# ---------------------------------------------------------------- prepare
if (Test-Path $WorkDir) { Remove-Item $WorkDir -Recurse -Force }
$srcDir = New-Item -ItemType Directory -Path (Join-Path $WorkDir 'installer') -Force
Copy-Item -LiteralPath $InstallerPath -Destination $srcDir
$fileName = Split-Path -Path $InstallerPath -Leaf
$logDir = Join-Path $env:SystemRoot 'Logs\Software'
if (Test-Path $logDir) { Get-ChildItem $logDir -Filter '*.log' | Remove-Item -Force }

# The GitHub Windows image ships with 7-Zip: remove every existing copy so the test starts clean.
function Remove-Existing7Zip
{
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    foreach ($app in @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue | Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -like '7-Zip*' }))
    {
        Write-Host "Removing pre-installed $($app.DisplayName) ($($app.PSChildName))"
        if ($app.PSObject.Properties['WindowsInstaller'] -and $app.WindowsInstaller -eq 1)
        {
            Start-Process msiexec.exe -ArgumentList "/x $($app.PSChildName) /qn /norestart" -Wait
        }
        elseif ($app.PSObject.Properties['UninstallString'])
        {
            $exe = ($app.UninstallString -replace '^"([^"]+)".*$', '$1')
            if (Test-Path -LiteralPath $exe) { Start-Process -FilePath $exe -ArgumentList '/S' -Wait }
        }
    }
    for ($i = 0; $i -lt 30 -and (Test-Path "$env:ProgramFiles\7-Zip\7z.exe"); $i++) { Start-Sleep -Seconds 2 }
}
Remove-Existing7Zip

# Deployment markers written by the APT extension (PreClose callback)
$markerRoot = 'HKLM:\SOFTWARE\PSADT-Deployments'
Remove-Item -Path $markerRoot -Recurse -Force -ErrorAction SilentlyContinue
function Get-LatestMarker
{
    if (!(Test-Path $markerRoot)) { return $null }
    Get-ChildItem $markerRoot | ForEach-Object { Get-ItemProperty $_.PSPath } | Sort-Object Date -Descending | Select-Object -First 1
}

Reset-MockControls
$chkOpen.Checked = $false
$chkIntuneWin.Checked = Test-Path -LiteralPath $IntuneWinUtil
$chkIntuneWin.Enabled = $chkIntuneWin.Checked
$txtSource.Text = $srcDir.FullName
$txtOutput.Text = Join-Path $WorkDir 'out'
$txtProcs.Text = '7zFM'
$cmbInstFile.Text = $fileName
$chkDefer.Checked = $false

if ($Scenario -eq 'Msi')
{
    Select-Radio 'rbInstMsi'
    $props = Get-MsiProperties -Path (Join-Path $srcDir $fileName)       # same code as the "Read MSI info" button
    Write-Host "MSI properties: $($props | Out-String)"
    Assert-True ([bool]$props.ProductCode) 'Read MSI info returns a Product Code'
    $txtVendor.Text = 'IgorPavlov'; $txtAppName.Text = $props.ProductName; $txtVersion.Text = $props.ProductVersion
    Select-Radio 'rbDetMsi'; $txtDet1.Text = $props.ProductCode
    Select-Radio 'rbUnMsi'; $cmbUn1.Text = $props.ProductCode
}
else
{
    Select-Radio 'rbInstExe'; $txtInstArgs.Text = '/S'
    $txtVendor.Text = 'IgorPavlov'; $txtAppName.Text = '7-Zip'; $txtVersion.Text = '24.09'
    Select-Radio 'rbDetName'; $txtDet1.Text = '7-Zip*'; $txtDet2.Text = '24.09'
    Select-Radio 'rbUnName'; $cmbUn1.Text = '7-Zip'; $txtUn2.Text = '/S'
}

# ---------------------------------------------------------------- build (real console code)
Write-Host "`n== Build package ($Scenario)"
Invoke-CreatePackage
Write-Host (Get-MockLog)
$pkgName = Get-PackageName
$script:srcFolder = Join-Path $txtOutput.Text "$pkgName\Source"
$script:intuneFolder = Join-Path $txtOutput.Text "$pkgName\Intune"
Assert-True ((Get-MockLog) -match 'DONE') 'Package created'
Assert-True ((Get-MockLog) -notmatch 'ERROR|WARNING') 'No error or warning while building'
Assert-True (Test-Path (Join-Path $script:srcFolder "Files\$fileName")) 'Installer copied to Source\Files'
Assert-True (-not (Test-Path (Join-Path $script:srcFolder 'tests'))) 'Repository tooling not copied into the package'
Assert-True (-not (Test-Path (Join-Path $script:srcFolder 'PackagerStudio'))) 'Packager Studio not copied into the package'
Assert-True (Test-Path (Join-Path $script:intuneFolder 'Detect-Application.ps1')) 'Detection script written'
Assert-True (Test-Path (Join-Path $txtOutput.Text "$pkgName\Package.json")) 'Package.json written for Packager Studio'

# Packager Studio quality check and review sheet on the real package
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'PackagerStudio\PackagerStudio.Core.psm1') -Force
$qa = Test-PKSPackage -Path (Join-Path $txtOutput.Text $pkgName)
Write-Host ($qa | Format-Table Check, Status, Detail -AutoSize -Wrap | Out-String -Width 200)
$qaFails = @($qa | Where-Object Status -EQ 'Fail')
Assert-True ($qaFails.Count -eq 0) "Quality check has no blocking issue $(($qaFails | ForEach-Object { "[$($_.Check): $($_.Detail)]" }) -join ' ')"
$sheet = New-PKSReviewSheet -Path (Join-Path $txtOutput.Text $pkgName) -Results $qa
Assert-True ((Test-Path $sheet) -and ((Get-Content $sheet -Raw) -match 'Ready')) 'Review sheet created'

if ($Scenario -eq 'Msi')
{
    # Reverse engineer: MSI inspector and transform on the real 7-Zip MSI
    $msiPath = [string](Join-Path $srcDir $fileName)   # plain string: COM rejects PSObject-wrapped text (DISP_E_TYPEMISMATCH)
    $md = Get-PKSMsiDetails -Path $msiPath
    Write-Host "MSI inspector: $($md.ProductName) $($md.ProductVersion) $($md.Platform), $($md.FileCount) files, $(@($md.CustomActions).Count) custom actions, $(@($md.Features).Count) features"
    Assert-True ($md.ProductCode -eq $props.ProductCode) 'MSI inspector reads the ProductCode'
    Assert-True ($md.FileCount -gt 0 -and @($md.Features).Count -gt 0) 'MSI inspector reads files and features'
    $mst = New-PKSMsiTransform -MsiPath $msiPath -Properties ([ordered]@{ ALLUSERS = '1'; PKSTESTPROP = 'hello' }) -OutputPath (Join-Path $WorkDir 'test.mst')
    Assert-True (Test-Path $mst) 'Transform (.mst) created'
    $wi = New-Object -ComObject WindowsInstaller.Installer
    $db = $wi.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $wi, @([string]$msiPath, 0))
    [void]$db.GetType().InvokeMember('ApplyTransform', 'InvokeMethod', $null, $db, @([string]$mst, 0))
    $v = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT Value FROM Property WHERE Property='PKSTESTPROP'"))
    [void]$v.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $v, $null)
    $rec = $v.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $v, $null)
    $val = if ($rec) { $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1) } else { '' }
    Assert-True ($val -eq 'hello') "Transform sets the property when applied (got '$val')"
    $plan = Get-PKSExtractPlan -Path $msiPath -Type MSI
    $x = Invoke-PKSHostExtraction -Plan $plan -Path $msiPath -Destination (Join-Path $WorkDir 'extract')
    Write-Host "Extraction: $($x.Tool) $($x.Count) file(s) $($x.Log -join ' | ')"
    Assert-True ($x.Ok -and $x.Tool -eq 'msiexec-admin' -and $x.Count -gt 5) 'MSI administrative extraction gives the files'
    [void]$v.GetType().InvokeMember('Close', 'InvokeMethod', $null, $v, $null)
    $v = $null; $rec = $null; $db = $null; $wi = $null; [GC]::Collect(); [GC]::WaitForPendingFinalizers()
}
if ($chkIntuneWin.Checked) { Assert-True (Test-Path (Join-Path $script:intuneFolder "$pkgName.intunewin")) '.intunewin built' }

Assert-True (-not (Test-Detection)) 'Not detected before install'

# ---------------------------------------------------------------- install / detect / reinstall / uninstall
Write-Host "`n== Install"
$code = Invoke-Package 'Install'
Assert-True ($code -in 0, 3010) "Install exit code $code"
Assert-True (Test-Path "$env:ProgramFiles\7-Zip\7z.exe") '7z.exe present'
Assert-True (Test-Detection) 'Detection script reports Detected'
$m = Get-LatestMarker
Assert-True ($m -and $m.DeploymentType -eq 'Install' -and $m.Result -eq 'Success' -and $m.ExitCode -eq '0') "APT marker after install: $($m.DeploymentType)/$($m.Result)/$($m.ExitCode)"
$extLoaded = Get-ChildItem $logDir -Filter '*.log' -ErrorAction SilentlyContinue | Select-String -SimpleMatch 'APT :: Deployment marker written'
Assert-True ([bool]$extLoaded) 'APT extension module loaded and logged with the APT :: prefix'

Write-Host "`n== Install again (must be skipped)"
$code = Invoke-Package 'Install'
Assert-True ($code -eq 0) "Second install exit code $code"
$skipped = Get-ChildItem $logDir -Filter '*.log' -ErrorAction SilentlyContinue | Select-String -SimpleMatch 'is already installed - nothing to do'
Assert-True ([bool]$skipped) 'Second install was skipped by the Pre-Install check'

Write-Host "`n== Uninstall"
$code = Invoke-Package 'Uninstall'
Assert-True ($code -in 0, 3010) "Uninstall exit code $code"
Start-Sleep -Seconds 3
Assert-True (-not (Test-Path "$env:ProgramFiles\7-Zip\7z.exe")) '7z.exe removed'
Assert-True (-not (Test-Detection)) 'Not detected after uninstall'
$m = Get-LatestMarker
Assert-True ($m -and $m.DeploymentType -eq 'Uninstall' -and $m.Result -eq 'Success') "APT marker after uninstall: $($m.DeploymentType)/$($m.Result)/$($m.ExitCode)"

Write-Host ''
if ($script:failures -gt 0)
{
    Get-ChildItem $logDir -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "---- $($_.Name) (last 40 lines) ----"
        Get-Content $_.FullName -Tail 40 | ForEach-Object { Write-Host $_ }
    }
    Write-Host "$script:failures check(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host 'All integration checks passed.' -ForegroundColor Green
exit 0

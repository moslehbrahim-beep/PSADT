<#

.SYNOPSIS
PSAppDeployToolkit.Extensions - APT packaging-team functions for PSAppDeployToolkit v4.

.DESCRIPTION
Shared functions available in every package built from this template. They port the team's
PSADT v3 "APT" conventions to v4, so the habits stay the same:

    v3 (APT)                    v4 function                     alias kept
    --------------------------  ------------------------------  ---------------------
    "APT ::" log prefix         Write-APTLog                    -
    APT-RunCustomDetection      Invoke-APTCustomDetection       APT-RunCustomDetection
    $Appdetected gate           $Appdetected = Invoke-APTCustomDetection ...
    APT-CloseProcesses          Close-APTProcess                APT-CloseProcesses
    (new) deployment marker     Set-APTDeploymentMarker / Get-APTDeploymentMarker

Every deployment also records its result (app, version, Install/Uninstall, exit code,
result, date) in the registry automatically, through a PSADT "PreClose" callback. A Remediation
or inventory script can then report fleet-wide results without reading log files.

This module is imported by the Invoke-AppDeployToolkit.ps1 script which is used when installing or uninstalling an application.

#>

##*===============================================
##* MARK: MODULE GLOBAL SETUP
##*===============================================

# Set strict error handling across entire module.
$ErrorActionPreference = [System.Management.Automation.ActionPreference]::Stop
$ProgressPreference = [System.Management.Automation.ActionPreference]::SilentlyContinue
Set-StrictMode -Version 1

# Team settings - EDIT ME if needed.
$Script:APTConfig = @{
    # Prefix of every log line written with Write-APTLog (v3 APT convention).
    LogPrefix = 'APT :: '

    # Registry location of the deployment markers, under HKLM (System context) or HKCU (User context).
    MarkerKey = 'SOFTWARE\PSADT-Deployments'

    # Automatically record every deployment's result through the PreClose callback.
    AutoMarker = $true
}

# Custom exit codes (PSADT reserves 70000-79999 for extensions).
$Script:APTExitCodes = @{
    DetectionFailed     = 70001
    PrerequisiteMissing = 70002
    ProcessCloseFailed  = 70003
}


##*===============================================
##* MARK: FUNCTION LISTINGS
##*===============================================

function Write-APTLog
{
    <#
    .SYNOPSIS
        Writes a log entry with the team's "APT ::" prefix.

    .DESCRIPTION
        Thin wrapper around Write-ADTLogEntry so every team message is easy to find in the PSADT log
        (CMTrace: filter on "APT ::"). Works with or without an active deployment session.

    .PARAMETER Message
        The message to write.

    .PARAMETER Severity
        1 = Information, 2 = Warning, 3 = Error.

    .EXAMPLE
        Write-APTLog -Message 'Licence file copied.'

    .EXAMPLE
        Write-APTLog -Message 'Licence server unreachable.' -Severity 2
    #>

    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [System.String]$Message,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 3)]
        [System.UInt32]$Severity = 1
    )

    Write-ADTLogEntry -Message ($Script:APTConfig.LogPrefix + $Message) -Severity $Severity -Source 'APT'
}

function Invoke-APTCustomDetection
{
    <#
    .SYNOPSIS
        Detects whether an application is installed (v4 version of APT-RunCustomDetection).

    .DESCRIPTION
        Returns $true when the application is found, $false otherwise, and logs the result with the
        "APT ::" prefix. Use it for the v3-style gate:

            $Appdetected = Invoke-APTCustomDetection -DisplayName '7-Zip*' -MinimumVersion '24.09'
            if ($Appdetected) { Write-APTLog 'Already installed - skipping.'; return }

        Detection methods (one per call):
        - ProductCode    : MSI Product Code (uses Get-ADTApplication, 32/64-bit and per-user aware)
        - DisplayName    : Programs list name, wildcards allowed, optional minimum version
        - FilePath       : file exists, optional minimum file version (environment variables allowed)
        - RegistryKey    : key exists, optional value name and expected value / minimum version
        - ScriptBlock    : any custom test returning $true / $false

    .EXAMPLE
        Invoke-APTCustomDetection -ProductCode '{23170F69-40C1-2702-2409-000001000000}'

    .EXAMPLE
        Invoke-APTCustomDetection -FilePath '%ProgramFiles%\7-Zip\7z.exe' -MinimumVersion '24.9'

    .EXAMPLE
        Invoke-APTCustomDetection -RegistryKey 'HKLM:\SOFTWARE\Vendor\App' -ValueName 'Version' -ExpectedValue '2.0'
    #>

    [CmdletBinding(DefaultParameterSetName = 'DisplayName')]
    [OutputType([System.Boolean])]
    param
    (
        [Parameter(Mandatory = $true, ParameterSetName = 'ProductCode')]
        [System.Guid]$ProductCode,

        [Parameter(Mandatory = $true, ParameterSetName = 'DisplayName')]
        [ValidateNotNullOrEmpty()]
        [System.String]$DisplayName,

        [Parameter(Mandatory = $true, ParameterSetName = 'FilePath')]
        [ValidateNotNullOrEmpty()]
        [System.String]$FilePath,

        [Parameter(Mandatory = $true, ParameterSetName = 'RegistryKey')]
        [ValidateNotNullOrEmpty()]
        [System.String]$RegistryKey,

        [Parameter(Mandatory = $false, ParameterSetName = 'RegistryKey')]
        [System.String]$ValueName,

        [Parameter(Mandatory = $false, ParameterSetName = 'RegistryKey')]
        [System.String]$ExpectedValue,

        [Parameter(Mandatory = $true, ParameterSetName = 'ScriptBlock')]
        [System.Management.Automation.ScriptBlock]$ScriptBlock,

        [Parameter(Mandatory = $false, ParameterSetName = 'DisplayName')]
        [Parameter(Mandatory = $false, ParameterSetName = 'FilePath')]
        [System.String]$MinimumVersion
    )

    begin
    {
        Initialize-ADTFunction -Cmdlet $PSCmdlet -SessionState $ExecutionContext.SessionState
        $detected = $false
        $detail = ''
    }

    process
    {
        try
        {
            try
            {
                switch ($PSCmdlet.ParameterSetName)
                {
                    'ProductCode'
                    {
                        $apps = @(Get-ADTApplication -ProductCode $ProductCode)
                        $detected = $apps.Count -gt 0
                        $detail = "MSI Product Code {$ProductCode}"
                    }
                    'DisplayName'
                    {
                        $detail = "Programs list entry like [$DisplayName]" + $(if ($MinimumVersion) { " version >= $MinimumVersion" })
                        foreach ($app in @(Get-ADTApplication -Name $DisplayName -NameMatch Wildcard))
                        {
                            if (!$MinimumVersion -or (Test-APTVersionAtLeast -Actual $app.DisplayVersion -Minimum $MinimumVersion))
                            {
                                $detected = $true
                                $detail += " (found $($app.DisplayName) $($app.DisplayVersion))"
                                break
                            }
                        }
                    }
                    'FilePath'
                    {
                        $path = [System.Environment]::ExpandEnvironmentVariables($FilePath)
                        $detail = "File [$path]" + $(if ($MinimumVersion) { " version >= $MinimumVersion" })
                        if (Test-Path -LiteralPath $path -PathType Leaf)
                        {
                            if (!$MinimumVersion)
                            {
                                $detected = $true
                            }
                            else
                            {
                                $vi = (Get-Item -LiteralPath $path).VersionInfo
                                $fileVersion = "$($vi.FileMajorPart).$($vi.FileMinorPart).$($vi.FileBuildPart).$($vi.FilePrivatePart)"
                                $detected = Test-APTVersionAtLeast -Actual $fileVersion -Minimum $MinimumVersion
                                $detail += " (found $fileVersion)"
                            }
                        }
                    }
                    'RegistryKey'
                    {
                        $key = $RegistryKey -replace '^(Computer\\)?HKEY_LOCAL_MACHINE\\', 'HKLM:\' -replace '^HKLM\\', 'HKLM:\' -replace '^(Computer\\)?HKEY_CURRENT_USER\\', 'HKCU:\' -replace '^HKCU\\', 'HKCU:\'
                        $detail = "Registry [$key]" + $(if ($ValueName) { " value [$ValueName]" }) + $(if ($ExpectedValue) { " = / >= [$ExpectedValue]" })
                        if (Test-Path -LiteralPath $key)
                        {
                            if (!$ValueName)
                            {
                                $detected = $true
                            }
                            else
                            {
                                $item = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
                                if ($item -and $item.PSObject.Properties[$ValueName])
                                {
                                    $actual = [System.String]$item.$ValueName
                                    $detected = !$ExpectedValue -or ($actual -eq $ExpectedValue) -or (Test-APTVersionAtLeast -Actual $actual -Minimum $ExpectedValue)
                                    $detail += " (found [$actual])"
                                }
                            }
                        }
                    }
                    'ScriptBlock'
                    {
                        $detected = [System.Boolean](& $ScriptBlock)
                        $detail = 'Custom script block'
                    }
                }
                Write-APTLog -Message "Detection: $detail -> $(if ($detected) { 'DETECTED' } else { 'not detected' })."
            }
            catch
            {
                Write-Error -ErrorRecord $_
            }
        }
        catch
        {
            Invoke-ADTFunctionErrorHandler -Cmdlet $PSCmdlet -SessionState $ExecutionContext.SessionState -ErrorRecord $_ -LogMessage "APT :: Detection failed for [$detail]."
        }
    }

    end
    {
        Complete-ADTFunction -Cmdlet $PSCmdlet
        return $detected
    }
}

function Close-APTProcess
{
    <#
    .SYNOPSIS
        Closes running processes before an install (v4 version of APT-CloseProcesses).

    .DESCRIPTION
        For each process name: asks the main window to close, waits up to -TimeoutSeconds, then
        force-stops what is left. Works in silent mode and as SYSTEM (no user prompt).
        For an interactive "please close your apps" prompt, use Show-ADTInstallationWelcome -CloseProcesses
        instead. Returns the number of processes that were running.

    .PARAMETER Name
        Process names without ".exe" (e.g. 'excel', 'winword').

    .PARAMETER TimeoutSeconds
        How long to wait for a graceful close before forcing.

    .EXAMPLE
        Close-APTProcess -Name 'excel', 'winword'
    #>

    [CmdletBinding()]
    [OutputType([System.Int32])]
    param
    (
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [System.String[]]$Name,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 300)]
        [System.Int32]$TimeoutSeconds = 10
    )

    begin
    {
        Initialize-ADTFunction -Cmdlet $PSCmdlet -SessionState $ExecutionContext.SessionState
        $count = 0
    }

    process
    {
        try
        {
            try
            {
                foreach ($processName in ($Name | ForEach-Object { $_ -replace '\.exe$', '' }))
                {
                    $running = @(Get-Process -Name $processName -ErrorAction SilentlyContinue)
                    if ($running.Count -eq 0)
                    {
                        Write-APTLog -Message "Process [$processName] is not running."
                        continue
                    }
                    $count += $running.Count
                    Write-APTLog -Message "Closing [$processName] ($($running.Count) instance(s))."
                    foreach ($p in $running) { try { [void]$p.CloseMainWindow() } catch { $null = $_ } }

                    $deadline = [System.DateTime]::Now.AddSeconds($TimeoutSeconds)
                    while ([System.DateTime]::Now -lt $deadline -and @(Get-Process -Name $processName -ErrorAction SilentlyContinue).Count -gt 0)
                    {
                        Start-Sleep -Milliseconds 500
                    }

                    $left = @(Get-Process -Name $processName -ErrorAction SilentlyContinue)
                    if ($left.Count -gt 0)
                    {
                        Write-APTLog -Message "[$processName] did not close within $TimeoutSeconds s - forcing." -Severity 2
                        $left | Stop-Process -Force -ErrorAction SilentlyContinue
                        Start-Sleep -Milliseconds 500
                    }
                    if (@(Get-Process -Name $processName -ErrorAction SilentlyContinue).Count -gt 0)
                    {
                        Write-APTLog -Message "[$processName] is still running." -Severity 3
                    }
                    else
                    {
                        Write-APTLog -Message "[$processName] closed."
                    }
                }
            }
            catch
            {
                Write-Error -ErrorRecord $_
            }
        }
        catch
        {
            Invoke-ADTFunctionErrorHandler -Cmdlet $PSCmdlet -SessionState $ExecutionContext.SessionState -ErrorRecord $_ -LogMessage 'APT :: Failed to close processes.'
        }
    }

    end
    {
        Complete-ADTFunction -Cmdlet $PSCmdlet
        return $count
    }
}

function Set-APTDeploymentMarker
{
    <#
    .SYNOPSIS
        Records a deployment result in the registry.

    .DESCRIPTION
        Writes HKLM (or HKCU) \<MarkerKey>\<InstallName> with: AppVendor, AppName, AppVersion, AppRevision,
        DeploymentType, ExitCode, Result, Date, ComputerName, Template. Called automatically for every
        deployment by the PreClose callback; can also be called manually.

        Result is derived from the exit code: 0/1707 Success, 3010/1641 RebootRequired, 1602 Deferred,
        1618 Retry, anything else Failed.

    .EXAMPLE
        Set-APTDeploymentMarker -InstallName 'IgorPavlov_7-Zip_24.09_x64_FR_01' -AppName '7-Zip' -AppVersion '24.09' -DeploymentType Install -ExitCode 0
    #>

    [CmdletBinding(SupportsShouldProcess = $true)]
    param
    (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [System.String]$InstallName,

        [Parameter(Mandatory = $false)]
        [System.String]$AppVendor = '',

        [Parameter(Mandatory = $false)]
        [System.String]$AppName = '',

        [Parameter(Mandatory = $false)]
        [System.String]$AppVersion = '',

        [Parameter(Mandatory = $false)]
        [System.String]$AppRevision = '',

        [Parameter(Mandatory = $true)]
        [System.String]$DeploymentType,

        [Parameter(Mandatory = $true)]
        [System.Int32]$ExitCode,

        [Parameter(Mandatory = $false)]
        [ValidateSet('HKLM', 'HKCU', 'Auto')]
        [System.String]$Hive = 'Auto'
    )

    if ($Hive -eq 'Auto')
    {
        $principal = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
        $Hive = if ($principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) { 'HKLM' } else { 'HKCU' }
    }

    $result = switch ($ExitCode)
    {
        { $_ -in 0, 1707 } { 'Success'; break }
        { $_ -in 3010, 1641 } { 'RebootRequired'; break }
        1602 { 'Deferred'; break }
        1618 { 'Retry'; break }
        default { 'Failed' }
    }

    $safeName = $InstallName -replace '[\\/]', '_'
    $path = "$($Hive):\$($Script:APTConfig.MarkerKey)\$safeName"
    if (!$PSCmdlet.ShouldProcess($path, "Record $DeploymentType result ($result)")) { return }
    if (!(Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }

    $values = [ordered]@{
        AppVendor      = $AppVendor
        AppName        = $AppName
        AppVersion     = $AppVersion
        AppRevision    = $AppRevision
        DeploymentType = $DeploymentType
        ExitCode       = [System.String]$ExitCode
        Result         = $result
        Date           = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        ComputerName   = $env:COMPUTERNAME
        Template       = 'PSADT ' + (Get-Module -Name PSAppDeployToolkit | Select-Object -First 1).Version
    }
    foreach ($k in $values.Keys)
    {
        Set-ItemProperty -LiteralPath $path -Name $k -Value $values[$k] -Type String -Force
    }
    Write-APTLog -Message "Deployment marker written: [$path] $DeploymentType -> $result (exit code $ExitCode)."
}

function Get-APTDeploymentMarker
{
    <#
    .SYNOPSIS
        Lists the deployment markers recorded on this device (support / Remediation helper).

    .EXAMPLE
        Get-APTDeploymentMarker | Where-Object Result -eq 'Failed'
    #>

    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $false)]
        [System.String]$InstallName = '*',

        [Parameter(Mandatory = $false)]
        [ValidateSet('HKLM', 'HKCU')]
        [System.String[]]$Hive = @('HKLM', 'HKCU')
    )

    foreach ($h in $Hive)
    {
        $root = "$($h):\$($Script:APTConfig.MarkerKey)"
        if (!(Test-Path -LiteralPath $root)) { continue }
        foreach ($key in (Get-ChildItem -LiteralPath $root | Where-Object { $_.PSChildName -like $InstallName }))
        {
            $p = Get-ItemProperty -LiteralPath $key.PSPath
            [pscustomobject]@{
                InstallName    = $key.PSChildName
                Hive           = $h
                AppVendor      = $p.AppVendor
                AppName        = $p.AppName
                AppVersion     = $p.AppVersion
                DeploymentType = $p.DeploymentType
                ExitCode       = [System.Int32]$p.ExitCode
                Result         = $p.Result
                Date           = $p.Date
            }
        }
    }
}

function Write-APTDeploymentResult
{
    <#
    .SYNOPSIS
        PreClose callback: records the current session's result with Set-APTDeploymentMarker.

    .DESCRIPTION
        Registered automatically when this module is imported (see SCRIPT BODY). Never throws:
        a marker problem must not change the outcome of a deployment.
    #>

    [CmdletBinding()]
    param()

    try
    {
        if (!(Test-ADTSessionActive)) { return }
        $s = Get-ADTSession
        $params = @{
            InstallName    = [System.String]$s.InstallName
            AppVendor      = [System.String]$s.AppVendor
            AppName        = [System.String]$s.AppName
            AppVersion     = [System.String]$s.AppVersion
            AppRevision    = [System.String]$s.AppRevision
            DeploymentType = [System.String]$s.DeploymentType
            ExitCode       = [System.Int32]$s.GetExitCode()
        }
        if (!$params.InstallName) { return }
        Set-APTDeploymentMarker @params
    }
    catch
    {
        try { Write-APTLog -Message "Could not write the deployment marker: $($_.Exception.Message)" -Severity 2 } catch { $null = $_ }
    }
}

function Test-APTVersionAtLeast
{
    <#
    .SYNOPSIS
        Returns $true when -Actual >= -Minimum, comparing as versions (falls back to text equality).
    #>

    [CmdletBinding()]
    [OutputType([System.Boolean])]
    param
    (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [System.String]$Actual,

        [Parameter(Mandatory = $true)]
        [System.String]$Minimum
    )

    $a = $null; $m = $null
    $actualText = ([System.String]$Actual).Trim()
    if ([System.Version]::TryParse($actualText, [ref]$a) -and [System.Version]::TryParse($Minimum.Trim(), [ref]$m))
    {
        # Treat missing parts as 0 so "24.09" equals "24.9.0.0"
        $norm = { param($v) New-Object System.Version($v.Major, $v.Minor, [System.Math]::Max($v.Build, 0), [System.Math]::Max($v.Revision, 0)) }
        return ((& $norm $a) -ge (& $norm $m))
    }
    return ($actualText -eq $Minimum.Trim())
}


##*===============================================
##* MARK: SCRIPT BODY
##*===============================================

# Aliases so v3 APT habits keep working.
Set-Alias -Name 'APT-RunCustomDetection' -Value 'Invoke-APTCustomDetection'
Set-Alias -Name 'APT-CloseProcesses' -Value 'Close-APTProcess'

# Record every deployment's result. Get-ADTModuleCallback returns the list as ONE object, so walk it with
# foreach; a callback left by an earlier import of this module is replaced, never duplicated.
if ($Script:APTConfig.AutoMarker)
{
    $staleCallbacks = foreach ($cb in (Get-ADTModuleCallback -Hookpoint PreClose)) { if ($cb.Name -eq 'Write-APTDeploymentResult') { $cb } }
    if ($staleCallbacks) { Remove-ADTModuleCallback -Hookpoint PreClose -Callback $staleCallbacks }
    Add-ADTModuleCallback -Hookpoint PreClose -Callback (Get-Command -Name 'Write-APTDeploymentResult')
}

# Announce successful importation of module.
Write-ADTLogEntry -Message "Module [$($MyInvocation.MyCommand.ScriptBlock.Module.Name)] imported successfully." -ScriptSection Initialization

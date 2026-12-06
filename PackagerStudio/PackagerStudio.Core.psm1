<#
.SYNOPSIS
    Packager Studio - core engine (no UI). Installer analysis, WinGet catalogue lookup, silent-switch
    knowledge, PSADT v4 code snippets, CMTrace log reader, exit-code explainer, script library and an
    optional AI assistant.

.NOTES
    Everything here is UI-independent so it can be unit-tested (tests\PackagerStudio.Core.Tests.ps1)
    and reused from a plain PowerShell prompt:
        Import-Module .\PackagerStudio\PackagerStudio.Core.psm1
        Get-PKSInstallerInfo -Path .\setup.exe
        Get-PKSWingetManifest -Id '7zip.7zip'
#>

Set-StrictMode -Version 1
$ErrorActionPreference = 'Stop'

#region ------------------------------------------------------------ Network defaults
# Corporate proxies: use the system proxy with the signed-in user's credentials, and TLS 1.2+.
try
{
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    if ([System.Net.WebRequest]::DefaultWebProxy) { [System.Net.WebRequest]::DefaultWebProxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials }
}
catch { Write-Verbose "Proxy/TLS defaults not applied: $($_.Exception.Message)" }
#endregion

#region ------------------------------------------------------------ Installer knowledge base
# Silent switches per installer technology. {0} = installer file name.
$Script:SwitchProfiles = [ordered]@{
    MSI = @{
        DisplayName = 'Windows Installer (MSI)'
        Install     = ''
        Uninstall   = 'Start-ADTMsiProcess -Action Uninstall -ProductCode ''<ProductCode>'''
        Notes       = 'PSADT adds /qn, REBOOT=ReallySuppress and verbose logging automatically. Use an MST for customisation; detection by Product Code.'
    }
    WixBurn = @{
        DisplayName = 'WiX Burn bundle (setup.exe wrapping MSIs)'
        Install     = '/quiet /norestart'
        Uninstall   = '/uninstall /quiet /norestart  (run the cached bundle from its UninstallString)'
        Notes       = 'Bundle chains several MSIs/EXEs. Detection: the bundle''s Programs-list entry, not the inner MSI. Some bundles accept /layout to extract.'
    }
    InnoSetup = @{
        DisplayName = 'Inno Setup'
        Install     = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
        Uninstall   = 'unins000.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART'
        Notes       = 'Add /LOG="<path>" for a setup log, /DIR="<path>" for the install folder, /COMPONENTS=... /TASKS=... to choose options. Uninstaller is unins000.exe in the install folder.'
    }
    NSIS = @{
        DisplayName = 'Nullsoft (NSIS)'
        Install     = '/S'
        Uninstall   = 'uninstall.exe /S  (add _?=<InstallDir> to wait for completion)'
        Notes       = '/S is case-sensitive. /D=<path> must be the LAST argument and unquoted. The uninstaller copies itself to %TEMP% and returns at once unless _?= is used.'
    }
    InstallShield = @{
        DisplayName = 'InstallShield'
        Install     = '/s /v"/qn REBOOT=ReallySuppress"'
        Uninstall   = 'Basic MSI: uninstall by Product Code. InstallScript: setup.exe /s /f1"uninstall.iss" -removeonly'
        Notes       = 'Basic MSI projects pass /v"..." to msiexec (or extract the MSI with /a or /x). InstallScript projects need a response file: record with setup.exe /r /f1"C:\temp\setup.iss", replay with /s /f1"setup.iss".'
    }
    AdvancedInstaller = @{
        DisplayName = 'Advanced Installer (EXE bootstrapper)'
        Install     = '/exenoui /qn /norestart'
        Uninstall   = 'Uninstall the embedded MSI by Product Code'
        Notes       = 'Extract the MSI with /extract "<folder>" and deploy the MSI directly when possible.'
    }
    SetupFactory = @{
        DisplayName = 'Setup Factory (Indigo Rose)'
        Install     = '/S'
        Uninstall   = '"%ProgramFiles%\<App>\uninstall\uninstall.exe" /S  (check the UninstallString)'
        Notes       = 'Some builds also need /NOINIT. Silent behaviour depends on how the vendor built the setup - always test.'
    }
    InstallAnywhere = @{
        DisplayName = 'InstallAnywhere (Java-based)'
        Install     = '-i silent'
        Uninstall   = '"<InstallDir>\Uninstall_<App>\Uninstall <App>.exe" -i silent'
        Notes       = 'Answers go in a properties file: -i silent -f "installer.properties". Record one with -r "installer.properties". Bundled JRE: allow time; known to hang if a previous uninstall left files.'
    }
    Squirrel = @{
        DisplayName = 'Squirrel / Electron (per-user)'
        Install     = '--silent'
        Uninstall   = '"%LocalAppData%\<App>\Update.exe" --uninstall -s'
        Notes       = 'Installs per user into %LocalAppData% - deploy in USER context, or look for a vendor "machine-wide" MSI instead.'
    }
    Wise = @{
        DisplayName = 'Wise Installer'
        Install     = '/s'
        Uninstall   = 'Check the UninstallString (unwise.exe /s <log>)'
        Notes       = 'Legacy technology - repackaging to MSI may be more reliable.'
    }
    SevenZipSfx = @{
        DisplayName = '7-Zip self-extracting archive'
        Install     = '-y -o"<folder>"  (extract only)'
        Uninstall   = 'n/a (extraction)'
        Notes       = 'Extract the payload and deploy what is inside (often an MSI or setup.exe).'
    }
    MSIX = @{
        DisplayName = 'MSIX / APPX package'
        Install     = 'Add-AppxProvisionedPackage -Online -PackagePath <file> -SkipLicense'
        Uninstall   = 'Remove-AppxProvisionedPackage -Online -PackageName <name>  + Remove-AppxPackage -AllUsers'
        Notes       = 'Provision in SYSTEM context so every user gets it; per-user registration happens at logon.'
    }
    Unknown = @{
        DisplayName = 'Unknown EXE'
        Install     = '/S   or   /quiet /norestart   or   /silent  (try setup.exe /? first)'
        Uninstall   = 'Check the UninstallString / QuietUninstallString in the Programs list'
        Notes       = 'Run "setup.exe /?" or "-help", check the vendor documentation, or look the app up on the WinGet tab.'
    }
}

# WinGet InstallerType -> our profile names
$Script:WingetTypeMap = @{
    msi = 'MSI'; wix = 'MSI'; burn = 'WixBurn'; inno = 'InnoSetup'; nullsoft = 'NSIS'
    msix = 'MSIX'; appx = 'MSIX'; exe = 'Unknown'; zip = 'Unknown'; portable = 'Unknown'
}

# Exit codes packagers meet most often.
$Script:ExitCodes = @{
    0     = 'Success.'
    1602  = 'User cancelled - with PSADT this is the DEFERRAL code (user chose "Defer"). Map it to "Retry" in Intune.'
    1603  = 'Fatal error during installation. Check the MSI verbose log for "Return value 3".'
    1605  = 'This action is only valid for products that are currently installed (uninstall of a product that is not there).'
    1612  = 'The installation source for this product is not available (missing cached MSI).'
    1618  = 'Another installation is already in progress (msiexec busy). Intune retries automatically.'
    1619  = 'The installation package could not be opened (wrong path, blocked file, or no access).'
    1620  = 'The installation package could not be opened - not a valid Windows Installer package.'
    1625  = 'Installation prohibited by system policy.'
    1633  = 'This installation package is not supported on this processor type (x86/x64 mismatch).'
    1638  = 'Another version of this product is already installed.'
    1639  = 'Invalid command line argument.'
    1641  = 'Success - restart initiated (hard reboot).'
    1707  = 'Success.'
    3010  = 'Success - restart required (soft reboot).'
    60001 = 'PSADT: unhandled error in Invoke-AppDeployToolkit.ps1 - read the PSADT log for the exception.'
    60002 = 'PSADT: Start-ADTProcess could not start the process (file missing or blocked).'
    60008 = 'PSADT: the toolkit module failed to load/initialise (missing PSAppDeployToolkit folder, blocked files, or execution policy).'
    70001 = 'APT extension: detection failed.'
    70002 = 'APT extension: prerequisite missing.'
    70003 = 'APT extension: processes could not be closed.'
}
#endregion

#region ------------------------------------------------------------ Installer analysis
function Get-PKSSwitchProfile
{
    <#
    .SYNOPSIS
        Returns the silent install/uninstall knowledge for an installer technology.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Type)

    $key = if ($Script:SwitchProfiles.Contains($Type)) { $Type } elseif ($Script:WingetTypeMap.ContainsKey($Type.ToLower())) { $Script:WingetTypeMap[$Type.ToLower()] } else { 'Unknown' }
    $p = $Script:SwitchProfiles[$key]
    [pscustomobject]@{
        Type        = $key
        DisplayName = $p.DisplayName
        Install     = $p.Install
        Uninstall   = $p.Uninstall
        Notes       = $p.Notes
    }
}

function Find-PKSBytes
{
    # Searches ASCII and UTF-16LE forms of $Text in a byte buffer (Latin-1 decoding keeps 1 byte = 1 char).
    param([System.String]$Haystack, [System.String]$Text)
    if ($Haystack.IndexOf($Text, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    $wide = ($Text.ToCharArray() | ForEach-Object { [System.String]$_ + [char]0 }) -join ''
    return ($Haystack.IndexOf($wide, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Get-PKSInstallerInfo
{
    <#
    .SYNOPSIS
        Identifies an installer's technology and suggests silent switches and PSADT v4 code.

    .DESCRIPTION
        Reads the file header and the first 16 MB looking for technology fingerprints (MSI compound
        file, WiX Burn section, Inno Setup / NSIS / InstallShield / Advanced Installer / Setup Factory /
        InstallAnywhere / Squirrel / Wise / 7-Zip SFX markers). On Windows it also reads the file
        version information and, for MSI files, the Property table.

    .EXAMPLE
        Get-PKSInstallerInfo -Path C:\Sources\7z2409-x64.exe
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })][System.String]$Path)

    $file = Get-Item -LiteralPath $Path
    $ext = $file.Extension.ToLower()
    $evidence = New-Object System.Collections.Generic.List[string]

    $maxBytes = [System.Math]::Min($file.Length, 16MB)
    $buffer = New-Object byte[] $maxBytes
    $fs = [System.IO.File]::OpenRead($file.FullName)
    try { [void]$fs.Read($buffer, 0, $maxBytes) } finally { $fs.Dispose() }
    $text = [System.Text.Encoding]::GetEncoding(28591).GetString($buffer)

    $isOle = $maxBytes -ge 8 -and $buffer[0] -eq 0xD0 -and $buffer[1] -eq 0xCF -and $buffer[2] -eq 0x11 -and $buffer[3] -eq 0xE0
    $isPe = $maxBytes -ge 2 -and $buffer[0] -eq 0x4D -and $buffer[1] -eq 0x5A
    $isZip = $maxBytes -ge 2 -and $buffer[0] -eq 0x50 -and $buffer[1] -eq 0x4B

    $type = 'Unknown'
    if ($isOle -and $ext -in '.msi', '.msp', '.mst')
    {
        $type = 'MSI'; $evidence.Add("OLE compound file with $ext extension")
    }
    elseif ($isZip -and $ext -in '.msix', '.appx', '.msixbundle', '.appxbundle')
    {
        $type = 'MSIX'; $evidence.Add('ZIP container with MSIX/APPX extension')
    }
    elseif ($isPe)
    {
        $fingerprints = @(
            @{ Type = 'WixBurn';           Marks = @('.wixburn') }
            @{ Type = 'InstallShield';     Marks = @('InstallShield') }
            @{ Type = 'InnoSetup';         Marks = @('Inno Setup Setup Data', 'Inno Setup') }
            @{ Type = 'NSIS';              Marks = @('Nullsoft Install System', 'NullsoftInst', 'Nullsoft.NSIS') }
            @{ Type = 'AdvancedInstaller'; Marks = @('Advanced Installer') }
            @{ Type = 'SetupFactory';      Marks = @('Setup Factory', 'Indigo Rose') }
            @{ Type = 'InstallAnywhere';   Marks = @('InstallAnywhere', 'Zero G Software') }
            @{ Type = 'Squirrel';          Marks = @('SquirrelSetup', 'Squirrel.Windows', 'Update.exe --install') }
            @{ Type = 'Wise';              Marks = @('WiseMain', 'Wise Installation') }
            @{ Type = 'SevenZipSfx';       Marks = @('7-Zip SFX', "7z$([char]0xBC)$([char]0xAF)$([char]0x27)$([char]0x1C)") }
        )
        foreach ($fp in $fingerprints)
        {
            $hit = $fp.Marks | Where-Object { Find-PKSBytes -Haystack $text -Text $_ } | Select-Object -First 1
            if ($hit) { $type = $fp.Type; $evidence.Add("Found marker '$($hit -replace '[^\x20-\x7E]', '?')'"); break }
        }
        if ($type -eq 'Unknown') { $evidence.Add('Windows executable without a known installer fingerprint') }
    }
    else
    {
        $evidence.Add('Not a Windows executable or MSI')
    }

    # File version info (Windows only returns data for PE files)
    $vi = $null
    try { $vi = $file.VersionInfo } catch { $vi = $null }
    $msi = $null
    if ($type -eq 'MSI' -and $ext -eq '.msi' -and ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows))
    {
        try { $msi = Get-PKSMsiProperty -Path $file.FullName } catch { $evidence.Add("MSI properties unreadable: $($_.Exception.Message)") }
    }

    $prof = Get-PKSSwitchProfile -Type $type
    [pscustomobject]@{
        FileName       = $file.Name
        FullName       = $file.FullName
        SizeMB         = [System.Math]::Round($file.Length / 1MB, 1)
        Type           = $type
        TypeName       = $prof.DisplayName
        Evidence       = ($evidence -join '; ')
        CompanyName    = if ($msi) { $msi.Manufacturer } elseif ($vi) { $vi.CompanyName } else { $null }
        ProductName    = if ($msi) { $msi.ProductName } elseif ($vi) { $vi.ProductName } else { $null }
        ProductVersion = if ($msi) { $msi.ProductVersion } elseif ($vi) { $vi.ProductVersion } else { $null }
        ProductCode    = if ($msi) { $msi.ProductCode } else { $null }
        UpgradeCode    = if ($msi) { $msi.UpgradeCode } else { $null }
        InstallSwitches = $prof.Install
        UninstallHint  = $prof.Uninstall
        Notes          = $prof.Notes
        PsadtInstall   = New-PKSPsadtInstallLine -Type $type -FileName $file.Name -Switches $prof.Install
        PsadtUninstall = New-PKSPsadtUninstallLine -Type $type -ProductCode $(if ($msi) { $msi.ProductCode }) -DisplayName $(if ($msi) { $msi.ProductName } elseif ($vi -and $vi.ProductName) { $vi.ProductName })
    }
}

function Get-PKSMsiProperty
{
    <#
    .SYNOPSIS
        Reads ProductCode, ProductName, ProductVersion, Manufacturer and UpgradeCode from an MSI (Windows only).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $result = @{}
    $installer = New-Object -ComObject WindowsInstaller.Installer
    try
    {
        $db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($Path, 0))
        foreach ($prop in 'ProductCode', 'ProductName', 'ProductVersion', 'Manufacturer', 'UpgradeCode')
        {
            $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT Value FROM Property WHERE Property='$prop'"))
            $view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null) | Out-Null
            $rec = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
            if ($null -ne $rec) { $result[$prop] = $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1) }
            $view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) | Out-Null
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        }
        [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($db)
    }
    finally
    {
        [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
        [System.GC]::Collect(); [System.GC]::WaitForPendingFinalizers()
    }
    [pscustomobject]$result
}

function New-PKSPsadtInstallLine
{
    <#
    .SYNOPSIS
        Builds the PSADT v4 install line for an installer.
    #>
    [CmdletBinding()]
    param([System.String]$Type, [System.String]$FileName, [System.String]$Switches)

    $q = { param($s) "'" + ([System.String]$s).Replace("'", "''") + "'" }
    switch ($Type)
    {
        'MSI' { return "Start-ADTMsiProcess -Action Install -FilePath $(& $q $FileName)" }
        'MSIX' { return "Add-AppxProvisionedPackage -Online -PackagePath (Join-Path `$adtSession.DirFiles $(& $q $FileName)) -SkipLicense" }
        default
        {
            if ($Switches -and $Switches -notmatch '<|\(|\bor\b') { return "Start-ADTProcess -FilePath $(& $q $FileName) -ArgumentList $(& $q $Switches)" }
            return "Start-ADTProcess -FilePath $(& $q $FileName) -ArgumentList '<silent switches>'"
        }
    }
}

function Get-PKSUninstallArguments
{
    <#
    .SYNOPSIS
        Silent switches for the uninstaller of an EXE technology (used with Uninstall-ADTApplication -ApplicationType EXE).
    #>
    [CmdletBinding()]
    param([System.String]$Type)
    switch ($Type)
    {
        'InnoSetup' { return '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' }
        'NSIS' { return '/S' }
        'SetupFactory' { return '/S' }
        'WixBurn' { return '/uninstall /quiet /norestart' }
        default { return $null }
    }
}

function New-PKSPsadtUninstallLine
{
    <#
    .SYNOPSIS
        Builds the PSADT v4 uninstall line (Product Code when known, otherwise by name).
    #>
    [CmdletBinding()]
    param([System.String]$Type, [System.String]$ProductCode, [System.String]$DisplayName)

    if ($ProductCode -match '^\{?[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}?$')
    {
        return "Start-ADTMsiProcess -Action Uninstall -ProductCode '{$($ProductCode.Trim('{', '}').ToUpper())}'"
    }
    $name = if ($DisplayName) { $DisplayName.Replace("'", "''") } else { '<Display name in Programs and Features>' }
    $exeArgs = Get-PKSUninstallArguments -Type $Type
    if ($exeArgs) { return "Uninstall-ADTApplication -Name '$name' -NameMatch Contains -ApplicationType EXE -ArgumentList '$exeArgs'" }
    return "Uninstall-ADTApplication -Name '$name' -NameMatch Contains"
}
#endregion

#region ------------------------------------------------------------ WinGet catalogue
function ConvertFrom-PKSYaml
{
    <#
    .SYNOPSIS
        Minimal YAML reader for WinGet manifests (maps, lists, nested maps, block scalars, quoted strings).
        Not a general YAML parser - just enough for microsoft/winget-pkgs manifests, with no dependency.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true, ValueFromPipeline = $true)][AllowEmptyString()][System.String]$Yaml)

    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($l in ($Yaml -split "`r?`n")) { $lines.Add($l.TrimEnd()) }
    $state = @{ Lines = $lines; Index = 0 }
    Skip-PKSYamlBlank $state
    if ($state.Index -ge $lines.Count) { return [ordered]@{} }
    $indent = Get-PKSYamlIndent $lines[$state.Index]
    return (Read-PKSYamlNode $state $indent)
}

function Get-PKSYamlIndent([System.String]$Line) { return ($Line.Length - $Line.TrimStart(' ').Length) }

function Skip-PKSYamlBlank($State)
{
    while ($State.Index -lt $State.Lines.Count)
    {
        $t = $State.Lines[$State.Index].Trim()
        if ($t -eq '' -or $t.StartsWith('#') -or $t -eq '---') { $State.Index++ } else { break }
    }
}

function ConvertFrom-PKSYamlScalar([System.String]$Value)
{
    $v = $Value.Trim()
    if ($v -match "^'(.*)'$") { return $Matches[1].Replace("''", "'") }
    if ($v -match '^"(.*)"$') { return $Matches[1].Replace('\"', '"').Replace('\\', '\') }
    # strip trailing comment
    $v = $v -replace '\s+#.*$', ''
    return $v
}

function Read-PKSYamlNode($State, [int]$Indent)
{
    Skip-PKSYamlBlank $State
    if ($State.Index -ge $State.Lines.Count) { return $null }
    $line = $State.Lines[$State.Index]
    if ($line.TrimStart().StartsWith('- ') -or $line.Trim() -eq '-') { return , (Read-PKSYamlList $State $Indent) }
    return (Read-PKSYamlMap $State $Indent)
}

function Read-PKSYamlMap($State, [int]$Indent)
{
    $map = [ordered]@{}
    while ($true)
    {
        Skip-PKSYamlBlank $State
        if ($State.Index -ge $State.Lines.Count) { break }
        $line = $State.Lines[$State.Index]
        $ind = Get-PKSYamlIndent $line
        if ($ind -lt $Indent) { break }
        if ($ind -gt $Indent) { $State.Index++; continue }   # tolerate stray indentation
        $t = $line.Trim()
        if ($t.StartsWith('- ')) { break }
        if ($t -notmatch '^([^:]+?):(\s+(.*)|)$') { $State.Index++; continue }
        $key = ConvertFrom-PKSYamlScalar $Matches[1]
        $rest = if ($Matches[3]) { $Matches[3].Trim() } else { '' }
        $State.Index++
        if ($rest -match '^[|>][-+]?$')
        {
            $map[$key] = Read-PKSYamlBlockScalar $State $Indent ($rest.StartsWith('>'))
        }
        elseif ($rest -ne '')
        {
            $map[$key] = ConvertFrom-PKSYamlScalar $rest
        }
        else
        {
            Skip-PKSYamlBlank $State
            if ($State.Index -ge $State.Lines.Count) { $map[$key] = $null; break }
            $next = $State.Lines[$State.Index]
            $nInd = Get-PKSYamlIndent $next
            if ($nInd -gt $Indent -or ($nInd -eq $Indent -and $next.TrimStart().StartsWith('- ')))
            {
                $map[$key] = Read-PKSYamlNode $State $nInd
            }
            else { $map[$key] = $null }
        }
    }
    return $map
}

function Read-PKSYamlList($State, [int]$Indent)
{
    $list = New-Object System.Collections.Generic.List[object]
    while ($true)
    {
        Skip-PKSYamlBlank $State
        if ($State.Index -ge $State.Lines.Count) { break }
        $line = $State.Lines[$State.Index]
        $ind = Get-PKSYamlIndent $line
        $t = $line.Trim()
        if ($ind -ne $Indent -or -not ($t.StartsWith('- ') -or $t -eq '-')) { break }
        $content = if ($t.Length -gt 2) { $t.Substring(2) } else { '' }
        if ($content -match '^[^''"][^:]*:(\s|$)')
        {
            # list item is a map: rewrite "- key: v" as "  key: v" and read the map at indent+2
            $State.Lines[$State.Index] = (' ' * ($Indent + 2)) + $content
            $list.Add((Read-PKSYamlMap $State ($Indent + 2)))
        }
        else
        {
            $State.Index++
            $list.Add((ConvertFrom-PKSYamlScalar $content))
        }
    }
    return $list.ToArray()
}

function Read-PKSYamlBlockScalar($State, [int]$ParentIndent, [bool]$Folded)
{
    $parts = New-Object System.Collections.Generic.List[string]
    $blockIndent = -1
    while ($State.Index -lt $State.Lines.Count)
    {
        $line = $State.Lines[$State.Index]
        if ($line.Trim() -eq '') { $parts.Add(''); $State.Index++; continue }
        $ind = Get-PKSYamlIndent $line
        if ($ind -le $ParentIndent) { break }
        if ($blockIndent -lt 0) { $blockIndent = $ind }
        $parts.Add($line.Substring([System.Math]::Min($blockIndent, $ind)))
        $State.Index++
    }
    while ($parts.Count -gt 0 -and $parts[$parts.Count - 1] -eq '') { $parts.RemoveAt($parts.Count - 1) }
    if ($Folded) { return ($parts -join ' ') }
    return ($parts -join "`n")
}

function Get-PKSWingetManifestUrl
{
    <#
    .SYNOPSIS
        Builds the raw GitHub URL of a WinGet manifest folder: manifests/<first letter>/<Publisher>/<Name>/<Version>/
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Id, [Parameter(Mandatory = $true)][System.String]$Version)

    $first = $Id.Substring(0, 1).ToLower()
    $path = $Id -replace '\.', '/'
    return "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/$first/$path/$Version/"
}

function Get-PKSWingetLatestVersion
{
    <#
    .SYNOPSIS
        Latest version of a WinGet package: WinGet PowerShell module, then winget.exe, then the GitHub API.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Id)

    if (Get-Command -Name Find-WinGetPackage -ErrorAction SilentlyContinue)
    {
        try
        {
            $p = Find-WinGetPackage -Id $Id -MatchOption Equals -Source winget -ErrorAction Stop | Select-Object -First 1
            if ($p) { return [System.String]$p.Version }
        }
        catch { Write-Verbose "Find-WinGetPackage failed: $($_.Exception.Message)" }
    }
    if (Get-Command -Name winget.exe -ErrorAction SilentlyContinue)
    {
        $out = & winget.exe show --id $Id --exact --source winget --accept-source-agreements --disable-interactivity 2>$null
        # "Version: 24.09" (EN) / "Version : 24.09" (FR) - the label is "Version" in both
        $line = $out | Where-Object { $_ -match '^\s*Version\s*:\s*(\S+)' } | Select-Object -First 1
        if ($line -and $line -match '^\s*Version\s*:\s*(\S+)') { return $Matches[1] }
    }
    $first = $Id.Substring(0, 1).ToLower()
    $api = "https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/$first/$($Id -replace '\.', '/')"
    $items = Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent' = 'PackagerStudio' } -UseBasicParsing
    $versions = @($items | Where-Object { $_.type -eq 'dir' } | ForEach-Object { $_.name })
    return (Select-PKSLatestVersion -Versions $versions)
}

function ConvertTo-PKSVersionKey
{
    # "24.09" -> "000000000024.000000000009.000000000000.000000000000" (missing parts = 0, so 24.09 == 24.9.0)
    param([System.String]$Version)
    $nums = @([regex]::Matches([System.String]$Version, '\d+') | Select-Object -First 4 | ForEach-Object { [System.Int64]$_.Value })
    if ($nums.Count -eq 0) { return $null }
    while ($nums.Count -lt 4) { $nums += 0 }
    return (($nums | ForEach-Object { $_.ToString('D12') }) -join '.')
}

function Compare-PKSVersion
{
    <#
    .SYNOPSIS
        Compares two version strings numerically: -1 (A older), 0 (same), 1 (A newer). Text that holds no number sorts lowest.
    #>
    [CmdletBinding()]
    param([System.String]$A, [System.String]$B)
    $ka = ConvertTo-PKSVersionKey $A; $kb = ConvertTo-PKSVersionKey $B
    if ($ka -eq $kb) { return 0 }
    if ($null -eq $ka) { return -1 }
    if ($null -eq $kb) { return 1 }
    if ([System.String]::CompareOrdinal($ka, $kb) -gt 0) { return 1 }
    return -1
}

function Select-PKSLatestVersion
{
    <#
    .SYNOPSIS
        Picks the highest version from a list of version strings (numeric-aware, ignores non-numeric folders).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][System.String[]]$Versions)

    $parsed = foreach ($v in $Versions)
    {
        $k = ConvertTo-PKSVersionKey $v
        if ($k) { [pscustomobject]@{ Text = $v; Key = $k } }
    }
    $best = @($parsed) | Sort-Object Key -Descending | Select-Object -First 1
    if ($best) { return $best.Text }
    return $null
}

function Get-PKSWingetManifest
{
    <#
    .SYNOPSIS
        Downloads and parses the WinGet manifests of a package (latest version by default).

    .OUTPUTS
        Object with Id, Version, Name, Publisher, Description, Homepage, License, Installers (each with
        Architecture, Scope, Type, Url, Sha256, Silent switches, ProductCode, UpgradeCode, DisplayName).

    .EXAMPLE
        Get-PKSWingetManifest -Id '7zip.7zip'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$Id,
        [System.String]$Version,
        # For tests/offline use: already-downloaded manifest text
        [System.String]$InstallerYaml,
        [System.String]$LocaleYaml
    )

    if (-not $InstallerYaml)
    {
        if (-not $Version) { $Version = Get-PKSWingetLatestVersion -Id $Id }
        if (-not $Version) { throw "No version found for WinGet package '$Id'." }
        $base = Get-PKSWingetManifestUrl -Id $Id -Version $Version
        $InstallerYaml = Invoke-PKSWebText "$base$Id.installer.yaml"
        foreach ($loc in 'en-US', 'fr-FR', 'en-GB')
        {
            try { $LocaleYaml = Invoke-PKSWebText "$base$Id.locale.$loc.yaml"; break } catch { $LocaleYaml = $null }
        }
    }

    $inst = ConvertFrom-PKSYaml -Yaml $InstallerYaml
    $loc = if ($LocaleYaml) { ConvertFrom-PKSYaml -Yaml $LocaleYaml } else { @{} }
    $topSwitches = $inst['InstallerSwitches']

    $installers = foreach ($i in @($inst['Installers']))
    {
        if (-not $i) { continue }
        $sw = if ($i['InstallerSwitches']) { $i['InstallerSwitches'] } else { $topSwitches }
        $type = if ($i['InstallerType']) { $i['InstallerType'] } else { $inst['InstallerType'] }
        $nested = if ($i['NestedInstallerType']) { $i['NestedInstallerType'] } else { $inst['NestedInstallerType'] }
        $arp = @($i['AppsAndFeaturesEntries'])[0]
        [pscustomobject]@{
            Architecture = $i['Architecture']
            Scope        = if ($i['Scope']) { $i['Scope'] } else { $inst['Scope'] }
            Type         = $type
            NestedType   = $nested
            Url          = $i['InstallerUrl']
            Sha256       = $i['InstallerSha256']
            Silent       = if ($sw) { $sw['Silent'] } else { $null }
            SilentWithProgress = if ($sw) { $sw['SilentWithProgress'] } else { $null }
            Custom       = if ($sw) { $sw['Custom'] } else { $null }
            ProductCode  = if ($i['ProductCode']) { $i['ProductCode'] } elseif ($arp) { $arp['ProductCode'] } else { $null }
            UpgradeCode  = if ($arp) { $arp['UpgradeCode'] } else { $null }
            DisplayName  = if ($arp) { $arp['DisplayName'] } else { $null }
        }
    }

    [pscustomobject]@{
        Id          = $inst['PackageIdentifier']
        Version     = $inst['PackageVersion']
        Name        = $loc['PackageName']
        Publisher   = $loc['Publisher']
        Description = if ($loc['Description']) { $loc['Description'] } else { $loc['ShortDescription'] }
        ShortDescription = $loc['ShortDescription']
        Homepage    = if ($loc['PackageUrl']) { $loc['PackageUrl'] } else { $loc['PublisherUrl'] }
        License     = $loc['License']
        ReleaseDate = $inst['ReleaseDate']
        ReleaseNotesUrl = $loc['ReleaseNotesUrl']
        Installers  = @($installers)
    }
}

function Find-PKSWingetPackage
{
    <#
    .SYNOPSIS
        Searches the WinGet catalogue by name (WinGet PowerShell module or winget.exe on the packager's PC).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Query)

    if (Get-Command -Name Find-WinGetPackage -ErrorAction SilentlyContinue)
    {
        return @(Find-WinGetPackage -Query $Query -Source winget -ErrorAction Stop | Select-Object -First 30 |
                ForEach-Object { [pscustomobject]@{ Name = $_.Name; Id = $_.Id; Version = [System.String]$_.Version } })
    }
    if (-not (Get-Command -Name winget.exe -ErrorAction SilentlyContinue)) { throw 'WinGet is not available on this computer (install "App Installer" from the Microsoft Store or the Microsoft.WinGet.Client module).' }
    $out = & winget.exe search --query $Query --source winget --accept-source-agreements --disable-interactivity 2>$null
    return @(ConvertFrom-PKSWingetTable -Lines $out)
}

function ConvertFrom-PKSWingetTable
{
    <#
    .SYNOPSIS
        Parses the table printed by "winget search" (any display language: columns are found from the dashed line).
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][System.String[]]$Lines)

    $sep = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match '^-{10,}\s*$') { $sep = $i; break } }
    if ($sep -lt 1) { return @() }
    $header = $Lines[$sep - 1]
    $starts = @([regex]::Matches($header, '(?<=^|\s)\S') | ForEach-Object { $_.Index })
    if ($starts.Count -lt 3) { return @() }
    foreach ($l in $Lines[($sep + 1)..($Lines.Count - 1)])
    {
        if (-not $l.Trim()) { continue }
        $cell = {
            param($n)
            if ($starts[$n] -ge $l.Length) { return '' }
            $end = if ($n + 1 -lt $starts.Count) { [System.Math]::Min($starts[$n + 1], $l.Length) } else { $l.Length }
            $l.Substring($starts[$n], $end - $starts[$n]).Trim()
        }
        [pscustomobject]@{ Name = (& $cell 0); Id = (& $cell 1); Version = (& $cell 2) }
    }
}

function Invoke-PKSWebText([System.String]$Uri)
{
    $r = Invoke-WebRequest -Uri $Uri -UseBasicParsing -Headers @{ 'User-Agent' = 'PackagerStudio' }
    if ($r.Content -is [byte[]]) { return [System.Text.Encoding]::UTF8.GetString($r.Content) }
    return [System.String]$r.Content
}

function Get-PKSPackagingAdvice
{
    <#
    .SYNOPSIS
        Turns a WinGet manifest into packaging advice: best installer, PSADT lines, context, warnings.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [System.String]$Architecture = 'x64'
    )

    $all = @($Manifest.Installers)
    # Prefer: requested arch + machine scope + MSI/WiX, then any machine-scope, then anything
    $ranked = $all | Sort-Object -Descending -Property `
        @{ Expression = { $_.Architecture -eq $Architecture } },
        @{ Expression = { $_.Scope -ne 'user' } },
        @{ Expression = { $_.Type -in 'msi', 'wix' } }
    $best = @($ranked)[0]
    $warnings = New-Object System.Collections.Generic.List[string]
    if (-not $best) { return [pscustomobject]@{ Installer = $null; Warnings = @('No installer in the manifest.') } }

    $prof = Get-PKSSwitchProfile -Type $(if ($best.Type -eq 'exe' -and $best.NestedType) { $best.NestedType } else { $best.Type })
    $silent = if ($best.Silent) { $best.Silent } elseif ($best.Type -in 'msi', 'wix') { '/qn (added automatically by PSADT)' } else { $prof.Install }
    $fileName = if ($best.Url) { [System.Uri]::UnescapeDataString(($best.Url -split '[/?]')[-1]) } else { 'setup.exe' }
    if ($fileName -notmatch '\.\w{2,5}$') { $fileName += $(if ($best.Type -in 'msi', 'wix') { '.msi' } else { '.exe' }) }
    if ($best.Scope -eq 'user') { $warnings.Add('This installer is PER-USER: deploy in User context, or look for a machine-wide installer.') }
    if ($best.Architecture -ne $Architecture) { $warnings.Add("No $Architecture installer - using $($best.Architecture).") }
    if (-not $best.Silent -and $best.Type -eq 'exe') { $warnings.Add('The manifest gives no silent switch for this EXE - the suggested switch is a guess; test it.') }
    if ($best.Custom) { $warnings.Add("The manifest adds custom switches: $($best.Custom)") }

    $type = if ($best.Type -in 'msi', 'wix') { 'MSI' } else { $prof.Type }
    [pscustomobject]@{
        Installer      = $best
        FileName       = $fileName
        Context        = if ($best.Scope -eq 'user') { 'User' } else { 'System' }
        SilentSwitches = $silent
        PsadtInstall   = if ($type -eq 'MSI') { New-PKSPsadtInstallLine -Type MSI -FileName $fileName } else { New-PKSPsadtInstallLine -Type $type -FileName $fileName -Switches ($silent + $(if ($best.Custom) { " $($best.Custom)" })) }
        PsadtUninstall = New-PKSPsadtUninstallLine -Type $type -ProductCode $best.ProductCode -DisplayName $(if ($best.DisplayName) { $best.DisplayName } else { $Manifest.Name })
        Detection      = if ($best.ProductCode -match '^\{') { "MSI Product Code $($best.ProductCode)" } else { "Programs list name like '$(if ($best.DisplayName) { $best.DisplayName } else { $Manifest.Name })*' version >= $($Manifest.Version)" }
        Notes          = $prof.Notes
        Warnings       = $warnings.ToArray()
    }
}
#endregion

#region ------------------------------------------------------------ App research (free sources, no AI)
function ConvertFrom-PKSChocolateyFeed
{
    <#
    .SYNOPSIS
        Parses a Chocolatey community (NuGet v2 / OData Atom) feed. Reads elements by local name, so namespace prefixes do not matter.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][System.String]$Xml)

    if (-not $Xml.Trim()) { return @() }
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($Xml)
    foreach ($entry in $doc.SelectNodes("//*[local-name()='entry']"))
    {
        $props = $entry.SelectSingleNode("*[local-name()='properties']")
        $get = {
            param($name)
            $n = if ($props) { $props.SelectSingleNode("*[local-name()='$name']") } else { $null }
            if ($n -and $n.InnerText) { return $n.InnerText.Trim() }
            $n = $entry.SelectSingleNode("*[local-name()='$($name.ToLower())']")
            if ($n) { return $n.InnerText.Trim() }
            return $null
        }
        $id = & $get 'Id'
        if (-not $id) { $id = & $get 'Title' }
        [pscustomobject]@{
            Id          = $id
            Title       = $(if (& $get 'Title') { & $get 'Title' } else { $id })
            Version     = & $get 'Version'
            Summary     = & $get 'Summary'
            Description = & $get 'Description'
            ProjectUrl  = & $get 'ProjectUrl'
            Published   = & $get 'Published'
            Tags        = & $get 'Tags'
        }
    }
}

function Get-PKSChocolateyPackage
{
    <#
    .SYNOPSIS
        Searches the free Chocolatey community repository (latest versions only).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Query, [int]$Top = 5)

    $term = [System.Uri]::EscapeDataString($Query.Replace("'", "''"))
    $uri = "https://community.chocolatey.org/api/v2/Search()?`$filter=IsLatestVersion&searchTerm='$term'&targetFramework=''&includePrerelease=false&`$top=$Top"
    return @(ConvertFrom-PKSChocolateyFeed -Xml (Invoke-PKSWebText $uri))
}

function Get-PKSGitHubRepoFromUrl
{
    <#
    .SYNOPSIS
        Finds "owner/repo" in the first GitHub URL of a list (homepage, release notes, download links).
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][AllowNull()][System.String[]]$Url)

    foreach ($u in @($Url))
    {
        if ($u -match 'github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)')
        {
            $repo = $Matches[2] -replace '\.git$', ''
            if ($Matches[1] -notin 'orgs', 'sponsors', 'apps', 'features', 'topics') { return "$($Matches[1])/$repo" }
        }
    }
    return $null
}

function ConvertFrom-PKSGitHubRelease
{
    <#
    .SYNOPSIS
        Turns a GitHub "latest release" JSON object into a version record (tag "v1.2.3" -> "1.2.3").
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Release)

    $tag = [System.String]$Release.tag_name
    $version = if ($tag -match '(\d+(\.\d+)+)') { $Matches[1] } else { $tag }
    [pscustomobject]@{
        Version   = $version
        Tag       = $tag
        Name      = $Release.name
        Published = $Release.published_at
        Url       = $Release.html_url
        Assets    = @($Release.assets | ForEach-Object { $_.name })
        Downloads = @($Release.assets | ForEach-Object { $_.browser_download_url })
    }
}

function Get-PKSGitHubLatestRelease
{
    <#
    .SYNOPSIS
        Latest published (non-prerelease) release of a GitHub repository, through the free public API.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Repo)

    $r = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'PackagerStudio'; Accept = 'application/vnd.github+json' } -UseBasicParsing
    return (ConvertFrom-PKSGitHubRelease -Release $r)
}

function Get-PKSEvergreenLatest
{
    <#
    .SYNOPSIS
        Latest version straight from the vendor, through the free Evergreen module (if installed).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Query, [System.String]$Architecture = 'x64')

    if (-not (Get-Command -Name Get-EvergreenApp -ErrorAction SilentlyContinue))
    {
        if (Get-Module -ListAvailable -Name Evergreen) { Import-Module Evergreen -ErrorAction Stop }
        else { throw 'Evergreen is not installed (free module - use "Install Evergreen" in Packager Studio).' }
    }
    $compact = ($Query -replace '[^A-Za-z0-9]', '')
    $app = @(Find-EvergreenApp -Name $compact -ErrorAction SilentlyContinue) + @(Find-EvergreenApp -Name $Query -ErrorAction SilentlyContinue) |
        Where-Object { $_ } | Select-Object -First 1
    if (-not $app) { throw "No Evergreen app matches '$Query'." }
    $items = @(Get-EvergreenApp -Name $app.Name -ErrorAction Stop)
    $pick = @($items | Where-Object { $_.PSObject.Properties['Architecture'] -and $_.Architecture -eq $Architecture }) + $items | Select-Object -First 1
    [pscustomobject]@{
        App     = $app.Name
        Version = [System.String]$pick.Version
        Url     = if ($pick.PSObject.Properties['URI']) { $pick.URI } else { $null }
        Type    = if ($pick.PSObject.Properties['Type']) { $pick.Type } else { $null }
        Link    = if ($app.PSObject.Properties['Link']) { $app.Link } else { $null }
    }
}

function Invoke-PKSAppResearch
{
    <#
    .SYNOPSIS
        Looks an application up in every free source and reports the newest version found.

    .DESCRIPTION
        Sources: WinGet catalogue (manifest already read), Evergreen (vendor sites), Chocolatey community,
        GitHub releases (when the app is hosted on GitHub). Each source is independent: one failing never
        stops the others. -Providers lets tests replace the network calls.

    .EXAMPLE
        Invoke-PKSAppResearch -Name '7-Zip' -Manifest (Get-PKSWingetManifest -Id 7zip.7zip)
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$Name,
        $Manifest,
        [System.String]$Architecture = 'x64',
        [hashtable]$Providers
    )

    $p = @{
        Evergreen  = { param($n, $arch) Get-PKSEvergreenLatest -Query $n -Architecture $arch }
        Chocolatey = { param($n) Get-PKSChocolateyPackage -Query $n -Top 5 }
        GitHub     = { param($repo) Get-PKSGitHubLatestRelease -Repo $repo }
    }
    if ($Providers) { foreach ($k in $Providers.Keys) { $p[$k] = $Providers[$k] } }

    $rows = New-Object System.Collections.Generic.List[object]
    $chocoDescriptions = New-Object System.Collections.Generic.List[string]
    $wingetDescription = $null
    $homepage = $null

    # WinGet (already read by the caller)
    if ($Manifest)
    {
        $rows.Add([pscustomobject]@{ Source = 'WinGet (Microsoft)'; Version = [System.String]$Manifest.Version; Status = 'OK'; Details = $Manifest.ShortDescription; Link = $Manifest.Homepage })
        $wingetDescription = $Manifest.Description
        $homepage = $Manifest.Homepage
    }
    else
    {
        $rows.Add([pscustomobject]@{ Source = 'WinGet (Microsoft)'; Version = ''; Status = 'Not searched'; Details = 'Select an app in the WinGet results'; Link = $null })
    }

    # Evergreen (vendor sites)
    try
    {
        $e = & $p.Evergreen $Name $Architecture
        $rows.Add([pscustomobject]@{ Source = 'Vendor site (Evergreen)'; Version = [System.String]$e.Version; Status = 'OK'; Details = "Evergreen app '$($e.App)' $($e.Type)".Trim(); Link = $(if ($e.Url) { $e.Url } else { $e.Link }) })
    }
    catch { $rows.Add([pscustomobject]@{ Source = 'Vendor site (Evergreen)'; Version = ''; Status = 'Not found'; Details = $_.Exception.Message; Link = $null }) }

    # Chocolatey community - only packages of the SAME app (7zip, 7zip.install, 7zip.portable), never look-alikes (easy7zip)
    try
    {
        $c = @(& $p.Chocolatey $Name)
        $compact = ($Name -replace '[^A-Za-z0-9]', '').ToLower()
        $sameApp = @($c | Where-Object {
                $idBase = ((([System.String]$_.Id).ToLower() -split '\.')[0]) -replace '[^a-z0-9]', ''
                $titleBase = (([System.String]$_.Title).ToLower() -replace '\(.*?\)', '') -replace '[^a-z0-9]', ''
                $idBase -eq $compact -or $titleBase -eq $compact
            })
        $best = @($sameApp | Sort-Object { ([System.String]$_.Id).Length }) | Select-Object -First 1
        if ($best)
        {
            $rows.Add([pscustomobject]@{ Source = 'Chocolatey community'; Version = [System.String]$best.Version; Status = 'OK'; Details = "$($best.Title) ($($best.Id)) - $($best.Summary)"; Link = "https://community.chocolatey.org/packages/$($best.Id)" })
            foreach ($d in @($sameApp | Where-Object { $_.Description } | ForEach-Object { $_.Description })) { $chocoDescriptions.Add($d) }
            if (-not $homepage) { $homepage = $best.ProjectUrl }
        }
        else
        {
            $closest = @($c | Select-Object -First 3 | ForEach-Object { $_.Id }) -join ', '
            $rows.Add([pscustomobject]@{ Source = 'Chocolatey community'; Version = ''; Status = 'Not found'; Details = "No package for '$Name'$(if ($closest) { " (similar: $closest)" })"; Link = $null })
        }
    }
    catch { $rows.Add([pscustomobject]@{ Source = 'Chocolatey community'; Version = ''; Status = 'Error'; Details = $_.Exception.Message; Link = $null }) }

    # GitHub releases (only when a GitHub URL is known)
    $urls = @()
    if ($Manifest) { $urls += @($Manifest.Homepage, $Manifest.ReleaseNotesUrl) + @($Manifest.Installers | ForEach-Object { $_.Url }) }
    if ($homepage) { $urls += $homepage }
    $repo = Get-PKSGitHubRepoFromUrl -Url ($urls | Where-Object { $_ })
    if ($repo)
    {
        try
        {
            $g = & $p.GitHub $repo
            $rows.Add([pscustomobject]@{ Source = 'GitHub releases'; Version = [System.String]$g.Version; Status = 'OK'; Details = "$repo - $($g.Name) ($($g.Published))"; Link = $g.Url })
        }
        catch { $rows.Add([pscustomobject]@{ Source = 'GitHub releases'; Version = ''; Status = 'Error'; Details = $_.Exception.Message; Link = $null }) }
    }

    $withVersion = @($rows | Where-Object { $_.Version })
    $latest = Select-PKSLatestVersion -Versions @($withVersion | ForEach-Object { $_.Version })
    $latestSources = @($withVersion | Where-Object { (Compare-PKSVersion $_.Version $latest) -eq 0 } | ForEach-Object { $_.Source })
    $wingetBehind = $Manifest -and $latest -and ((Compare-PKSVersion $Manifest.Version $latest) -lt 0)

    [pscustomobject]@{
        Name          = $Name
        Latest        = $latest
        LatestSources = $latestSources
        WingetBehind  = [bool]$wingetBehind
        # WinGet first; a Chocolatey description of the same app only when WinGet has little or nothing
        Description   = $(if ($wingetDescription -and $wingetDescription.Length -ge 80) { $wingetDescription } elseif ($chocoDescriptions.Count) { @($chocoDescriptions | Sort-Object Length -Descending)[0] } else { $wingetDescription })
        Homepage      = $homepage
        Results       = $rows.ToArray()
    }
}
#endregion

function New-PKSPackageSpec
{
    <#
    .SYNOPSIS
        Builds the spec that pre-fills the package wizard from a WinGet manifest, its packaging advice and the downloaded installer.

    .OUTPUTS
        Object with Vendor, AppName, Version, Architecture, Context, SourceFolder, InstallType, InstallFile, InstallArgs,
        DetectionType/Value/Version, UninstallType/Value/Args - the fields of New-ADTPackage-GUI.ps1 -PrefillFile.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)]$Advice,
        [Parameter(Mandatory = $true)][System.String]$InstallerPath,
        [System.String]$Architecture = 'x64'
    )

    $i = $Advice.Installer
    $isMsi = $i.Type -in 'msi', 'wix' -or $InstallerPath -match '\.msi$'
    $guid = '^\{?[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}?$'
    $hasProductCode = [System.String]$i.ProductCode -match $guid
    $displayName = if ($i.DisplayName) { ($i.DisplayName -replace '\s+v?\d[\d\.]*.*$', '').Trim() } else { $Manifest.Name }
    if (-not $displayName) { $displayName = $Manifest.Name }
    $profileType = if ($isMsi) { 'MSI' } else { (Get-PKSSwitchProfile -Type $(if ($i.Type -eq 'exe' -and $i.NestedType) { $i.NestedType } else { $i.Type })).Type }

    [pscustomobject]@{
        Source           = 'Packager Studio'
        WinGetId         = [System.String]$Manifest.Id
        Vendor           = [System.String]$Manifest.Publisher
        AppName          = [System.String]$Manifest.Name
        Version          = [System.String]$Manifest.Version
        Architecture     = $(if ($i.Architecture -in 'x64', 'x86', 'arm64') { @{ x64 = 'x64'; x86 = 'x86'; arm64 = 'ARM64' }[$i.Architecture] } else { $Architecture })
        Context          = $Advice.Context
        SourceFolder     = (Split-Path -Path $InstallerPath -Parent)
        InstallType      = $(if ($isMsi) { 'MSI' } else { 'EXE' })
        InstallFile      = (Split-Path -Path $InstallerPath -Leaf)
        InstallArgs      = $(if ($isMsi) { '' } elseif ($Advice.SilentSwitches -and $Advice.SilentSwitches -notmatch '<|\bor\b') { (@($Advice.SilentSwitches, $i.Custom) | Where-Object { $_ }) -join ' ' } else { '' })
        DetectionType    = $(if ($hasProductCode) { 'MSI' } else { 'Name' })
        DetectionValue   = $(if ($hasProductCode) { $i.ProductCode } else { "$displayName*" })
        DetectionVersion = $(if ($hasProductCode) { '' } else { [System.String]$Manifest.Version })
        UninstallType    = $(if ($hasProductCode) { 'MSI' } else { 'Name' })
        UninstallValue   = $(if ($hasProductCode) { $i.ProductCode } else { $displayName })
        UninstallArgs    = $(if ($hasProductCode) { '' } else { $u = Get-PKSUninstallArguments -Type $profileType; if ($u) { $u } elseif ($i.Silent) { [System.String]$i.Silent } else { '' } })
    }
}

#region ------------------------------------------------------------ Package quality check & review sheet
function Get-PKSPackageInfo
{
    <#
    .SYNOPSIS
        Reads a package folder (Vendor_App_Version_Arch_Lang_R#): Package.json if present, else the deployment script.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $meta = $null
    $json = Join-Path $Path 'Package.json'
    if (Test-Path -LiteralPath $json) { try { $meta = Get-Content -LiteralPath $json -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $meta = $null } }
    $script = Join-Path (Join-Path $Path 'Source') 'Invoke-AppDeployToolkit.ps1'
    $text = if (Test-Path -LiteralPath $script) { [System.IO.File]::ReadAllText($script) } else { '' }
    $read = { param($n) if ($text -match "(?m)^\s*$n\s*=\s*'([^']*)'") { $Matches[1] } else { '' } }
    $name = Split-Path -Path $Path -Leaf
    $parts = $name -split '_'
    $pick = { param($m, $s) if ($meta -and $meta.PSObject.Properties[$m] -and $meta.$m) { [System.String]$meta.$m } else { $s } }

    [pscustomobject]@{
        PackageName  = $name
        Path         = $Path
        Vendor       = & $pick 'Vendor' (& $read 'AppVendor')
        AppName      = & $pick 'AppName' (& $read 'AppName')
        Version      = & $pick 'Version' (& $read 'AppVersion')
        Architecture = & $pick 'Architecture' $(if ($parts.Count -ge 6) { $parts[-3] } else { & $read 'AppArch' })
        Language     = & $pick 'Language' $(if ($parts.Count -ge 6) { $parts[-2] } else { & $read 'AppLang' })
        Revision     = & $pick 'Revision' $(if ($parts.Count -ge 6) { $parts[-1] } else { '' })
        Author       = & $pick 'Author' (& $read 'AppScriptAuthor')
        Created      = & $pick 'Created' $(if (Test-Path -LiteralPath $script) { (Get-Item -LiteralPath $script).LastWriteTime.ToString('yyyy-MM-dd HH:mm') } else { '' })
        Context      = & $pick 'Context' $(if ($text -match 'RequireAdmin\s*=\s*\$false') { 'User' } else { 'System' })
        WinGetId     = & $pick 'WinGetId' ''
        Detection    = & $pick 'Detection' ''
        HasMetadata  = [bool]$meta
    }
}

function Get-PKSFunctionBody
{
    param([System.String]$ScriptText, [System.String]$Name)
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($ScriptText, [ref]$null, [ref]$null)
    $fn = $ast.Find({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $Name }, $true)
    if ($fn) { return $fn.Body.Extent.Text } else { return '' }
}

function Get-PKSPackageCommands
{
    <#
    .SYNOPSIS
        Install / uninstall commands written by the packager (the template's Zero-Config MSI block is ignored).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$ScriptText)

    $pick = {
        param($body)
        @($body -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object {
                $_ -and $_ -notmatch '^#' -and $_ -notmatch '@ExecuteDefaultMSISplat|DefaultMspFiles|Show-ADT|Write-ADTLogEntry' -and
                $_ -match '^(Start-ADT(Msi|Msp)?Process|Uninstall-ADTApplication|Start-ADTProcessAsUser|Remove-ADTFile|Invoke-APT\w*|APT-\w+)\b'
            })
    }
    [pscustomobject]@{
        Install   = & $pick (Get-PKSFunctionBody -ScriptText $ScriptText -Name 'Install-ADTDeployment')
        Uninstall = & $pick (Get-PKSFunctionBody -ScriptText $ScriptText -Name 'Uninstall-ADTDeployment')
    }
}

function Test-PKSPackage
{
    <#
    .SYNOPSIS
        Quality check of a package folder before handing it over. Returns one row per check: Check, Status (Pass/Warning/Fail/Info), Detail.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $rows = New-Object System.Collections.Generic.List[object]
    $add = { param($c, $s, $d) $rows.Add([pscustomobject]@{ Check = $c; Status = $s; Detail = $d }) }
    $src = Join-Path $Path 'Source'
    $files = Join-Path $src 'Files'
    $scriptPath = Join-Path $src 'Invoke-AppDeployToolkit.ps1'
    $detPath = Join-Path (Join-Path $Path 'Intune') 'Detect-Application.ps1'
    $info = Get-PKSPackageInfo -Path $Path

    # Structure
    $missing = @('Invoke-AppDeployToolkit.ps1', 'Invoke-AppDeployToolkit.exe', 'PSAppDeployToolkit', 'Config\config.psd1') | Where-Object { -not (Test-Path -LiteralPath (Join-Path $src ($_ -replace '\\', [System.IO.Path]::DirectorySeparatorChar))) }
    if ($missing) { & $add 'Package structure' 'Fail' ("Missing in Source: " + ($missing -join ', ')) } else { & $add 'Package structure' 'Pass' 'Source contains the PSADT 4 toolkit, config and launcher.' }
    $installerFiles = @(if (Test-Path -LiteralPath $files) { Get-ChildItem -LiteralPath $files -Recurse -File })
    if ($installerFiles.Count -eq 0) { & $add 'Installer files' 'Fail' 'Source\Files is empty.' }
    else
    {
        $mb = [math]::Round((($installerFiles | Measure-Object Length -Sum).Sum / 1MB), 1)
        & $add 'Installer files' 'Pass' "$($installerFiles.Count) file(s), $mb MB in Source\Files."
    }

    # Naming convention
    if ($info.PackageName -match '^[^_\s]+_[^_\s]+_[^_\s]+_(x64|x86|ARM64)_[A-Z]{2,3}_R\d+$') { & $add 'Naming convention' 'Pass' "$($info.PackageName) follows Vendor_App_Version_Arch_Lang_R#." }
    else { & $add 'Naming convention' 'Warning' "$($info.PackageName) does not follow Vendor_App_Version_Arch_Lang_R#." }

    if (-not (Test-Path -LiteralPath $scriptPath)) { return $rows }
    $text = [System.IO.File]::ReadAllText($scriptPath)
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errs)
    if ($errs.Count) { & $add 'Script syntax' 'Fail' ("Line $($errs[0].Extent.StartLineNumber): $($errs[0].Message)") } else { & $add 'Script syntax' 'Pass' 'Invoke-AppDeployToolkit.ps1 parses without errors.' }

    # App identity
    $empty = @('AppVendor', 'AppName', 'AppVersion') | Where-Object { $text -notmatch "(?m)^\s*$_\s*=\s*'[^']+'" }
    if ($empty) { & $add 'Application details' 'Fail' ("Empty in the script: " + ($empty -join ', ')) } else { & $add 'Application details' 'Pass' "$($info.Vendor) $($info.AppName) $($info.Version)" }
    $nameVersion = ($info.PackageName -split '_')
    if ($nameVersion.Count -ge 6 -and $info.Version -and $nameVersion[-4] -ne $info.Version) { & $add 'Version consistency' 'Warning' "Folder says $($nameVersion[-4]), script says $($info.Version)." }
    elseif ($info.Version) { & $add 'Version consistency' 'Pass' 'Folder name and script use the same version.' }
    if ($text -match "(?m)^\s*AppScriptAuthor\s*=\s*'([^'<]+)'") { & $add 'Author' 'Pass' $Matches[1] } else { & $add 'Author' 'Warning' 'AppScriptAuthor is empty.' }

    # Commands
    $cmd = Get-PKSPackageCommands -ScriptText $text
    if ($cmd.Install.Count) { & $add 'Install command' 'Pass' ($cmd.Install -join ' | ') } else { & $add 'Install command' 'Fail' 'No install command in Install-ADTDeployment.' }
    if ($cmd.Uninstall.Count) { & $add 'Uninstall command' 'Pass' ($cmd.Uninstall -join ' | ') } else { & $add 'Uninstall command' 'Fail' 'No uninstall command in Uninstall-ADTDeployment - Intune uninstall and supersedence will not work.' }
    foreach ($line in $cmd.Install)
    {
        if ($line -match "-FilePath\s+'([^']+)'" -and $Matches[1] -notmatch '^\$|:\\|^%')
        {
            $f = $Matches[1]
            if (Test-Path -LiteralPath (Join-Path $files $f)) { & $add 'Installer referenced' 'Pass' "$f is in Source\Files." }
            else { & $add 'Installer referenced' 'Fail' "$f is used by the install command but is not in Source\Files." }
        }
    }

    # Exit codes
    if ($text -match 'AppRebootExitCodes\s*=\s*@\(([^)]*)\)' -and $Matches[1] -match '3010') { & $add 'Return codes' 'Pass' 'Reboot codes 3010/1641 are handled.' } else { & $add 'Return codes' 'Warning' 'AppRebootExitCodes does not contain 3010.' }

    # Hard-coded paths
    $hard = [regex]::Matches($text, "(?i)[a-z]:\\Users\\(?!Public|Default)[^\\'""\s]+|\\\\[a-z0-9\-\.]+\\[a-z0-9\$\-\.]+") | ForEach-Object { $_.Value } | Select-Object -Unique
    if ($hard) { & $add 'Hard-coded paths' 'Warning' ("Found: " + ($hard -join ', ') + ' - use $adtSession.DirFiles, $envProgramFiles or Get-ADTLoggedOnUser instead.') } else { & $add 'Hard-coded paths' 'Pass' 'No user-profile or network paths in the script.' }

    # Detection
    if (-not (Test-Path -LiteralPath $detPath)) { & $add 'Detection script' 'Fail' 'Intune\Detect-Application.ps1 is missing.' }
    else
    {
        $d = [System.IO.File]::ReadAllText($detPath); $de = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($d, [ref]$null, [ref]$de)
        if ($de.Count) { & $add 'Detection script' 'Fail' "Syntax error: $($de[0].Message)" }
        elseif ($d -notmatch 'Write-Output|Write-Host|\becho\b') { & $add 'Detection script' 'Fail' 'Writes nothing to STDOUT - Intune will never detect the app.' }
        else { & $add 'Detection script' 'Pass' $(if ($info.Detection) { $info.Detection } else { 'Custom script writes to STDOUT when detected.' }) }
    }
    if (Test-Path -LiteralPath (Join-Path (Join-Path $Path 'Intune') 'Intune-Info.txt')) { & $add 'Intune information' 'Pass' 'Intune-Info.txt is present.' } else { & $add 'Intune information' 'Warning' 'Intune-Info.txt is missing.' }
    $iw = @(Get-ChildItem -LiteralPath (Join-Path $Path 'Intune') -Filter '*.intunewin' -ErrorAction SilentlyContinue)
    if ($iw.Count) { & $add '.intunewin' 'Pass' $iw[0].Name } else { & $add '.intunewin' 'Info' 'Not built yet (IntuneWinAppUtil).' }

    # Signature of the installers (Windows only)
    if (Get-Command -Name Get-AuthenticodeSignature -ErrorAction SilentlyContinue)
    {
        foreach ($f in $installerFiles | Where-Object { $_.Extension -in '.exe', '.msi', '.msp' } | Select-Object -First 5)
        {
            $sig = Get-AuthenticodeSignature -FilePath $f.FullName
            if ($sig.Status -eq 'Valid') { & $add 'Installer signature' 'Pass' "$($f.Name): signed by $($sig.SignerCertificate.Subject -replace '^CN=([^,]+).*$', '$1')" }
            else { & $add 'Installer signature' 'Warning' "$($f.Name): $($sig.Status) - check the source of this file." }
        }
    }

    # Sandbox test
    $sb = Join-Path (Join-Path $Path 'Intune') 'SandboxTest.json'
    if (Test-Path -LiteralPath $sb)
    {
        $r = Get-Content -LiteralPath $sb -Raw -Encoding UTF8 | ConvertFrom-Json
        & $add 'Sandbox test' $(if ($r.Overall -eq 'Pass') { 'Pass' } else { 'Fail' }) "$($r.Overall) on $($r.Finished) - $((@($r.Steps) | ForEach-Object { "$($_.Step): $(if ($_.Ok) { 'OK' } else { 'FAILED' })" }) -join ', ')"
    }
    else { & $add 'Sandbox test' 'Info' 'Not run yet - use "Test in Windows Sandbox".' }
    return $rows
}

function ConvertTo-PKSHtml([System.String]$Text) { return [System.Net.WebUtility]::HtmlEncode([System.String]$Text) }

function New-PKSReviewSheet
{
    <#
    .SYNOPSIS
        Writes Review-<package>.html in the package folder: app, commands, detection, quality checks, sandbox result, sign-off.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$Path,
        $Results,
        [System.String]$Reviewer = ''
    )

    if (-not $Results) { $Results = Test-PKSPackage -Path $Path }
    $info = Get-PKSPackageInfo -Path $Path
    $scriptPath = Join-Path (Join-Path $Path 'Source') 'Invoke-AppDeployToolkit.ps1'
    $cmd = if (Test-Path -LiteralPath $scriptPath) { Get-PKSPackageCommands -ScriptText ([System.IO.File]::ReadAllText($scriptPath)) } else { [pscustomobject]@{ Install = @(); Uninstall = @() } }
    $det = Join-Path (Join-Path $Path 'Intune') 'Detect-Application.ps1'
    $detText = if (Test-Path -LiteralPath $det) { [System.IO.File]::ReadAllText($det) } else { '(missing)' }
    $infoTxt = Join-Path (Join-Path $Path 'Intune') 'Intune-Info.txt'
    $intune = if (Test-Path -LiteralPath $infoTxt) { [System.IO.File]::ReadAllText($infoTxt) } else { '(missing)' }
    $fails = @($Results | Where-Object Status -EQ 'Fail').Count
    $warns = @($Results | Where-Object Status -EQ 'Warning').Count
    $verdict = if ($fails) { "NOT READY - $fails blocking issue(s)" } elseif ($warns) { "Ready with $warns warning(s) to review" } else { 'Ready for review' }
    $color = if ($fails) { '#C42B1C' } elseif ($warns) { '#9D5D00' } else { '#0F7B0F' }
    $h = { param($t) ConvertTo-PKSHtml $t }
    $rows = ($Results | ForEach-Object {
            $c = @{ Pass = '#0F7B0F'; Warning = '#9D5D00'; Fail = '#C42B1C'; Info = '#605E5C' }[$_.Status]
            "<tr><td>$(& $h $_.Check)</td><td style='color:$c;font-weight:600'>$(& $h $_.Status)</td><td>$(& $h $_.Detail)</td></tr>"
        }) -join "`n"
    $html = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Review - $(& $h $info.PackageName)</title>
<style>
body{font-family:'Segoe UI',Arial,sans-serif;color:#1B1B1B;max-width:960px;margin:32px auto;padding:0 24px;line-height:1.45}
h1{font-size:24px;margin:0 0 4px}h2{font-size:17px;margin:28px 0 8px;border-bottom:1px solid #E1E1E1;padding-bottom:4px}
.sub{color:#605E5C;margin-bottom:16px}.verdict{display:inline-block;padding:6px 12px;border-radius:6px;color:#fff;background:$color;font-weight:600}
table{border-collapse:collapse;width:100%;font-size:14px}td,th{border-bottom:1px solid #EDEBE9;padding:6px 8px;text-align:left;vertical-align:top}th{background:#F3F2F1}
pre{background:#F6F8FA;border:1px solid #E1E1E1;border-radius:6px;padding:10px;font-size:12.5px;white-space:pre-wrap;word-break:break-word}
.sign td{height:42px}@media print{body{margin:0}}
</style></head><body>
<h1>$(& $h $info.PackageName)</h1>
<div class="sub">$(& $h "$($info.Vendor) $($info.AppName) $($info.Version)  |  $($info.Architecture)  |  $($info.Language)  |  $($info.Context) context  |  Packaged by $($info.Author) on $($info.Created)")</div>
<div class="verdict">$(& $h $verdict)</div>
<h2>Install</h2><pre>$(& $h (($cmd.Install) -join "`n"))</pre>
<h2>Uninstall</h2><pre>$(& $h (($cmd.Uninstall) -join "`n"))</pre>
<h2>Detection (Intune custom script)</h2><pre>$(& $h $detText)</pre>
<h2>Quality checks</h2><table><tr><th>Check</th><th>Status</th><th>Detail</th></tr>
$rows
</table>
<h2>Intune settings</h2><pre>$(& $h $intune)</pre>
<h2>Sign-off</h2>
<table class="sign"><tr><th style="width:30%">Role</th><th>Name</th><th style="width:20%">Date</th><th style="width:25%">Decision</th></tr>
<tr><td>Packager</td><td>$(& $h $info.Author)</td><td></td><td></td></tr>
<tr><td>Reviewer</td><td>$(& $h $Reviewer)</td><td></td><td>Approved / Changes needed</td></tr></table>
<p class="sub">Generated by Packager Studio on $(Get-Date -Format 'yyyy-MM-dd HH:mm').</p>
</body></html>
"@
    $out = Join-Path $Path "Review-$($info.PackageName).html"
    [System.IO.File]::WriteAllText($out, $html, (New-Object System.Text.UTF8Encoding($true)))
    return $out
}
#endregion

#region ------------------------------------------------------------ Windows Sandbox test
function Test-PKSSandboxAvailable
{
    <#
    .SYNOPSIS
        True when Windows Sandbox is enabled (Windows 11 Pro/Enterprise, feature Containers-DisposableClientVM).
    #>
    [CmdletBinding()]
    param()
    return (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\WindowsSandbox.exe'))
}

function Get-PKSSandboxRunnerScript
{
    <#
    .SYNOPSIS
        Script run inside the sandbox: pre-check, install, detect, uninstall, detect again, collect logs, write result.json.
    #>
    [CmdletBinding()]
    param()
    return @'
# Packager Studio - Windows Sandbox test runner (runs inside the sandbox as administrator)
$ErrorActionPreference = 'Continue'
$results = 'C:\Pkg\Results'
$run = 'C:\PkgRun'
$steps = New-Object System.Collections.Generic.List[object]
$okCodes = 0, 1707, 3010, 1641
function Write-Progress2([string]$t) { Set-Content -LiteralPath "$results\progress.txt" -Value $t; Write-Host "== $t" -ForegroundColor Cyan }
function Test-Detected
{
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\Pkg\Intune\Detect-Application.ps1' 2>$null
    return [bool]($out | Where-Object { "$_".Trim() })
}
function Add-Step([string]$Step, $ExitCode, [bool]$Detected, [bool]$Ok, [string]$Detail, [datetime]$Start)
{
    $steps.Add([pscustomobject]@{ Step = $Step; ExitCode = $ExitCode; Detected = $Detected; Ok = $Ok; Detail = $Detail; Seconds = [int]((Get-Date) - $Start).TotalSeconds })
}
function Invoke-Deployment([string]$Type)
{
    $p = Start-Process -FilePath "$run\Invoke-AppDeployToolkit.exe" -ArgumentList "-DeploymentType $Type -DeployMode Silent" -Wait -PassThru
    return $p.ExitCode
}
try
{
    Write-Progress2 'Copying the package'
    Copy-Item -LiteralPath 'C:\Pkg\Source' -Destination $run -Recurse -Force
    Get-ChildItem -LiteralPath $run -Recurse -File | Unblock-File -ErrorAction SilentlyContinue

    $t = Get-Date; Write-Progress2 'Detection before install'
    $d = Test-Detected
    Add-Step 'Not detected before install' $null $d (-not $d) $(if ($d) { 'Detection already true on a clean Windows: the rule is too broad.' } else { 'OK' }) $t

    $t = Get-Date; Write-Progress2 'Installing'
    $c = Invoke-Deployment 'Install'
    Add-Step 'Install' $c $false ($c -in $okCodes) "Exit code $c$(if ($c -in 3010, 1641) { ' (reboot required)' })" $t

    $t = Get-Date; Write-Progress2 'Detection after install'
    $d = Test-Detected
    Add-Step 'Detected after install' $null $d $d $(if ($d) { 'OK' } else { 'The detection script does not find the app after a successful install.' }) $t

    $t = Get-Date; Write-Progress2 'Uninstalling'
    $c = Invoke-Deployment 'Uninstall'
    Add-Step 'Uninstall' $c $false ($c -in $okCodes) "Exit code $c" $t

    $t = Get-Date; Write-Progress2 'Detection after uninstall'
    $d = Test-Detected
    Add-Step 'Not detected after uninstall' $null $d (-not $d) $(if ($d) { 'Still detected: the uninstall left the app (or the detection) behind.' } else { 'OK' }) $t
}
catch { Add-Step 'Runner' $null $false $false $_.Exception.Message (Get-Date) }
finally
{
    New-Item -ItemType Directory -Path "$results\Logs" -Force | Out-Null
    foreach ($l in 'C:\Windows\Logs\Software', 'C:\ProgramData\Logs\Software', "$env:TEMP")
    {
        Get-ChildItem -LiteralPath $l -Filter '*.log' -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Length -lt 50MB } | Copy-Item -Destination "$results\Logs" -Force -ErrorAction SilentlyContinue
    }
    $overall = if ($steps.Count -ge 5 -and -not ($steps | Where-Object { -not $_.Ok })) { 'Pass' } else { 'Fail' }
    [pscustomobject]@{ Overall = $overall; Finished = (Get-Date -Format 'yyyy-MM-dd HH:mm'); Computer = 'Windows Sandbox'; Steps = $steps } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$results\result.json" -Encoding UTF8
    Write-Progress2 "Finished: $overall"
    if (Test-Path 'C:\Pkg\Runner\close.flag') { Stop-Computer -Force }
}
'@
}

function New-PKSSandboxTest
{
    <#
    .SYNOPSIS
        Prepares a Windows Sandbox test of a package: work folder with the runner, Results folder and the .wsb file to open.
    .OUTPUTS
        Object with WsbPath, ResultFile, ProgressFile, LogFolder, Folder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$PackagePath,
        [System.String]$WorkRoot = (Join-Path ([System.IO.Path]::GetTempPath()) 'PackagerStudio\Sandbox'),
        [switch]$CloseWhenDone,
        [switch]$NoNetwork
    )

    $name = Split-Path -Path $PackagePath -Leaf
    $folder = Join-Path $WorkRoot ("{0}-{1:yyyyMMdd-HHmmss}" -f $name, (Get-Date))
    $runner = Join-Path $folder 'Runner'
    $results = Join-Path $folder 'Results'
    New-Item -ItemType Directory -Path $runner, $results -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $runner 'Run-SandboxTest.ps1'), (Get-PKSSandboxRunnerScript), (New-Object System.Text.UTF8Encoding($true)))
    if ($CloseWhenDone) { Set-Content -LiteralPath (Join-Path $runner 'close.flag') -Value '1' }
    $map = {
        param($host_, $sandbox, $ro)
        "    <MappedFolder><HostFolder>$([System.Security.SecurityElement]::Escape($host_))</HostFolder><SandboxFolder>$sandbox</SandboxFolder><ReadOnly>$($ro.ToString().ToLower())</ReadOnly></MappedFolder>"
    }
    $wsb = @(
        '<Configuration>'
        "  <Networking>$(if ($NoNetwork) { 'Disable' } else { 'Default' })</Networking>"
        '  <MappedFolders>'
        (& $map (Join-Path $PackagePath 'Source') 'C:\Pkg\Source' $true)
        (& $map (Join-Path $PackagePath 'Intune') 'C:\Pkg\Intune' $true)
        (& $map $runner 'C:\Pkg\Runner' $true)
        (& $map $results 'C:\Pkg\Results' $false)
        '  </MappedFolders>'
        '  <LogonCommand><Command>powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Normal -File C:\Pkg\Runner\Run-SandboxTest.ps1</Command></LogonCommand>'
        '</Configuration>'
    ) -join "`r`n"
    $wsbPath = Join-Path $folder "$name.wsb"
    [System.IO.File]::WriteAllText($wsbPath, $wsb, (New-Object System.Text.UTF8Encoding($false)))
    [pscustomobject]@{
        Folder       = $folder
        WsbPath      = $wsbPath
        ResultFile   = (Join-Path $results 'result.json')
        ProgressFile = (Join-Path $results 'progress.txt')
        LogFolder    = (Join-Path $results 'Logs')
        PackagePath  = $PackagePath
    }
}

function Read-PKSSandboxResult
{
    <#
    .SYNOPSIS
        Reads result.json of a sandbox test; with -PackagePath, also saves it as Intune\SandboxTest.json for the quality check and review sheet.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$ResultFile, [System.String]$PackagePath)
    if (-not (Test-Path -LiteralPath $ResultFile)) { return $null }
    $r = Get-Content -LiteralPath $ResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($PackagePath -and (Test-Path -LiteralPath (Join-Path $PackagePath 'Intune')))
    {
        Copy-Item -LiteralPath $ResultFile -Destination (Join-Path (Join-Path $PackagePath 'Intune') 'SandboxTest.json') -Force
    }
    return $r
}
#endregion

#region ------------------------------------------------------------ Update watcher
function Get-PKSPackageInventory
{
    <#
    .SYNOPSIS
        Lists the packages in one or more Packages folders (newest revision of each app/arch/language).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String[]]$Root)

    $all = foreach ($r in $Root | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
    {
        Get-ChildItem -LiteralPath $r -Directory | Where-Object { Test-Path -LiteralPath (Join-Path (Join-Path $_.FullName 'Source') 'Invoke-AppDeployToolkit.ps1') } |
            ForEach-Object { Get-PKSPackageInfo -Path $_.FullName }
    }
    $all | Group-Object { "$($_.Vendor)|$($_.AppName)|$($_.Architecture)|$($_.Language)" } | ForEach-Object {
        $_.Group | Sort-Object @{ Expression = { ConvertTo-PKSVersionKey $_.Version } }, @{ Expression = { [int]($_.Revision -replace '\D', '0') } } | Select-Object -Last 1
    } | Sort-Object Vendor, AppName
}

function Get-PKSUpdateStatus
{
    <#
    .SYNOPSIS
        Compares packaged versions with the latest version in WinGet. Returns the inventory with Latest and Status.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Inventory,
        [scriptblock]$LatestProvider = { param($Id) Get-PKSWingetLatestVersion -Id $Id }
    )

    $cache = @{}
    foreach ($p in @($Inventory))
    {
        $latest = ''; $status = ''
        if (-not $p.WinGetId) { $status = 'No WinGet Id' }
        else
        {
            if (-not $cache.ContainsKey($p.WinGetId)) { try { $cache[$p.WinGetId] = [System.String](& $LatestProvider $p.WinGetId) } catch { $cache[$p.WinGetId] = '' } }
            $latest = $cache[$p.WinGetId]
            $status = if (-not $latest) { 'Lookup failed' } elseif ((Compare-PKSVersion $latest $p.Version) -gt 0) { 'Update available' } else { 'Up to date' }
        }
        [pscustomobject]@{
            Status = $status; AppName = $p.AppName; Vendor = $p.Vendor; Packaged = $p.Version; Latest = $latest
            Architecture = $p.Architecture; Language = $p.Language; Context = $p.Context; WinGetId = $p.WinGetId; PackageName = $p.PackageName; Path = $p.Path
        }
    }
}

function Set-PKSPackageWinGetId
{
    <#
    .SYNOPSIS
        Links a package created outside Studio to its WinGet Id (writes or updates Package.json) so it can be watched.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory = $true)][System.String]$Path, [Parameter(Mandatory = $true)][System.String]$WinGetId)
    $info = Get-PKSPackageInfo -Path $Path
    $json = Join-Path $Path 'Package.json'
    $meta = [ordered]@{}
    if (Test-Path -LiteralPath $json) { (Get-Content -LiteralPath $json -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $meta[$_.Name] = $_.Value } }
    foreach ($k in 'PackageName', 'Vendor', 'AppName', 'Version', 'Architecture', 'Language', 'Revision', 'Context', 'Author', 'Created') { if (-not $meta[$k]) { $meta[$k] = $info.$k } }
    $meta['WinGetId'] = $WinGetId
    if ($PSCmdlet.ShouldProcess($json, 'Save WinGet Id')) { $meta | ConvertTo-Json | Set-Content -LiteralPath $json -Encoding UTF8 }
}
#endregion

#region ------------------------------------------------------------ Reverse engineering (stubborn EXEs)
function Read-PKSFileSample
{
    # First 24 MB + last 4 MB as Latin-1 text (1 byte = 1 char, offsets stay exact). Returns @{ Text; TailOffset }.
    param([System.String]$Path)
    $len = (Get-Item -LiteralPath $Path).Length
    $headLen = [int][System.Math]::Min($len, 24MB)
    $tailLen = [int][System.Math]::Min([System.Math]::Max($len - $headLen, 0), 4MB)
    $fs = [System.IO.File]::OpenRead($Path)
    try
    {
        $head = New-Object byte[] $headLen; [void]$fs.Read($head, 0, $headLen)
        $tail = New-Object byte[] $tailLen
        if ($tailLen) { [void]$fs.Seek($len - $tailLen, 'Begin'); [void]$fs.Read($tail, 0, $tailLen) }
    }
    finally { $fs.Dispose() }
    $enc = [System.Text.Encoding]::GetEncoding(28591)
    @{ Head = $enc.GetString($head); Tail = $enc.GetString($tail); TailOffset = ($len - $tailLen); Length = $len }
}

function Find-PKSEmbeddedPayload
{
    <#
    .SYNOPSIS
        Finds what is packed inside an installer: MSI/OLE, CAB, 7-Zip, ZIP, Inno Setup data, NSIS data, nested EXEs.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $s = Read-PKSFileSample -Path $Path
    $sig = {
        param([int[]]$b) -join ($b | ForEach-Object { [char]$_ })
    }
    $kinds = [ordered]@{
        'MSI / OLE package' = @{ Sig = (& $sig 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1); Hint = 'An MSI (or MSP/MST) is embedded: extract it and deploy the MSI directly with Start-ADTMsiProcess.' }
        'CAB archive'       = @{ Sig = ('MSCF' + (& $sig 0, 0, 0, 0)); Hint = 'Cabinet files: often the MSI payload. 7-Zip can open them.' }
        '7-Zip archive'     = @{ Sig = (& $sig 0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C); Hint = '7-Zip self-extractor: "7z x setup.exe" gives the real installer.' }
        'ZIP archive'       = @{ Sig = ('PK' + (& $sig 3, 4)); Hint = 'ZIP data: try opening the EXE with 7-Zip.' }
        'Inno Setup data'   = @{ Sig = 'Inno Setup Setup Data'; Hint = 'Inno Setup: /VERYSILENT works; innoextract can unpack the files.' }
        'NSIS data'         = @{ Sig = ((& $sig 0xEF, 0xBE, 0xAD, 0xDE) + 'NullsoftInst'); Hint = 'NSIS: /S (case sensitive). 7-Zip can open NSIS installers.' }
        'Nested EXE'        = @{ Sig = 'This program cannot be run in DOS mode'; Hint = 'Other executables are packed inside (bootstrapper + real setup).' }
    }
    foreach ($k in $kinds.Keys)
    {
        $offsets = New-Object System.Collections.Generic.List[long]
        foreach ($part in @(@{ T = $s.Head; O = 0 }, @{ T = $s.Tail; O = $s.TailOffset }))
        {
            $i = $part.T.IndexOf($kinds[$k].Sig, [System.StringComparison]::Ordinal)
            while ($i -ge 0 -and $offsets.Count -lt 50)
            {
                $abs = $part.O + $i
                if (-not $offsets.Contains($abs)) { $offsets.Add($abs) }
                $i = $part.T.IndexOf($kinds[$k].Sig, $i + 1, [System.StringComparison]::Ordinal)
            }
        }
        $real = @($offsets | Where-Object { -not ($k -eq 'Nested EXE' -and $_ -lt 512) -and -not ($k -eq 'MSI / OLE package' -and $_ -eq 0) })
        if ($real.Count)
        {
            [pscustomobject]@{
                Payload = $k
                Count   = $real.Count
                Offsets = (($real | Select-Object -First 5 | ForEach-Object { '0x{0:X}' -f $_ }) -join ', ')
                Hint    = $kinds[$k].Hint
            }
        }
    }
}

function Get-PKSSwitchHints
{
    <#
    .SYNOPSIS
        Command-line switches mentioned inside the installer (help text, argument parser strings), ASCII and UTF-16.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $s = Read-PKSFileSample -Path $Path
    $text = $s.Head + "`n" + $s.Tail
    # UTF-16LE strings: drop the zero bytes between ASCII characters.
    $wide = [regex]::Matches($text, '(?:[\x20-\x7E]\x00){4,}') | ForEach-Object { $_.Value -replace '\x00', '' }
    $ascii = [regex]::Matches($text, '[\x20-\x7E]{4,}') | ForEach-Object { $_.Value }
    $strings = @($ascii) + @($wide)
    $pattern = '(?<![\w/-])((?:/|--?)(?:verysilent|silent|quiet|passive|qn|qb!?-?|qr|unattended(?:modeui)?|norestart|noreboot|suppressmsgboxes|sp-|exenoui|exebasicui|layout|extract(?::\S+)?|uninstall|install|repair|modify|help|\?|h|log|l\*v|accepteula|eula|s|q|a|x|r|f1|f2|i silent|mode unattended|nocancel|norun|noicons|dir|d=|targetdir|installdir|allusers|currentuser|sp|ignore-checks|skip-prereqs)\b(?:=\S*)?)'
    $found = @{}
    foreach ($str in $strings)
    {
        foreach ($m in [regex]::Matches($str, $pattern, 'IgnoreCase'))
        {
            $sw = $m.Groups[1].Value
            $key = $sw.ToLower()
            if (-not $found.ContainsKey($key)) { $found[$key] = [pscustomobject]@{ Switch = $sw; Hits = 0; Example = '' } }
            $found[$key].Hits++
            if (-not $found[$key].Example -or ($str.Length -gt $found[$key].Example.Length -and $str.Length -lt 160)) { $found[$key].Example = $str.Trim() }
        }
    }
    # Help-text lines are the best evidence; one-letter switches alone are weak; binary noise is dropped.
    $found.Values | Where-Object {
        $e = $_.Example
        $letters = ([regex]::Matches($e, '[A-Za-z ]')).Count
        ($e -eq $_.Switch -and ($_.Switch -notmatch '=' -or $_.Switch -match '=("?[A-Za-z]:\\|"?<\w+>|"\w)') -and $_.Switch -match '^(/|--?)[A-Za-z?]') -or ($e -match '\s' -and $letters / [System.Math]::Max($e.Length, 1) -ge 0.6 -and $e -match '^[\w\s\[\]\(\)/\-:=<>\.,|"''%\\!?*]+$')
    } | ForEach-Object {
        $strong = $_.Switch.Length -gt 2 -or $_.Example -match '(?i)silent|quiet|unattend|usage|options|install'
        $_ | Add-Member -NotePropertyName Confidence -NotePropertyValue $(if ($strong) { 'High' } else { 'Low' }) -PassThru
    } | Sort-Object @{ Expression = { if ($_.Confidence -eq 'High') { 0 } else { 1 } } }, @{ Expression = 'Hits'; Descending = $true } | Select-Object -First 40
}

function Get-PKSExtractionMethods
{
    <#
    .SYNOPSIS
        Known ways to unpack or administratively extract an installer technology (commands to run on a test machine).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Type, [System.String]$FileName = 'setup.exe')

    $q = "`"$FileName`""
    $m = New-Object System.Collections.Generic.List[object]
    $add = { param($n, $c, $t) $m.Add([pscustomobject]@{ Method = $n; Command = $c; Notes = $t }) }
    switch ($Type)
    {
        'WixBurn'
        {
            & $add 'Burn layout' "$q -layout C:\Extract" 'Downloads/extracts every MSI and prerequisite of the bundle into C:\Extract.'
            & $add 'WiX dark' "dark.exe -x C:\Extract $q" 'WiX toolset 3: decompiles the bundle and extracts the attached containers.'
            & $add 'Bundle help' "$q /?" 'Burn shows its supported switches (/quiet /passive /layout /log /uninstall).'
        }
        'InstallShield'
        {
            & $add 'Admin install (MSI-based)' "$q /a /s /v`"/qn TARGETDIR=C:\Extract`"" 'Administrative image of the embedded MSI.'
            & $add 'Extract MSI' "$q /x /b`"C:\Extract`" /v`"/qn`"" 'Older versions: /b keeps the extracted MSI; or grab it from %TEMP% while the setup runs.'
            & $add 'Record answer file' "$q /r /f1`"C:\Extract\setup.iss`"" 'InstallScript (non-MSI) projects: record once, then install with /s /f1"setup.iss".'
        }
        'InnoSetup'
        {
            & $add 'innoextract' "innoextract.exe -d C:\Extract $q" 'Free open-source tool, shows the files and [Run] entries.'
            & $add 'Save answers' "$q /SAVEINF=`"C:\Extract\setup.inf`"" 'Run the wizard once; install later with /VERYSILENT /LOADINF="setup.inf".'
            & $add 'Help' "$q /?" 'Inno Setup shows its switches (/VERYSILENT /DIR= /TASKS= /COMPONENTS= /LOG=).'
        }
        'NSIS' { & $add '7-Zip' "7z.exe x $q -oC:\Extract" 'NSIS installers open in 7-Zip. /S is case sensitive, /D= must be the last argument.' }
        'AdvancedInstaller'
        {
            & $add 'Extract MSI' "$q /extract:`"C:\Extract`"" 'Extracts the MSI and its files.'
            & $add 'Help' "$q /?" 'Shows the bootstrapper options (/exenoui /qn).'
        }
        'SetupFactory' { & $add 'Silent' "$q /S" 'Setup Factory supports /S; screens with custom actions may still need an answer file (/S:"setup.ini").' }
        'InstallAnywhere' { & $add 'Response file' "$q -r C:\Extract\installer.properties" 'Record a response file once, then install with -i silent -f installer.properties.' }
        'Squirrel' { & $add '7-Zip' "7z.exe x $q -oC:\Extract" 'Squirrel setups contain a .nupkg; per-user apps - consider MSI or machine-wide installer from the vendor.' }
        'MSI' { & $add 'Admin image' "msiexec.exe /a $q /qb TARGETDIR=C:\Extract" 'Unpacks the files; use lessmsi or Orca to inspect tables and custom actions.' }
    }
    & $add '7-Zip (any EXE)' "7z.exe x $q -oC:\Extract" 'Works for many self-extractors and wrappers (7z SFX, NSIS, CAB, ZIP, some InstallShield).'
    & $add 'Catch it in %TEMP%' 'Packager Studio > Reverse engineer > Watch a manual install' 'Bootstrappers unpack the real MSI to %TEMP% while running - the capture copies it before it is deleted.'
    & $add 'Vendor' 'Search "<product> silent install" / "<product> MSI deployment"' 'Many vendors publish an enterprise MSI or a deployment guide.'
    return $m
}

function Get-PKSReverseReport
{
    <#
    .SYNOPSIS
        Everything known about a stubborn installer: technology, embedded payloads, switch hints, extraction methods, probe list.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $info = Get-PKSInstallerInfo -Path $Path
    $identity = Get-PKSFileIdentity -Path $Path
    $payloads = @(Find-PKSEmbeddedPayload -Path $Path)
    $hints = @(Get-PKSSwitchHints -Path $Path)
    $probe = New-Object System.Collections.Generic.List[string]
    if ($info.InstallSwitches -and $info.InstallSwitches -notmatch '<|\(|\bor\b') { $probe.Add($info.InstallSwitches) }
    $known = @('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-', '/S', '/quiet /norestart', '/s /v"/qn REBOOT=ReallySuppress"', '/exenoui /qn /norestart', '/silent', '-silent', '--silent', '/q', '-q', '/qn', '-i silent', '/s')
    foreach ($h in $hints | Where-Object Confidence -EQ 'High')
    {
        $sw = $h.Switch
        if ($sw -match '(?i)^(/|--?)(verysilent|silent|quiet|qn|unattended|unattendedmodeui|s|q|passive)$' -and -not ($probe | Where-Object { $_ -ieq $sw })) { $probe.Add($sw) }
    }
    foreach ($k in $known) { if (-not ($probe | Where-Object { $_ -ceq $k })) { $probe.Add($k) } }

    $summary = New-Object System.Collections.Generic.List[string]
    $summary.Add("Technology: $($info.TypeName)$(if ($info.Evidence) { " ($($info.Evidence))" })")
    if ($payloads | Where-Object Payload -EQ 'MSI / OLE package') { $summary.Add('An MSI is packed inside: extracting it is usually the cleanest package.') }
    if ($info.Type -eq 'InstallShield') { $isk = Get-PKSInstallShieldKind -Path $Path; $summary.Add("InstallShield project: $($isk.Kind). $($isk.Advice)") }
    if ($info.Type -eq 'Unknown') { $summary.Add('Unknown technology: use the switch hints, then "Probe silent switches" in Windows Sandbox.') }
    foreach ($n in $identity.Notes) { $summary.Add($n) }
    [pscustomobject]@{
        Info          = $info
        Identity      = $identity
        Record        = (Get-PKSRecordArguments -Type $info.Type -FileName $info.FileName)
        Payloads      = $payloads
        SwitchHints   = $hints
        Extraction    = @(Get-PKSExtractionMethods -Type $info.Type -FileName $info.FileName)
        ProbeSwitches = @($probe | Select-Object -First 12)
        Summary       = ($summary -join "`n")
    }
}

function Get-PKSCaptureRunnerScript
{
    <#
    .SYNOPSIS
        Script run inside Windows Sandbox: watches an installer (manual "Capture" or automatic "Probe" of silent switches)
        and records child command lines, dropped MSI/CAB/MST/ISS files, new uninstall entries, services and shortcuts.
    #>
    [CmdletBinding()]
    param()
    return @'
# Packager Studio - installer capture (runs inside Windows Sandbox as administrator)
# Modes: Capture (you click through), Probe (tries switches), Help (reads help screens), Record (answer file).
$ErrorActionPreference = 'Continue'
$cfg = Get-Content -LiteralPath 'C:\Cap\Runner\capture.json' -Raw | ConvertFrom-Json
$out = 'C:\Cap\Results'
$payloadDir = Join-Path $out 'Payload'
New-Item -ItemType Directory -Path $payloadDir -Force | Out-Null
function Write-Progress2([string]$t) { Set-Content -LiteralPath "$out\progress.txt" -Value $t; Write-Host "== $t" -ForegroundColor Cyan }
try { Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes } catch { $null = $_ }

function Get-UninstallEntries
{
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    foreach ($k in $keys)
    {
        Get-ItemProperty -Path $k -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName } | ForEach-Object {
            [pscustomobject]@{
                Key = $_.PSChildName; Hive = ($_.PSPath -replace '^.*::', '' -replace '\\[^\\]+$', ''); DisplayName = $_.DisplayName; DisplayVersion = $_.DisplayVersion; Publisher = $_.Publisher
                UninstallString = $_.UninstallString; QuietUninstallString = $_.QuietUninstallString; InstallLocation = $_.InstallLocation; WindowsInstaller = [bool]$_.WindowsInstaller
            }
        }
    }
}
function Get-RegistryKeys
{
    foreach ($root in 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node', 'HKCU:\SOFTWARE')
    {
        foreach ($k in Get-ChildItem -Path $root -ErrorAction SilentlyContinue)
        {
            $k.Name
            if ($k.PSChildName -notin 'Microsoft', 'Classes', 'Policies', 'WOW6432Node', 'Wow6432Node') { Get-ChildItem -Path $k.PSPath -ErrorAction SilentlyContinue | ForEach-Object Name }
        }
    }
}
function Get-Snapshot
{
    @{
        Uninstall = @(Get-UninstallEntries)
        Services  = @(Get-Service | ForEach-Object Name)
        Shortcuts = @(Get-ChildItem 'C:\ProgramData\Microsoft\Windows\Start Menu', "$env:APPDATA\Microsoft\Windows\Start Menu", 'C:\Users\Public\Desktop', "$env:USERPROFILE\Desktop" -Recurse -Filter *.lnk -ErrorAction SilentlyContinue | ForEach-Object FullName)
        Folders   = @(Get-ChildItem 'C:\Program Files', 'C:\Program Files (x86)', 'C:\ProgramData', "$env:LOCALAPPDATA", "$env:LOCALAPPDATA\Programs", "$env:APPDATA" -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName)
        Tasks     = @(Get-ScheduledTask -ErrorAction SilentlyContinue | ForEach-Object { $_.TaskPath + $_.TaskName })
        Registry  = @(Get-RegistryKeys)
    }
}

# Text of every window of the given processes (buttons, labels, edit boxes) through UI Automation.
function Get-WindowText([int[]]$ProcessIds)
{
    $lines = New-Object System.Collections.Generic.List[string]
    try
    {
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        foreach ($id in $ProcessIds)
        {
            $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $id)
            foreach ($w in $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond))
            {
                $lines.Add("[Window] $($w.Current.Name)")
                $all = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
                $n = 0
                foreach ($e in $all)
                {
                    if ($n++ -gt 300) { break }
                    $t = $e.Current.Name
                    try { $vp = $e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern); if ($vp.Current.Value) { $t = $vp.Current.Value } } catch { $null = $_ }
                    if ($t -and $t.Trim() -and -not $lines.Contains($t.Trim())) { $lines.Add($t.Trim()) }
                }
            }
        }
    }
    catch { $lines.Add("(window text not readable: $($_.Exception.Message))") }
    $text = $lines -join "`n"
    if ($text.Length -gt 4000) { $text = $text.Substring(0, 4000) + ' ...' }
    return $text
}

# Copy every MSI / MST / MSP / CAB / ISS / INI / XML dropped while the setup runs (bootstrappers delete them quickly).
$watchers = foreach ($dir in @("$env:TEMP", 'C:\Windows\Temp', 'C:\ProgramData', "$env:LOCALAPPDATA", 'C:\Windows\Installer') | Select-Object -Unique)
{
    if (-not (Test-Path $dir)) { continue }
    $w = New-Object System.IO.FileSystemWatcher $dir
    $w.IncludeSubdirectories = $true
    $w.EnableRaisingEvents = $true
    $w
}
$grab = {
    $p = $Event.SourceEventArgs.FullPath
    if ($p -notmatch '(?i)\.(msi|mst|msp|cab|iss|ini|xml|json|exe)$' -or $p -match '(?i)\\Cap\\|PackagerStudio|\\Microsoft\\Windows\\|\\Packages\\|WindowsApps') { return }
    if ($p -match '(?i)\.exe$' -and $p -notmatch '(?i)\\Temp\\') { return }
    $dest = Join-Path 'C:\Cap\Results\Payload' (($p -replace '^[A-Za-z]:\\', '') -replace '[\\:]', '_')
    for ($i = 0; $i -lt 20; $i++)
    {
        try
        {
            if ((Get-Item -LiteralPath $p -ErrorAction Stop).Length -lt 2GB) { Copy-Item -LiteralPath $p -Destination $dest -Force -ErrorAction Stop }
            Add-Content -LiteralPath 'C:\Cap\Results\payload-index.txt' -Value "$(Split-Path $dest -Leaf)`t$p" -ErrorAction SilentlyContinue
            break
        }
        catch { Start-Sleep -Milliseconds 300 }
    }
}
$i = 0
foreach ($w in $watchers) { $i++; Register-ObjectEvent -InputObject $w -EventName Created -SourceIdentifier "cap$i" -Action $grab | Out-Null; $i++; Register-ObjectEvent -InputObject $w -EventName Changed -SourceIdentifier "cap$i" -Action $grab | Out-Null }

# Every process started during the test, with its command line (shows how a bootstrapper calls msiexec / the real setup).
$procs = @{}
$own = @($PID)
function Update-Processes
{
    foreach ($p in Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    {
        if ($script:baseline.ContainsKey([int]$p.ProcessId) -or $procs.ContainsKey([int]$p.ProcessId) -or $own -contains $p.ProcessId) { continue }
        if ($p.Name -match '^(conhost|WmiPrvSE|svchost|backgroundTaskHost|RuntimeBroker|SearchProtocolHost|dllhost|smartscreen|consent|taskhostw|sihost|ctfmon|TrustedInstaller|TiWorker|MoUsoCoreWorker|wermgr|WerFault|powershell)\.exe$') { continue }
        $procs[[int]$p.ProcessId] = [pscustomobject]@{ Name = $p.Name; ParentId = [int]$p.ParentProcessId; CommandLine = $p.CommandLine; Path = $p.ExecutablePath; Seen = (Get-Date -Format 'HH:mm:ss') }
    }
}
function Get-LiveIds { @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $procs.ContainsKey($_.Id) } | ForEach-Object Id) }
function Wait-Tree([System.Diagnostics.Process]$Main, [int]$TimeoutSec)
{
    $start = Get-Date
    while (-not $Main.HasExited)
    {
        Update-Processes; Start-Sleep -Milliseconds 400
        if ($TimeoutSec -and ((Get-Date) - $start).TotalSeconds -gt $TimeoutSec) { return $false }
    }
    # Children (msiexec, real setup, NSIS uninstaller copy in TEMP) may keep running after the main process exits.
    $quiet = 0
    while ($quiet -lt 8)
    {
        if ($TimeoutSec -and ((Get-Date) - $start).TotalSeconds -gt ($TimeoutSec + 30)) { return $false }
        Update-Processes
        $busy = Get-CimInstance Win32_Process | Where-Object { $procs.ContainsKey([int]$_.ProcessId) -and $_.Name -notmatch '^(msiexec)\.exe$' }
        $msi = Get-CimInstance Win32_Process -Filter "Name='msiexec.exe'" | Where-Object { $_.CommandLine -notmatch '/V\s*$' }
        if ($busy -or $msi) { $quiet = 0 } else { $quiet++ }
        Start-Sleep -Milliseconds 500
    }
    return $true
}
function Stop-Tree
{
    foreach ($id in @($procs.Keys)) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    Get-Process msiexec -ErrorAction SilentlyContinue | Where-Object { $_.StartTime -gt $script:t0 } | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}
function Split-CommandLine([string]$Line)
{
    if ($Line -match '^\s*"([^"]+)"\s*(.*)$') { return @($Matches[1], $Matches[2]) }
    if ($Line -match '^\s*(\S+\.exe)\s*(.*)$') { return @($Matches[1], $Matches[2]) }
    return @($Line, '')
}

$installer = Join-Path 'C:\Cap\Installer' $cfg.FileName
$attempts = New-Object System.Collections.Generic.List[object]
$uninstallAttempts = New-Object System.Collections.Generic.List[object]
$help = New-Object System.Collections.Generic.List[object]
Write-Progress2 'Taking the "before" snapshot'
$before = Get-Snapshot
$script:baseline = @{}; Get-CimInstance Win32_Process | ForEach-Object { $script:baseline[[int]$_.ProcessId] = $true }
$script:t0 = Get-Date
$installed = $null
try
{
    switch ($cfg.Mode)
    {
        'Help'
        {
            foreach ($sw in $cfg.Switches)
            {
                Write-Progress2 "Help screen: $($cfg.FileName) $sw"
                $so = Join-Path $out "stdout-$([guid]::NewGuid().ToString('N')).txt"
                try { $p = Start-Process -FilePath $installer -ArgumentList $sw -PassThru -RedirectStandardOutput $so -ErrorAction Stop } catch { $p = Start-Process -FilePath $installer -ArgumentList $sw -PassThru }
                $deadline = (Get-Date).AddSeconds([System.Math]::Max(8, [int]$cfg.HelpSeconds))
                while (-not $p.HasExited -and (Get-Date) -lt $deadline) { Update-Processes; Start-Sleep -Milliseconds 500 }
                Start-Sleep -Seconds 2; Update-Processes
                $text = Get-WindowText -ProcessIds (@($p.Id) + (Get-LiveIds))
                $console = if (Test-Path $so) { (Get-Content -LiteralPath $so -Raw -ErrorAction SilentlyContinue) } else { '' }
                $help.Add([pscustomobject]@{ Switch = $sw; ExitCode = $(if ($p.HasExited) { $p.ExitCode } else { $null }); Text = (@($console, $text) | Where-Object { $_ -and $_.Trim() }) -join "`n" })
                Stop-Tree
                $new = @(Get-UninstallEntries | Where-Object { $k = $_.Key; -not ($before.Uninstall | Where-Object Key -EQ $k) })
                if ($new) { $help[-1].Text += "`n(!) '$sw' started a real install: $($new[0].DisplayName)"; break }
            }
        }
        'Extract'
        {
            $dest = 'C:\Cap\Results\Extract'
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
            foreach ($sw in $cfg.Switches)
            {
                Write-Progress2 "Extracting: $($cfg.FileName) $sw"
                $t = Get-Date
                $p = Start-Process -FilePath $installer -ArgumentList $sw -PassThru
                $done = Wait-Tree $p $cfg.TimeoutSeconds
                $windowText = if (-not $done) { Get-WindowText -ProcessIds (Get-LiveIds) } else { '' }
                if (-not $done) { Stop-Tree }
                $count = @(Get-ChildItem -LiteralPath $dest -Recurse -File -ErrorAction SilentlyContinue).Count
                $attempts.Add([pscustomobject]@{ Switches = $sw; ExitCode = $(if ($done) { $p.ExitCode } else { $null }); Result = $(if ($count) { "EXTRACTED: $count file(s)" } elseif (-not $done) { "Hung after $($cfg.TimeoutSeconds) s (waiting for a click?)" } else { 'Exited, nothing extracted' }); Seconds = [int]((Get-Date) - $t).TotalSeconds; Windows = $windowText })
                if ($count) { break }
            }
        }
        'Probe'
        {
            foreach ($sw in $cfg.Switches)
            {
                Write-Progress2 "Trying: $($cfg.FileName) $sw"
                $t = Get-Date
                $p = Start-Process -FilePath $installer -ArgumentList $sw -PassThru
                $done = Wait-Tree $p $cfg.TimeoutSeconds
                $windowText = if (-not $done) { Get-WindowText -ProcessIds (Get-LiveIds) } else { '' }
                if (-not $done) { Stop-Tree }
                $new = @(Get-UninstallEntries | Where-Object { $k = $_.Key; -not ($before.Uninstall | Where-Object Key -EQ $k) })
                $result = if (-not $done) { "Hung after $($cfg.TimeoutSeconds) s (waiting for a click?)" } elseif ($new) { "INSTALLED silently: $($new[0].DisplayName) $($new[0].DisplayVersion)" } else { 'Exited, nothing installed' }
                $attempts.Add([pscustomobject]@{ Switches = $sw; ExitCode = $(if ($done) { $p.ExitCode } else { $null }); Result = $result; Seconds = [int]((Get-Date) - $t).TotalSeconds; Windows = $windowText })
                if ($done -and $new) { break }
            }
        }
        default
        {
            if ($cfg.Mode -eq 'Record') { Write-Progress2 'Recording: click through the installer with the options you want - your answers are saved' }
            else { Write-Progress2 'Waiting for you: click through the installer in the sandbox window' }
            $p = if ($cfg.Arguments) { Start-Process -FilePath $installer -ArgumentList $cfg.Arguments -PassThru } else { Start-Process -FilePath $installer -PassThru }
            [void](Wait-Tree $p 0)
            $attempts.Add([pscustomobject]@{ Switches = "$($cfg.Arguments)"; ExitCode = $p.ExitCode; Result = $(if ($cfg.Mode -eq 'Record') { 'Recording finished' } else { 'Manual install finished' }); Seconds = [int]((Get-Date) - $script:t0).TotalSeconds; Windows = '' })
        }
    }

    if ($cfg.Mode -eq 'Record' -and $cfg.RecordUninstall)
    {
        $recInstalled = @(Get-UninstallEntries | Where-Object { $k = $_.Key; -not ($before.Uninstall | Where-Object Key -EQ $k) }) | Select-Object -First 1
        if ($recInstalled -and $recInstalled.UninstallString)
        {
            Write-Progress2 'Now record the UNINSTALL: click through the uninstall dialogs the way they should be answered'
            $exe, $a0 = Split-CommandLine $recInstalled.UninstallString
            $p = Start-Process -FilePath $exe -ArgumentList ("$a0 /r /f1`"C:\Cap\Results\Payload\uninstall.iss`"").Trim() -PassThru
            [void](Wait-Tree $p 0)
            $gone = -not (Get-UninstallEntries | Where-Object Key -EQ $recInstalled.Key)
            $uninstallAttempts.Add([pscustomobject]@{ Command = "$exe $a0 /r /f1 uninstall.iss"; ExitCode = $p.ExitCode; Seconds = 0; Windows = ''; Result = $(if ($gone) { 'Uninstall recorded (app removed)' } else { 'Uninstall recorded, but the app is still listed' }) })
            $installed = $recInstalled
        }
    }
    # Silent uninstall: try the vendor's quiet string, then the uninstaller with common switches, until the entry disappears.
    $installedNow = @(Get-UninstallEntries | Where-Object { $k = $_.Key; -not ($before.Uninstall | Where-Object Key -EQ $k) }) | Select-Object -First 1
    if ($installedNow) { $installed = $installedNow }
    if ($installedNow -and $cfg.ProbeUninstall -and $cfg.Mode -notin 'Help', 'Extract')
    {
        $candidates = New-Object System.Collections.Generic.List[object]
        if ($installed.WindowsInstaller -and $installed.Key -match '^\{') { $candidates.Add(@('msiexec.exe', "/x $($installed.Key) /qn /norestart")) }
        if ($installed.QuietUninstallString) { $candidates.Add((Split-CommandLine $installed.QuietUninstallString)) }
        if ($installed.UninstallString -and -not $installed.WindowsInstaller)
        {
            $exe, $args0 = Split-CommandLine $installed.UninstallString
            foreach ($s in '/S', '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART', '/quiet /norestart', '/uninstall /quiet /norestart', '/SILENT', '-silent', '/qn', '--uninstall -s', '-s', '/s')
            {
                $candidates.Add(@($exe, ("$args0 $s").Trim()))
            }
        }
        foreach ($c in $candidates)
        {
            if (-not (Get-UninstallEntries | Where-Object Key -EQ $installed.Key)) { break }
            Write-Progress2 "Silent uninstall: $($c[0]) $($c[1])"
            $t = Get-Date
            try { $p = Start-Process -FilePath $c[0] -ArgumentList $c[1] -PassThru -ErrorAction Stop } catch { $uninstallAttempts.Add([pscustomobject]@{ Command = "$($c[0]) $($c[1])"; Result = "Could not start: $($_.Exception.Message)"; ExitCode = $null }); continue }
            $done = Wait-Tree $p ([System.Math]::Min([int]$cfg.TimeoutSeconds, 180))
            $windowText = if (-not $done) { Get-WindowText -ProcessIds (Get-LiveIds) } else { '' }
            if (-not $done) { Stop-Tree }
            $gone = -not (Get-UninstallEntries | Where-Object Key -EQ $installed.Key)
            $uninstallAttempts.Add([pscustomobject]@{
                    Command = "$($c[0]) $($c[1])"; ExitCode = $(if ($done) { $p.ExitCode } else { $null }); Seconds = [int]((Get-Date) - $t).TotalSeconds; Windows = $windowText
                    Result = $(if ($gone -and $done) { 'REMOVED silently' } elseif (-not $done) { 'Hung (waiting for a click?)' } else { 'Exited, still installed' })
                })
            if ($gone) { break }
        }
    }
}
catch { $attempts.Add([pscustomobject]@{ Switches = ''; ExitCode = $null; Result = "Runner error: $($_.Exception.Message)"; Seconds = 0; Windows = '' }) }

Write-Progress2 'Taking the "after" snapshot'
Start-Sleep -Seconds 2
$after = Get-Snapshot
Get-EventSubscriber | Unregister-Event -ErrorAction SilentlyContinue
$diff = { param($a, $b) @($b | Where-Object { $a -notcontains $_ }) }
$newUninstall = @($after.Uninstall | Where-Object { $k = $_.Key; -not ($before.Uninstall | Where-Object Key -EQ $k) })
# What was installed even if it was removed again by the uninstall probe: keep the entry seen right after install.
if (-not $newUninstall -and $installed) { $newUninstall = @($installed) }
$newFolders = & $diff $before.Folders $after.Folders
$mainExes = foreach ($f in @($newFolders) + @($installed.InstallLocation | Where-Object { $_ -and (Test-Path $_) }))
{
    Get-ChildItem -LiteralPath $f -Filter *.exe -Recurse -Depth 2 -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '(?i)unins|uninst|setup|update|crash|helper|install' } |
        Sort-Object Length -Descending | Select-Object -First 3 | ForEach-Object { [pscustomobject]@{ Path = $_.FullName; FileVersion = $_.VersionInfo.FileVersion; ProductVersion = $_.VersionInfo.ProductVersion; SizeMB = [math]::Round($_.Length / 1MB, 1) } }
}
foreach ($l in 'C:\Windows\Logs', "$env:TEMP", 'C:\Windows\Temp') { Get-ChildItem $l -Filter *.log -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt $script:t0 -and $_.Length -lt 50MB } | Copy-Item -Destination $payloadDir -Force -ErrorAction SilentlyContinue }
[pscustomobject]@{
    Mode              = $cfg.Mode
    Installer         = $cfg.FileName
    Replay            = $cfg.Replay
    RecordType        = $cfg.RecordType
    Finished          = (Get-Date -Format 'yyyy-MM-dd HH:mm')
    Attempts          = $attempts
    UninstallAttempts = $uninstallAttempts
    Help              = $help
    Processes         = @($procs.Values | Where-Object { $_.CommandLine } | Sort-Object Seen)
    NewUninstall      = $newUninstall
    NewServices       = (& $diff $before.Services $after.Services)
    NewShortcuts      = (& $diff $before.Shortcuts $after.Shortcuts)
    NewFolders        = $newFolders
    NewTasks          = (& $diff $before.Tasks $after.Tasks)
    NewRegistryKeys   = @(& $diff $before.Registry $after.Registry | Select-Object -First 40)
    MainExecutables   = @($mainExes | Select-Object -First 6)
    Payload           = @(Get-ChildItem $payloadDir -File -ErrorAction SilentlyContinue | ForEach-Object {
            $n = $_.Name
            $src = Get-Content -LiteralPath "$out\payload-index.txt" -ErrorAction SilentlyContinue | Where-Object { $_ -like "$n`t*" } | Select-Object -Last 1
            [pscustomobject]@{ Name = $n; Original = $(if ($src) { ($src -split "`t", 2)[1] } else { $n }); SizeKB = [int]($_.Length / 1KB) }
        })
} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$out\capture.json" -Encoding UTF8
Write-Progress2 'Finished - results are in Packager Studio'
'@
}

function New-PKSCaptureSession
{
    <#
    .SYNOPSIS
        Prepares a Windows Sandbox session that watches an installer: -Mode Capture (you click through it) or Probe (tries switches).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$InstallerPath,
        [ValidateSet('Capture', 'Probe', 'Help', 'Record', 'Extract')][System.String]$Mode = 'Capture',
        [System.String[]]$Switches = @(),
        [System.String]$Arguments = '',
        [int]$TimeoutSeconds = 120,
        [int]$HelpSeconds = 12,
        [switch]$ProbeUninstall,
        [System.String]$Replay = '',
        [System.String]$RecordType = '',
        [switch]$RecordUninstall,
        [System.String]$WorkRoot = (Join-Path ([System.IO.Path]::GetTempPath()) 'PackagerStudio\Capture'),
        [switch]$NoNetwork
    )

    $file = Get-Item -LiteralPath $InstallerPath
    $folder = Join-Path $WorkRoot ("{0}-{1}-{2:yyyyMMdd-HHmmss}" -f $file.BaseName, $Mode, (Get-Date))
    $runner = Join-Path $folder 'Runner'
    $results = Join-Path $folder 'Results'
    New-Item -ItemType Directory -Path $runner, $results -Force | Out-Null
    $utf8 = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText((Join-Path $runner 'Capture-Installer.ps1'), (Get-PKSCaptureRunnerScript), $utf8)
    [ordered]@{ Mode = $Mode; FileName = $file.Name; Switches = @($Switches | Where-Object { $_ }); Arguments = $Arguments; TimeoutSeconds = $TimeoutSeconds; HelpSeconds = $HelpSeconds; ProbeUninstall = [bool]$ProbeUninstall; Replay = $Replay; RecordType = $RecordType; RecordUninstall = [bool]$RecordUninstall } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $runner 'capture.json') -Encoding UTF8
    $esc = { param($p) [System.Security.SecurityElement]::Escape($p) }
    $wsb = @(
        '<Configuration>'
        "  <Networking>$(if ($NoNetwork) { 'Disable' } else { 'Default' })</Networking>"
        '  <MappedFolders>'
        "    <MappedFolder><HostFolder>$(& $esc $file.DirectoryName)</HostFolder><SandboxFolder>C:\Cap\Installer</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>"
        "    <MappedFolder><HostFolder>$(& $esc $runner)</HostFolder><SandboxFolder>C:\Cap\Runner</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>"
        "    <MappedFolder><HostFolder>$(& $esc $results)</HostFolder><SandboxFolder>C:\Cap\Results</SandboxFolder><ReadOnly>false</ReadOnly></MappedFolder>"
        '  </MappedFolders>'
        '  <LogonCommand><Command>powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Normal -File C:\Cap\Runner\Capture-Installer.ps1</Command></LogonCommand>'
        '</Configuration>'
    ) -join "`r`n"
    $wsbPath = Join-Path $folder "$($file.BaseName)-$Mode.wsb"
    [System.IO.File]::WriteAllText($wsbPath, $wsb, (New-Object System.Text.UTF8Encoding($false)))
    [pscustomobject]@{
        Folder = $folder; WsbPath = $wsbPath; Mode = $Mode
        ResultFile = (Join-Path $results 'capture.json'); ProgressFile = (Join-Path $results 'progress.txt'); PayloadFolder = (Join-Path $results 'Payload'); ExtractFolder = (Join-Path $results 'Extract')
    }
}

function ConvertFrom-PKSCapture
{
    <#
    .SYNOPSIS
        Turns a capture.json into findings and ready-to-use PSADT lines (install, uninstall, detection).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Capture)

    $prop = { param($n) if ($Capture.PSObject.Properties[$n]) { @($Capture.$n | Where-Object { $null -ne $_ }) } else { @() } }
    $f = New-Object System.Collections.Generic.List[object]
    $add = { param($k, $v) $f.Add([pscustomobject]@{ Kind = $k; Value = [System.String]$v }) }
    foreach ($h in & $prop 'Help') { & $add 'Help screen' "$($h.Switch): $(if ($h.Text) { $h.Text } else { '(no window, no console output)' })" }
    foreach ($a in & $prop 'Attempts') { & $add 'Attempt' "$($a.Switches)  ->  $($a.Result)$(if ($null -ne $a.ExitCode) { " (exit $($a.ExitCode))" })$(if ($a.PSObject.Properties['Windows'] -and $a.Windows) { "`n    Window: $($a.Windows -replace "`n", ' | ')" })" }
    foreach ($a in & $prop 'UninstallAttempts') { & $add 'Uninstall try' "$($a.Command)  ->  $($a.Result)$(if ($null -ne $a.ExitCode) { " (exit $($a.ExitCode))" })" }
    foreach ($p in & $prop 'Processes') { & $add 'Process' $p.CommandLine }
    foreach ($u in & $prop 'NewUninstall') { & $add 'Installed' "$($u.DisplayName) $($u.DisplayVersion) [$($u.Key)] $(if ($u.WindowsInstaller) { '(MSI)' })" }
    foreach ($x in & $prop 'Payload') { & $add $(if ($x.Name -match '(?i)\.(iss|inf|properties)$') { 'Answer file' } else { 'Captured file' }) "$($x.Name) ($($x.SizeKB) KB)" }
    foreach ($e in & $prop 'MainExecutables') { & $add 'Main EXE' "$($e.Path)  version $($e.FileVersion)" }
    foreach ($s in & $prop 'NewServices') { & $add 'Service' $s }
    foreach ($s in & $prop 'NewShortcuts') { & $add 'Shortcut' $s }
    foreach ($s in & $prop 'NewTasks') { & $add 'Scheduled task' $s }
    foreach ($s in & $prop 'NewFolders') { & $add 'Folder' $s }
    foreach ($s in & $prop 'NewRegistryKeys') { & $add 'Registry key' $s }

    $code = New-Object System.Collections.Generic.List[string]
    $winner = & $prop 'Attempts' | Where-Object { $_.Result -like 'INSTALLED silently*' } | Select-Object -First 1
    $extracted = & $prop 'Attempts' | Where-Object { $_.Result -like 'EXTRACTED*' } | Select-Object -First 1
    $msiCalls = @(& $prop 'Processes' | Where-Object { $_.Name -match '^msiexec\.exe$' -and $_.CommandLine -match '(?i)/i\s|/package' })
    $capturedMsi = @(& $prop 'Payload' | Where-Object { $_.Name -match '(?i)\.msi$' } | Sort-Object SizeKB -Descending)
    $answer = @(& $prop 'Payload' | Where-Object { $_.Name -match '(?i)\.(iss|inf|properties)$' }) | Select-Object -First 1
    $code.Add('## Install')
    $uFirst = & $prop 'NewUninstall' | Select-Object -First 1
    $isRecord = $Capture.PSObject.Properties['RecordType'] -and $Capture.RecordType -eq 'InstallShield' -and (& $prop 'Payload' | Where-Object { $_.Name -ieq 'setup.iss' })
    if ($isRecord)
    {
        $hasUnIss = [bool](& $prop 'Payload' | Where-Object { $_.Name -ieq 'uninstall.iss' })
        $code.Clear()
        $code.Add('# Copy setup.iss' + $(if ($hasUnIss) { ' and uninstall.iss' }) + " (Open captured files) next to $($Capture.Installer) in Files.")
        $code.Add((Get-PKSInstallShieldScript -FileName $Capture.Installer -AppName $(if ($uFirst) { $uFirst.DisplayName } else { [System.IO.Path]::GetFileNameWithoutExtension($Capture.Installer) }) -UninstallString $(if ($uFirst -and $hasUnIss) { $uFirst.UninstallString } else { '' })))
        if ($uFirst) { $code.Add(''); $code.Add('## Detection'); $code.Add("Programs list name: '$($uFirst.DisplayName)*'  version >= $($uFirst.DisplayVersion)") }
        return [pscustomobject]@{ Findings = $f; Code = ($code -join "`r`n"); Extracted = $null; Winner = $null; UninstallWinner = $null; Installed = $uFirst; AnswerFile = (& $prop 'Payload' | Where-Object { $_.Name -ieq 'setup.iss' } | Select-Object -First 1) }
    }
    if ($Capture.PSObject.Properties['Replay'] -and $Capture.Replay -and $answer)
    {
        $code.Add("# Recorded answer file: copy $($answer.Name) (Open captured files) next to $($Capture.Installer) in Files")
        $code.Add($Capture.Replay)
    }
    if ($winner) { $code.Add("Start-ADTProcess -FilePath '$($Capture.Installer)' -ArgumentList '$($winner.Switches -replace "'", "''")'") }
    if ($capturedMsi)
    {
        $props = ''
        if ($msiCalls -and $msiCalls[0].CommandLine -match '(?i)\.msi"?\s+(.+)$') { $props = (($Matches[1] -split '\s+(?=[A-Z_][A-Z0-9_\.]*=)') | Where-Object { $_ -match '^[A-Z_][A-Z0-9_\.]*=' -and $_ -notmatch '^(ACTION|EXECUTEACTION|SECONDSEQUENCE|CLIENTUILEVEL|CLIENTPROCESSID|SOURCEDIR|REBOOT|ADDLOCAL=ALL$)' }) -join ' ' }
        $orig = if ($capturedMsi[0].PSObject.Properties['Original'] -and $capturedMsi[0].Original) { Split-Path -Path ($capturedMsi[0].Original -replace '\\', '/') -Leaf } else { $capturedMsi[0].Name -replace '^.*_', '' }
        $code.Add("# Or deploy the extracted MSI (captured: $($capturedMsi[0].Name)) - copy it to Files as '$orig':")
        $code.Add("Start-ADTMsiProcess -Action Install -FilePath '$orig'$(if ($props) { " -AdditionalArgumentList '$($props -replace "'", "''")'" })")
        if (@(& $prop 'Payload' | Where-Object { $_.Name -match '(?i)\.cab$' }).Count) { $code.Add('# The MSI uses external .cab files (captured too): copy them next to the MSI in Files.') }
    }
    if ($extracted -and $code.Count -eq 1) { $code.Add("# Extracted with: $($Capture.Installer) $($extracted.Switches) - see the Extract folder; package the MSI inside if there is one.") }
    if ($code.Count -eq 1) { $code.Add('# No silent switch found and no MSI captured - try "Capture help screens", "Record answer file", or the vendor documentation.') }

    $u = & $prop 'NewUninstall' | Select-Object -First 1
    $unWinner = & $prop 'UninstallAttempts' | Where-Object { $_.Result -eq 'REMOVED silently' } | Select-Object -First 1
    if ($u)
    {
        $code.Add(''); $code.Add('## Uninstall')
        $name = $u.DisplayName -replace "'", "''"
        if ($u.WindowsInstaller -and $u.Key -match '^\{[0-9A-Fa-f\-]{36}\}$') { $code.Add("Start-ADTMsiProcess -Action Uninstall -ProductCode '$($u.Key)'") }
        elseif ($unWinner)
        {
            $extra = ''
            $base = [System.String]$u.UninstallString
            if ($base -match '^\s*"([^"]+)"\s*(.*)$' -or $base -match '^\s*(\S+\.exe)\s*(.*)$') { $baseArgs = $Matches[2].Trim() } else { $baseArgs = '' }
            if ($unWinner.Command -match '^(.+?\.exe)\s*(.*)$') { $extra = $Matches[2].Trim(); if ($baseArgs -and $extra.StartsWith($baseArgs)) { $extra = $extra.Substring($baseArgs.Length).Trim() } }
            $code.Add("# Verified in the sandbox: $($unWinner.Command)")
            $code.Add("Uninstall-ADTApplication -Name '$name' -ApplicationType EXE$(if ($extra) { " -ArgumentList '$($extra -replace "'", "''")'" })")
        }
        elseif ($u.QuietUninstallString) { $code.Add("# QuietUninstallString: $($u.QuietUninstallString)"); $code.Add("Uninstall-ADTApplication -Name '$name' -ApplicationType EXE") }
        else { $code.Add("# UninstallString: $($u.UninstallString)  (no silent switch verified - test it)"); $code.Add("Uninstall-ADTApplication -Name '$name' -ApplicationType EXE -ArgumentList '/S'") }

        $code.Add(''); $code.Add('## Detection (wizard: "Programs list", "MSI Product Code" or "File")')
        if ($u.WindowsInstaller -and $u.Key -match '^\{') { $code.Add("MSI Product Code: $($u.Key)") } else { $code.Add("Programs list name: '$($u.DisplayName)*'  version >= $($u.DisplayVersion)") }
        $exe = & $prop 'MainExecutables' | Where-Object { $_.FileVersion } | Select-Object -First 1
        if ($exe) { $code.Add("File: $($exe.Path -replace '^C:\\Program Files \(x86\)', '%ProgramFiles(x86)%' -replace '^C:\\Program Files', '%ProgramFiles%')  version >= $($exe.FileVersion)") }
    }
    [pscustomobject]@{ Findings = $f; Code = ($code -join "`r`n"); Extracted = $extracted; Winner = $winner; UninstallWinner = $unWinner; Installed = $u; AnswerFile = $answer }
}
#endregion

#region ------------------------------------------------------------ Reverse engineering: file identity & MSI inspector
function Get-PKSFileIdentity
{
    <#
    .SYNOPSIS
        Who made the file and how it behaves: version resources, signer, requested execution level (manifest), SHA256.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $file = Get-Item -LiteralPath $Path
    $vi = $null; try { $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($file.FullName) } catch { $vi = $null }
    $s = Read-PKSFileSample -Path $file.FullName
    $manifest = ''
    $m = [regex]::Match($s.Head, '<assembly[\s\S]{0,20000}?</assembly>', 'IgnoreCase')
    if ($m.Success) { $manifest = $m.Value }
    $level = if ($manifest -match 'requestedExecutionLevel[^>]*level\s*=\s*["'']([^"'']+)') { $Matches[1] } else { '' }
    $sig = $null
    if (Get-Command -Name Get-AuthenticodeSignature -ErrorAction SilentlyContinue) { try { $sig = Get-AuthenticodeSignature -FilePath $file.FullName } catch { $sig = $null } }
    $signer = if ($sig -and $sig.SignerCertificate) { $sig.SignerCertificate.Subject -replace '^CN="?([^",]+)"?.*$', '$1' } else { '' }

    $notes = New-Object System.Collections.Generic.List[string]
    switch ($level)
    {
        'asInvoker' { $notes.Add('Does not ask for admin rights: probably a per-user installer (installs under %LOCALAPPDATA%). In SYSTEM context it lands in the system profile - look for a machine-wide/MSI version or install in user context.') }
        'requireAdministrator' { $notes.Add('Requests admin rights: machine-wide install expected (fine in SYSTEM context).') }
        'highestAvailable' { $notes.Add('Elevates when it can: in SYSTEM it installs machine-wide, for a standard user it may install per-user.') }
    }
    $desc = "$($vi.FileDescription) $($vi.InternalName) $($vi.OriginalFilename) $($vi.Comments)"
    $tech = @{
        'InstallShield'       = 'InstallShield launcher: /s /v"/qn" for MSI-based, /r + /s /f1 (answer file) for InstallScript.'
        'Inno Setup'          = 'Inno Setup: /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-.'
        'Nullsoft|NSIS'       = 'NSIS: /S (capital S).'
        'Advanced Installer'  = 'Advanced Installer: /exenoui /qn.'
        'WiX|Burn|Bootstrapper' = 'WiX Burn bundle: /quiet /norestart, -layout to extract.'
        'InstallAware'        = 'InstallAware: /s; MSI inside can be extracted with /extract_all:<dir>.'
        'Wise'                = 'Wise: /s.'
        'Setup Factory'       = 'Setup Factory: /S.'
        'InstallAnywhere|LaunchAnywhere' = 'InstallAnywhere: -i silent, record -r installer.properties.'
        'Squirrel|Update\.exe' = 'Squirrel: --silent, per-user only.'
    }
    foreach ($k in $tech.Keys) { if ($desc -match $k) { $notes.Add("Version info mentions '$($Matches[0])': $($tech[$k])") } }
    if ($sig -and $sig.Status -ne 'Valid') { $notes.Add("Signature: $($sig.Status) - check where this file comes from.") }

    $sha = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    [pscustomobject]@{
        FileName        = $file.Name
        FileDescription = $vi.FileDescription
        ProductName     = $vi.ProductName
        ProductVersion  = $vi.ProductVersion
        FileVersion     = $vi.FileVersion
        CompanyName     = $vi.CompanyName
        OriginalFilename = $vi.OriginalFilename
        InternalName    = $vi.InternalName
        ExecutionLevel  = $level
        SignatureStatus = $(if ($sig) { [System.String]$sig.Status } else { 'Not checked' })
        Signer          = $signer
        SHA256          = $sha
        Notes           = @($notes)
    }
}

function Get-PKSCustomActionRisk
{
    <#
    .SYNOPSIS
        Explains an MSI custom action type (number from the CustomAction table) and what it means for a silent SYSTEM install.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][int]$Type)

    $base = $Type -band 0x3F
    $kind = switch ($base)
    {
        1 { 'DLL (stored in Binary)' } 17 { 'DLL (installed file)' } 2 { 'EXE (stored in Binary)' } 18 { 'EXE (installed file)' }
        34 { 'EXE (in a folder)' } 50 { 'EXE (path in a property)' } 19 { 'Error message - stops the install' }
        5 { 'JScript (Binary)' } 6 { 'VBScript (Binary)' } 21 { 'JScript (file)' } 22 { 'VBScript (file)' } 37 { 'JScript (inline)' } 38 { 'VBScript (inline)' }
        53 { 'JScript (property)' } 54 { 'VBScript (property)' } 35 { 'Set folder' } 51 { 'Set property' } 7 { 'Nested MSI' } 23 { 'Nested MSI (source)' } 39 { 'Nested MSI (advertised)' }
        default { "Type $base" }
    }
    $deferred = [bool]($Type -band 0x400)
    $noImpersonate = [bool]($Type -band 0x800)
    $risk = 'Low'; $note = ''
    if ($base -in 5, 6, 21, 22, 37, 38, 53, 54) { $risk = 'High'; $note = 'Script custom action: breaks when VBScript is disabled (deprecated in Windows 11 24H2+) and often fails in SYSTEM context.' }
    elseif ($base -in 2, 18, 34, 50) { $risk = 'Medium'; $note = 'Runs an EXE: may show a window, need network or hang silently - check it in the Sandbox capture.' }
    elseif ($base -eq 19) { $risk = 'High'; $note = 'Shows an error and aborts when its condition is true - read the condition in InstallExecuteSequence.' }
    elseif ($base -in 7, 23, 39) { $risk = 'Medium'; $note = 'Nested MSI: deprecated, uninstall is often incomplete.' }
    elseif ($base -in 1, 17) { $risk = 'Low'; $note = 'DLL: usually vendor logic (licence check, prerequisite check).' }
    if ($deferred -and -not $noImpersonate -and $base -notin 35, 51) { $note += ' Deferred but impersonated: runs as the user who started the install (SYSTEM in Intune).' }
    [pscustomobject]@{ Kind = $kind; Deferred = $deferred; NoImpersonate = $noImpersonate; Risk = $risk; Note = $note.Trim() }
}

function Invoke-PKSMsiQuery
{
    # Rows of an MSI SQL query as objects (Windows Installer COM, Windows only). Columns = the names after SELECT.
    param([Parameter(Mandatory = $true)]$Database, [Parameter(Mandatory = $true)][System.String]$Query, [Parameter(Mandatory = $true)][System.String[]]$Columns)
    $call = { param($o, $n, $a) $o.GetType().InvokeMember($n, 'InvokeMethod', $null, $o, $a) }
    $get = { param($o, $n, $a) $o.GetType().InvokeMember($n, 'GetProperty', $null, $o, $a) }
    try { $view = & $call $Database 'OpenView' @($Query) } catch { return }   # table missing in this MSI
    try
    {
        [void](& $call $view 'Execute' $null)
        while ($null -ne ($rec = & $call $view 'Fetch' $null))
        {
            $row = [ordered]@{}
            for ($i = 0; $i -lt $Columns.Count; $i++) { $row[$Columns[$i]] = & $get $rec 'StringData' @($i + 1) }
            [pscustomobject]$row
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($rec)
        }
    }
    finally
    {
        try { [void](& $call $view 'Close' $null) } catch { $null = $_ }
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($view)
    }
}

function Get-PKSMsiDetails
{
    <#
    .SYNOPSIS
        Inside an MSI (Windows only): properties, features, custom actions with risk, launch conditions,
        actions that only run in the UI sequence (skipped by /qn), services, shortcuts, upgrade codes.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $installer = New-Object -ComObject WindowsInstaller.Installer
    try
    {
        $db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @((Resolve-Path -LiteralPath $Path).ProviderPath, 0))
        $props = @(Invoke-PKSMsiQuery $db 'SELECT `Property`, `Value` FROM `Property`' 'Property', 'Value')
        $features = @(Invoke-PKSMsiQuery $db 'SELECT `Feature`, `Title`, `Level`, `Feature_Parent` FROM `Feature`' 'Feature', 'Title', 'Level', 'Parent')
        $ca = @(Invoke-PKSMsiQuery $db 'SELECT `Action`, `Type`, `Source`, `Target` FROM `CustomAction`' 'Action', 'Type', 'Source', 'Target')
        $exec = @(Invoke-PKSMsiQuery $db 'SELECT `Action`, `Condition` FROM `InstallExecuteSequence`' 'Action', 'Condition')
        $uiSeq = @(Invoke-PKSMsiQuery $db 'SELECT `Action`, `Condition` FROM `InstallUISequence`' 'Action', 'Condition')
        $launch = @(Invoke-PKSMsiQuery $db 'SELECT `Condition`, `Description` FROM `LaunchCondition`' 'Condition', 'Description')
        $services = @(Invoke-PKSMsiQuery $db 'SELECT `Name`, `DisplayName`, `StartType` FROM `ServiceInstall`' 'Name', 'DisplayName', 'StartType')
        $shortcuts = @(Invoke-PKSMsiQuery $db 'SELECT `Shortcut`, `Name`, `Directory_` FROM `Shortcut`' 'Shortcut', 'Name', 'Directory')
        $upgrade = @(Invoke-PKSMsiQuery $db 'SELECT `UpgradeCode`, `VersionMin`, `VersionMax`, `Attributes`, `ActionProperty` FROM `Upgrade`' 'UpgradeCode', 'VersionMin', 'VersionMax', 'Attributes', 'ActionProperty')
        $files = @(Invoke-PKSMsiQuery $db 'SELECT `File` FROM `File`' 'File').Count
        $regs = @(Invoke-PKSMsiQuery $db 'SELECT `Registry` FROM `Registry`' 'Registry').Count
        $media = @(Invoke-PKSMsiQuery $db 'SELECT `DiskId`, `Cabinet` FROM `Media`' 'DiskId', 'Cabinet')
        $si = $db.GetType().InvokeMember('SummaryInformation', 'GetProperty', $null, $db, @(0))
        $template = $si.GetType().InvokeMember('Property', 'GetProperty', $null, $si, @(7))
        $wordCount = [int]$si.GetType().InvokeMember('Property', 'GetProperty', $null, $si, @(15))
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($si)
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($db)
    }
    finally
    {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
        [System.GC]::Collect(); [System.GC]::WaitForPendingFinalizers()
    }
    ConvertTo-PKSMsiReport -Properties $props -Features $features -CustomActions $ca -ExecuteSequence $exec -UISequence $uiSeq -LaunchConditions $launch `
        -Services $services -Shortcuts $shortcuts -Upgrade $upgrade -FileCount $files -RegistryCount $regs -Media $media -Template $template -WordCount $wordCount
}

function ConvertTo-PKSMsiReport
{
    <#
    .SYNOPSIS
        Builds the MSI inspector report from raw table rows (separate from COM so it can be tested anywhere).
    #>
    [CmdletBinding()]
    param($Properties = @(), $Features = @(), $CustomActions = @(), $ExecuteSequence = @(), $UISequence = @(), $LaunchConditions = @(),
        $Services = @(), $Shortcuts = @(), $Upgrade = @(), [int]$FileCount, [int]$RegistryCount, $Media = @(), [System.String]$Template, [int]$WordCount)

    $p = @{}; foreach ($r in $Properties) { $p[$r.Property] = $r.Value }
    $execNames = @($ExecuteSequence | ForEach-Object Action)
    $caRows = foreach ($c in $CustomActions)
    {
        $risk = Get-PKSCustomActionRisk -Type ([int]$c.Type)
        $inExec = $execNames -contains $c.Action
        $uiOnly = -not $inExec -and (@($UISequence | ForEach-Object Action) -contains $c.Action)
        $cond = ($ExecuteSequence + $UISequence | Where-Object Action -EQ $c.Action | Select-Object -First 1).Condition
        $note = $risk.Note
        if ($uiOnly) { $note = ('Runs only in the UI sequence: skipped with /qn - if it sets a property (' + $c.Source + '), pass that property yourself. ' + $note).Trim() }
        [pscustomobject]@{ Action = $c.Action; Type = [int]$c.Type; Kind = $risk.Kind; Risk = $(if ($uiOnly -and $risk.Risk -eq 'Low') { 'Medium' } else { $risk.Risk }); UIOnly = $uiOnly; Condition = $cond; Source = $c.Source; Target = $c.Target; Note = $note }
    }
    $caRows = @($caRows | Sort-Object @{ Expression = { @{ High = 0; Medium = 1; Low = 2 }[$_.Risk] } }, Action)
    # Public properties (UPPERCASE) are the ones you can set on the command line or in a transform.
    $public = @($Properties | Where-Object { $_.Property -cmatch '^[A-Z][A-Z0-9_\.]*$' -and $_.Property -notin 'ProductCode', 'UpgradeCode' } | Sort-Object Property)
    $interesting = @($public | Where-Object { $_.Property -match 'LICEN|SERIAL|KEY|SERVER|URL|HOST|PORT|UPDATE|AUTO|DESKTOP|SHORTCUT|INSTALLDIR|INSTALLFOLDER|INSTALLLOCATION|APPDIR|TARGETDIR|EULA|ACCEPT|TELEMETRY|LAUNCH|START|LANG' })
    $platform = if ($Template -match '^(x64|Intel64|Arm64|Intel|Arm)') { $Matches[1] } else { $Template }
    $warnings = New-Object System.Collections.Generic.List[string]
    if ($p['ALLUSERS'] -ne '1' -and $p['ALLUSERS'] -ne '2') { $warnings.Add("ALLUSERS is '$($p['ALLUSERS'])': pass ALLUSERS=1 for a machine-wide install.") }
    if ($p['MSIINSTALLPERUSER'] -eq '1') { $warnings.Add('MSIINSTALLPERUSER=1: per-user by default - pass ALLUSERS=1 MSIINSTALLPERUSER="" for machine-wide.') }
    if (@($caRows | Where-Object Risk -EQ 'High').Count) { $warnings.Add("$(@($caRows | Where-Object Risk -EQ 'High').Count) high-risk custom action(s) - see the list.") }
    if (@($caRows | Where-Object UIOnly).Count) { $warnings.Add('Some custom actions only run in the UI: a /qn install skips them (classic cause of "works by double-click, fails silently").') }
    if ($LaunchConditions) { $warnings.Add("Launch conditions (install refuses to start if false): " + (($LaunchConditions | ForEach-Object { "[$($_.Condition)] $($_.Description)" }) -join '; ')) }
    if (($WordCount -band 2) -eq 0 -and -not ($Media | Where-Object { $_.Cabinet -like '#*' }) -and ($Media | Where-Object Cabinet)) { $warnings.Add('External .cab files: keep them next to the MSI in Files.') }
    [pscustomobject]@{
        ProductName      = $p['ProductName']; ProductVersion = $p['ProductVersion']; Manufacturer = $p['Manufacturer']
        ProductCode      = $p['ProductCode']; UpgradeCode = $p['UpgradeCode']; Platform = $platform; AllUsers = $p['ALLUSERS']
        Features         = @($Features | Sort-Object Feature); CustomActions = $caRows; PublicProperties = $public; InterestingProperties = $interesting
        LaunchConditions = @($LaunchConditions); Services = @($Services); Shortcuts = @($Shortcuts); Upgrade = @($Upgrade)
        FileCount        = $FileCount; RegistryCount = $RegistryCount; Warnings = @($warnings)
        AddLocalHint     = $(if ($Features) { 'ADDLOCAL=' + ((@($Features | Where-Object { [int]$_.Level -gt 0 -and [int]$_.Level -le 3 } | ForEach-Object Feature)) -join ',') } else { '' })
    }
}

function ConvertFrom-PKSPropertyLines
{
    <#
    .SYNOPSIS
        Parses "PROPERTY=Value" lines (comments with #, blank lines ignored) into an ordered dictionary.
    #>
    [CmdletBinding()]
    param([System.String]$Text)
    $h = [ordered]@{}
    foreach ($line in ($Text -split "`r?`n"))
    {
        $l = $line.Trim()
        if (-not $l -or $l.StartsWith('#')) { continue }
        if ($l -notmatch '^([A-Za-z_][A-Za-z0-9_\.]*)\s*=\s*(.*)$') { throw "Not PROPERTY=Value: '$l'" }
        $name = $Matches[1]; $v = $Matches[2].Trim()
        if ($v -match '^"(.*)"$') { $v = $Matches[1] }
        if ($v.Contains("'")) { throw "Single quotes are not allowed in MSI values: $name" }
        $h[$name] = $v
    }
    return $h
}

function Initialize-PKSMsiNative
{
    # msi.dll API used to build transforms (Windows only). Loaded once per session.
    if ('PKS.MsiNative' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace PKS {
    public static class MsiNative {
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] public static extern uint MsiOpenDatabase(string szDatabasePath, IntPtr szPersist, out IntPtr phDatabase);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] public static extern uint MsiDatabaseOpenView(IntPtr hDatabase, string szQuery, out IntPtr phView);
        [DllImport("msi.dll")] public static extern uint MsiViewExecute(IntPtr hView, IntPtr hRecord);
        [DllImport("msi.dll")] public static extern uint MsiViewClose(IntPtr hView);
        [DllImport("msi.dll")] public static extern uint MsiCloseHandle(IntPtr hAny);
        [DllImport("msi.dll")] public static extern uint MsiDatabaseCommit(IntPtr hDatabase);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] public static extern uint MsiDatabaseGenerateTransform(IntPtr hDatabase, IntPtr hDatabaseReference, string szTransformFile, int iReserved1, int iReserved2);
        [DllImport("msi.dll", CharSet = CharSet.Unicode)] public static extern uint MsiCreateTransformSummaryInfo(IntPtr hDatabase, IntPtr hDatabaseReference, string szTransformFile, int iErrorConditions, int iValidation);
        public static void Check(uint result, string what) {
            if (result != 0) { throw new InvalidOperationException(what + " failed with Windows Installer error " + result); }
        }
        public static void Exec(IntPtr hDatabase, string sql) {
            IntPtr view;
            Check(MsiDatabaseOpenView(hDatabase, sql, out view), "MsiDatabaseOpenView (" + sql + ")");
            try { Check(MsiViewExecute(view, IntPtr.Zero), "MsiViewExecute (" + sql + ")"); }
            finally { MsiViewClose(view); MsiCloseHandle(view); }
        }
    }
}
"@
}

function New-PKSMsiTransform
{
    <#
    .SYNOPSIS
        Creates a transform (.mst) that sets MSI properties (Windows only). The original MSI is never modified.
    .EXAMPLE
        New-PKSMsiTransform -MsiPath .\app.msi -Properties @{ ALLUSERS = '1'; AUTOUPDATE = '0' }
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][System.String]$MsiPath,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Properties,
        [System.String]$OutputPath
    )

    $msi = (Resolve-Path -LiteralPath $MsiPath).ProviderPath
    if (-not $OutputPath) { $OutputPath = [System.IO.Path]::ChangeExtension($msi, '.mst') }
    if (-not $PSCmdlet.ShouldProcess($OutputPath, 'Create transform')) { return }
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ("pks-mst-{0}.msi" -f [guid]::NewGuid().ToString('N'))
    Copy-Item -LiteralPath $msi -Destination $work -Force
    (Get-Item -LiteralPath $work).IsReadOnly = $false
    # Existing property names are read with the COM reader (read-only); the transform itself is built with the
    # native msi.dll API: handles only, no COM object marshalling (COM gave DISP_E_TYPEMISMATCH on GenerateTransform).
    $existing = @()
    $installer = New-Object -ComObject WindowsInstaller.Installer
    try
    {
        $db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($msi, 0))
        $existing = @(Invoke-PKSMsiQuery $db 'SELECT `Property` FROM `Property`' 'Property' | ForEach-Object Property)
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($db)
    }
    finally
    {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
        [System.GC]::Collect(); [System.GC]::WaitForPendingFinalizers()
    }
    Initialize-PKSMsiNative
    $hOrig = [IntPtr]::Zero; $hCopy = [IntPtr]::Zero
    try
    {
        [PKS.MsiNative]::Check([PKS.MsiNative]::MsiOpenDatabase($msi, [IntPtr]0, [ref]$hOrig), 'MsiOpenDatabase (original)')
        [PKS.MsiNative]::Check([PKS.MsiNative]::MsiOpenDatabase($work, [IntPtr]1, [ref]$hCopy), 'MsiOpenDatabase (copy)')
        foreach ($k in $Properties.Keys)
        {
            $v = [System.String]$Properties[$k]
            $sql = if ($existing -ccontains $k) { "UPDATE ``Property`` SET ``Value`` = '$v' WHERE ``Property`` = '$k'" } else { "INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('$k', '$v')" }
            [PKS.MsiNative]::Exec($hCopy, $sql)
        }
        [PKS.MsiNative]::Check([PKS.MsiNative]::MsiDatabaseCommit($hCopy), 'MsiDatabaseCommit')
        if (Test-Path -LiteralPath $OutputPath) { Remove-Item -LiteralPath $OutputPath -Force }
        [PKS.MsiNative]::Check([PKS.MsiNative]::MsiDatabaseGenerateTransform($hCopy, $hOrig, $OutputPath, 0, 0), 'MsiDatabaseGenerateTransform')
        [PKS.MsiNative]::Check([PKS.MsiNative]::MsiCreateTransformSummaryInfo($hCopy, $hOrig, $OutputPath, 0, 0), 'MsiCreateTransformSummaryInfo')
    }
    finally
    {
        if ($hCopy -ne [IntPtr]::Zero) { [void][PKS.MsiNative]::MsiCloseHandle($hCopy) }
        if ($hOrig -ne [IntPtr]::Zero) { [void][PKS.MsiNative]::MsiCloseHandle($hOrig) }
        Remove-Item -LiteralPath $work -Force -ErrorAction SilentlyContinue
    }
    return $OutputPath
}

function Get-PKSRecordArguments
{
    <#
    .SYNOPSIS
        How to record an answer file for a technology (inside the sandbox) and how to replay it with PSADT.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Type, [System.String]$FileName = 'setup.exe')
    $dir = 'C:\Cap\Results\Payload'
    switch ($Type)
    {
        'InstallShield' { [pscustomobject]@{ Arguments = "/r /f1`"$dir\setup.iss`""; AnswerFile = 'setup.iss'; Replay = "Start-ADTProcess -FilePath '$FileName' -ArgumentList `"/s /f1```"`$(`$adtSession.DirFiles)\setup.iss```" /f2```"`$(`$adtSession.DirFiles)\setup.log```"`"" } }
        'InnoSetup' { [pscustomobject]@{ Arguments = "/SAVEINF=`"$dir\setup.inf`""; AnswerFile = 'setup.inf'; Replay = "Start-ADTProcess -FilePath '$FileName' -ArgumentList `"/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /LOADINF=```"`$(`$adtSession.DirFiles)\setup.inf```"`"" } }
        'InstallAnywhere' { [pscustomobject]@{ Arguments = "-r `"$dir\installer.properties`""; AnswerFile = 'installer.properties'; Replay = "Start-ADTProcess -FilePath '$FileName' -ArgumentList `"-i silent -f ```"`$(`$adtSession.DirFiles)\installer.properties```"`"" } }
        default { $null }
    }
}
#endregion

#region ------------------------------------------------------------ Reverse engineering: extraction by technology
$Script:InnoExtract = @{
    Url    = 'https://github.com/dscharrer/innoextract/releases/download/1.9/innoextract-1.9-windows.zip'
    Sha256 = '6989342C9B026A00A72A38F23B62A8E6A22CC5DE69805CF47D68AC2FEC993065'
    MaxInno = [version]'6.1.99'
}

function Get-PKSInnoVersion
{
    <#
    .SYNOPSIS
        Inno Setup version that built the installer (from the "Inno Setup Setup Data (x.y.z)" marker), or $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)
    $s = Read-PKSFileSample -Path $Path
    $m = [regex]::Match($s.Head + $s.Tail, 'Inno Setup Setup Data \((\d+\.\d+\.\d+)')
    if ($m.Success) { return $m.Groups[1].Value } else { return $null }
}

function Get-PKSExtractPlan
{
    <#
    .SYNOPSIS
        Best extraction for the installer technology: read-only tools on this PC first, then switches that make the
        setup extract itself - those run only in Windows Sandbox (C:\Cap\Results\Extract).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path, [System.String]$Type)

    if (-not $Type) { $Type = (Get-PKSInstallerInfo -Path $Path).Type }
    $file = Split-Path -Path $Path -Leaf
    $sb = 'C:\Cap\Results\Extract'
    $host_ = New-Object System.Collections.Generic.List[object]
    $sandbox = New-Object System.Collections.Generic.List[object]
    $notes = New-Object System.Collections.Generic.List[string]
    $h = { param($tool, $desc) $host_.Add([pscustomobject]@{ Tool = $tool; Description = $desc }) }
    $s = { param($a, $desc) $sandbox.Add([pscustomobject]@{ Arguments = $a; Description = $desc }) }
    switch ($Type)
    {
        'InnoSetup'
        {
            $v = Get-PKSInnoVersion -Path $Path
            $supported = -not $v -or ([version]$v -le $Script:InnoExtract.MaxInno)
            if ($v) { $notes.Add("Built with Inno Setup $v.") }
            if ($supported) { & $h 'innoextract' 'innoextract reads the Inno archive (read-only) - files and folder structure.' }
            else { $notes.Add("innoextract 1.9 reads Inno Setup up to 6.1 - this one is newer, so the sandbox installs it into a folder instead.") }
            & $s "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /NOICONS /DIR=`"$sb`"" 'Silent install into the Extract folder (in the sandbox), gives the installed files.'
        }
        'MSI' { & $h 'msiexec-admin' 'Administrative image (msiexec /a): unpacks every file of the MSI, no custom actions run.' }
        'WixBurn'
        {
            & $s "-layout `"$sb`" /quiet" 'Burn layout: every MSI and prerequisite of the bundle (may download them).'
            & $h '7zip' '7-Zip sometimes opens the attached container.'
        }
        'InstallShield'
        {
            $isk = Get-PKSInstallShieldKind -Path $Path
            $notes.Add("InstallShield project: $($isk.Kind). $($isk.Advice)")
            if ($isk.Kind -eq 'InstallScript')
            {
                & $h '7zip' '7-Zip opens some InstallScript packages (data1.cab / data1.hdr inside).'
                break
            }
            & $s "/a /s /v`"/qn TARGETDIR=\`"$sb\`"`"" 'Administrative install of the embedded MSI into the Extract folder.'
            & $s "/s /x /b`"$sb`" /v`"/qn`"" 'Older InstallShield: extract the MSI and its cabs (/x /b).'
            & $h '7zip' '7-Zip opens some InstallShield packages.'
            $notes.Add('InstallShield also unpacks its MSI to %TEMP% during any run - the sandbox copies it.')
        }
        'AdvancedInstaller'
        {
            & $s "/extract:`"$sb`"" 'Advanced Installer bootstrapper extracts the MSI and files.'
            & $s "/x `"$sb`"" 'Older Advanced Installer syntax.'
        }
        'SetupFactory' { & $h '7zip' '7-Zip opens some Setup Factory packages.'; $notes.Add('Setup Factory has no extract switch; use "Watch a manual install" to catch what it unpacks.') }
        default { & $h '7zip' '7-Zip opens NSIS, 7-Zip self-extractors, CAB, ZIP, Squirrel and many wrappers (read-only).' }
    }
    if ($Type -notin 'MSI', 'NSIS', 'SevenZipSfx', 'Unknown', 'Squirrel', 'Wise', 'SetupFactory', 'WixBurn', 'InstallShield' -and -not ($host_ | Where-Object Tool -EQ '7zip')) { & $h '7zip' 'Fallback: 7-Zip (read-only).' }
    [pscustomobject]@{ Type = $Type; FileName = $file; Host = $host_.ToArray(); Sandbox = $sandbox.ToArray(); Notes = $notes.ToArray() }
}

function Get-PKSInnoExtract
{
    <#
    .SYNOPSIS
        Path of innoextract.exe: downloaded once from the official GitHub release, SHA256 checked, kept per user.
    #>
    [CmdletBinding()]
    param([System.String]$ToolsRoot = (Join-Path ([System.Environment]::GetFolderPath('LocalApplicationData')) 'PackagerStudio\Tools'))
    $dir = Join-Path $ToolsRoot 'innoextract-1.9'
    $exe = Join-Path $dir 'innoextract.exe'
    if (Test-Path -LiteralPath $exe) { return $exe }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $zip = Join-Path $dir 'innoextract.zip'
    Invoke-WebRequest -Uri $Script:InnoExtract.Url -OutFile $zip -UseBasicParsing -UserAgent 'PackagerStudio'
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if ($hash -ne $Script:InnoExtract.Sha256) { Remove-Item -LiteralPath $zip -Force; throw "innoextract download rejected: SHA256 $hash does not match the expected release." }
    Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
    Remove-Item -LiteralPath $zip -Force
    if (-not (Test-Path -LiteralPath $exe)) { throw 'innoextract.exe not found in the downloaded archive.' }
    return $exe
}

function Invoke-PKSHostExtraction
{
    <#
    .SYNOPSIS
        Runs the read-only extraction tools of a plan on this PC (innoextract, msiexec /a, 7-Zip) until one gives files.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Plan, [Parameter(Mandatory = $true)][System.String]$Path, [Parameter(Mandatory = $true)][System.String]$Destination)

    $log = New-Object System.Collections.Generic.List[string]
    $used = $null
    foreach ($step in $Plan.Host)
    {
        $target = Join-Path $Destination $step.Tool
        if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        try
        {
            switch ($step.Tool)
            {
                'innoextract'
                {
                    $ie = Get-PKSInnoExtract
                    $out = & $ie --extract --output-dir $target --collisions rename $Path 2>&1 | Out-String
                    $log.Add("innoextract (exit $LASTEXITCODE): $(($out -split "`n" | Select-Object -Last 3) -join ' ')")
                }
                'msiexec-admin'
                {
                    $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/a `"$Path`" /qn TARGETDIR=`"$target`" /l*v `"$Destination\msiexec-admin.log`"" -Wait -PassThru
                    $log.Add("msiexec /a (exit $($p.ExitCode))")
                }
                '7zip'
                {
                    $sevenZip = @("$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe") | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
                    if (-not $sevenZip) { $log.Add('7-Zip not installed on this PC - skipped.'); continue }
                    $out = & $sevenZip x $Path "-o$target" -y 2>&1 | Out-String
                    $log.Add("7-Zip (exit $LASTEXITCODE)")
                }
            }
        }
        catch { $log.Add("$($step.Tool) failed: $($_.Exception.Message)") }
        $files = @(Get-ChildItem -LiteralPath $target -Recurse -File -ErrorAction SilentlyContinue)
        if ($files.Count) { $used = $step.Tool; break }
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    $folder = if ($used) { Join-Path $Destination $used } else { $null }
    $all = if ($folder) { @(Get-ChildItem -LiteralPath $folder -Recurse -File) } else { @() }
    [pscustomobject]@{
        Ok          = [bool]$used
        Tool        = $used
        Folder      = $folder
        Count       = $all.Count
        Msi         = ($all | Where-Object Extension -EQ '.msi' | Sort-Object Length -Descending | Select-Object -First 1 | ForEach-Object FullName)
        Interesting = @($all | Where-Object { $_.Extension -in '.msi', '.mst', '.msp', '.cab', '.iss', '.exe', '.dll' } | Sort-Object Length -Descending | Select-Object -First 15 | ForEach-Object { "$($_.FullName.Substring($folder.Length + 1))  ($([math]::Round($_.Length / 1MB, 1)) MB)" })
        Log         = @($log)
    }
}
#endregion

#region ------------------------------------------------------------ InstallShield (InstallScript) support
function Get-PKSInstallShieldKind
{
    <#
    .SYNOPSIS
        Which InstallShield project an EXE is: BasicMSI (MSI inside), InstallScriptMSI (MSI + InstallScript) or InstallScript (no MSI - answer file only).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    $s = Read-PKSFileSample -Path $Path
    $text = $s.Head + $s.Tail
    $wide = ($text -replace '\x00', '')
    $ole = -join ([char[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1))
    $oleAt = $text.IndexOf($ole, [System.StringComparison]::Ordinal)
    $hasMsi = ($oleAt -gt 0) -or ($wide -match '(?i)PackageName\s*=\s*[^\r\n]+\.msi|MsiVersion\s*=')
    $hasScript = $wide -match '(?i)setup\.inx|data1\.hdr|ISRT\.dll|_IsRes\.dll|layout\.bin|ISScript|ikernel'
    $kind = if ($hasMsi -and $hasScript) { 'InstallScriptMSI' } elseif ($hasMsi) { 'BasicMSI' } elseif ($hasScript) { 'InstallScript' } else { 'Unknown' }
    $advice = switch ($kind)
    {
        'BasicMSI' { 'Basic MSI: /s /v"/qn" works, or extract the MSI (/a, or catch it in %TEMP%) and deploy the MSI directly.' }
        'InstallScriptMSI' { 'InstallScript MSI: try /s /v"/qn" first; if dialogs still appear, record an answer file (/r) - or extract the MSI and pass its properties.' }
        'InstallScript' { 'Pure InstallScript (no MSI): it only installs silently with a recorded answer file. Use "Record answer file" - it records the uninstall too.' }
        default { 'Kind not visible in the file (compressed). Run "Watch a manual install": if msiexec appears it is MSI-based, otherwise InstallScript.' }
    }
    [pscustomobject]@{ Kind = $kind; HasMsi = $hasMsi; HasInstallScript = $hasScript; Advice = $advice }
}

function Get-PKSInstallShieldResultCode
{
    <#
    .SYNOPSIS
        Meaning of the ResultCode written by InstallShield in the /f2 log (silent installs return 0 even when they fail).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][int]$Code)
    $map = @{
        0 = 'Success.'; -1 = 'General error.'; -2 = 'Invalid mode.'
        -3 = 'Required data not found in the .iss file: a dialog appeared that was not recorded (existing version, missing prerequisite, other language) - record again in the same situation.'
        -4 = 'Not enough memory.'; -5 = 'File does not exist.'; -6 = 'Cannot write to the response file.'; -7 = 'Unable to write to the log file (/f2 path).'
        -8 = 'Invalid path to the .iss file (/f1 must be a full path).'; -9 = 'Not a valid list type.'; -10 = 'Data type is invalid.'; -11 = 'Unknown error during setup.'
        -12 = 'Dialogs are out of order: the setup took another path than when it was recorded.'; -51 = 'Cannot create the specified folder.'; -52 = 'Cannot access the specified file or folder.'; -53 = 'Invalid option selected.'
    }
    if ($map.ContainsKey($Code)) { return $map[$Code] } else { return "Unknown ResultCode $Code." }
}

function ConvertTo-PKSEnvPath
{
    # C:\Program Files (x86)\... -> ${env:ProgramFiles(x86)}\...  (for double-quoted PowerShell strings)
    param([System.String]$Path)
    $Path -replace '^(?i)C:\\Program Files \(x86\)', '${env:ProgramFiles(x86)}' -replace '^(?i)C:\\Program Files', '$env:ProgramFiles' -replace '^(?i)C:\\ProgramData', '$env:ProgramData' -replace '^(?i)C:\\Windows', '$env:SystemRoot'
}

function Get-PKSInstallShieldScript
{
    <#
    .SYNOPSIS
        PSADT v4 install/uninstall code for an InstallScript setup replayed with answer files, checking ResultCode in the /f2 log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$FileName,
        [System.String]$AppName = 'App',
        [System.String]$UninstallString,
        [System.String]$InstallIss = 'setup.iss',
        [System.String]$UninstallIss = 'uninstall.iss'
    )

    $safe = ($AppName -replace '[^\w\-]', '_').Trim('_'); if (-not $safe) { $safe = 'App' }
    $check = {
        param($log)
        @(
            "for (`$i = 0; `$i -lt 60 -and -not (Select-String -LiteralPath $log -Pattern '^ResultCode=' -ErrorAction SilentlyContinue); `$i++) { Start-Sleep -Seconds 1 }   # log is written when setup really ends"
            "`$rc = Select-String -LiteralPath $log -Pattern '^ResultCode=(-?\d+)' -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { `$_.Matches[0].Groups[1].Value }"
            "if (`"`$rc`" -ne '0') { throw `"InstallShield ResultCode=`$rc (see `$isLog). -3 = a dialog is missing from the .iss, -12 = dialogs in another order, -8 = wrong .iss path.`" }"
        )
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("## Install - InstallScript replayed with $InstallIss (copy it next to $FileName in Files)")
    $lines.Add("# InstallShield returns 0 even when it fails: the real result is ResultCode= in the /f2 log.")
    $lines.Add("`$isLog = Join-Path `$env:TEMP '${safe}_install.log'")
    $lines.Add("Start-ADTProcess -FilePath '$FileName' -ArgumentList `"/s /f1```"`$(`$adtSession.DirFiles)\$InstallIss```" /f2```"`$isLog```"`"")
    foreach ($l in & $check '$isLog') { $lines.Add($l) }
    $lines.Add('')
    $lines.Add("## Uninstall - replayed with $UninstallIss")
    if ($UninstallString -and $UninstallString -match '^\s*"?([^"]+?\.exe)"?\s*(.*)$')
    {
        $exe = ConvertTo-PKSEnvPath $Matches[1]
        $uArgs = ($Matches[2] -replace '(?i)\s*/s\b|\s*/f1\S*|\s*/f2\S*', '').Trim()
        if ($uArgs -notmatch '(?i)-runfromtemp') { $uArgs = ("-runfromtemp $uArgs").Trim() }
        $lines.Add("`$isLog = Join-Path `$env:TEMP '${safe}_uninstall.log'")
        $lines.Add("Start-ADTProcess -FilePath `"$exe`" -ArgumentList `"$uArgs /s /f1```"`$(`$adtSession.DirFiles)\$UninstallIss```" /f2```"`$isLog```"`"")
        foreach ($l in & $check '$isLog') { $lines.Add($l) }
    }
    else
    {
        $lines.Add("# Uninstall string not captured - run 'Record answer file' again (it records the uninstall after the install).")
        $lines.Add("Uninstall-ADTApplication -Name '$($AppName -replace "'", "''")' -ApplicationType EXE")
    }
    return ($lines -join "`r`n")
}
#endregion

#region ------------------------------------------------------------ Logs & exit codes
function Read-PKSCMTraceLog
{
    <#
    .SYNOPSIS
        Reads a CMTrace-format log (PSADT, Intune Management Extension, ConfigMgr) or a plain text log.
    .OUTPUTS
        Objects with Time, Component, Severity (Info/Warning/Error), Message, Line.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path, [int]$Tail = 0)

    $raw = [System.IO.File]::ReadAllText($Path)
    $rx = [regex]'(?s)<!\[LOG\[(?<msg>.*?)\]LOG\]!><time="(?<time>[^"]*)"\s+date="(?<date>[^"]*)"\s+component="(?<comp>[^"]*)"[^>]*?type="(?<type>\d)"'
    $matches_ = $rx.Matches($raw)
    $results = New-Object System.Collections.Generic.List[object]
    if ($matches_.Count -gt 0)
    {
        $n = 0
        foreach ($m in $matches_)
        {
            $n++
            $sev = switch ($m.Groups['type'].Value) { '2' { 'Warning' } '3' { 'Error' } default { 'Info' } }
            $msg = $m.Groups['msg'].Value
            if ($sev -eq 'Info' -and $msg -match '(?i)\b(error|failed|exception|fatal)\b') { $sev = 'Error?' }
            $results.Add([pscustomobject]@{
                    Line      = $n
                    Time      = ('{0} {1}' -f $m.Groups['date'].Value, ($m.Groups['time'].Value -replace '[+-]\d+$', '')).Trim()
                    Component = $m.Groups['comp'].Value
                    Severity  = $sev
                    Message   = $msg.Trim()
                })
        }
    }
    else
    {
        $n = 0
        foreach ($l in ($raw -split "`r?`n"))
        {
            $n++
            if (-not $l.Trim()) { continue }
            $sev = if ($l -match '(?i)\b(error|failed|exception|fatal)\b') { 'Error?' } elseif ($l -match '(?i)\bwarn') { 'Warning' } else { 'Info' }
            $results.Add([pscustomobject]@{ Line = $n; Time = ''; Component = ''; Severity = $sev; Message = $l })
        }
    }
    if ($Tail -gt 0 -and $results.Count -gt $Tail) { return $results.GetRange($results.Count - $Tail, $Tail).ToArray() }
    return $results.ToArray()
}

function Get-PKSExitCodeInfo
{
    <#
    .SYNOPSIS
        Explains an installer / MSI / PSADT exit code.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Int64]$ExitCode)

    if ($Script:ExitCodes.ContainsKey([int]$ExitCode)) { $text = $Script:ExitCodes[[int]$ExitCode] }
    elseif ($ExitCode -ge 60000 -and $ExitCode -le 68999) { $text = 'PSADT built-in exit code range (60000-68999) - see the PSADT log.' }
    elseif ($ExitCode -ge 69000 -and $ExitCode -le 69999) { $text = 'Custom exit code set in Invoke-AppDeployToolkit.ps1 (69000-69999).' }
    elseif ($ExitCode -ge 70000 -and $ExitCode -le 79999) { $text = 'Custom exit code from the Extensions module (70000-79999).' }
    else
    {
        $hex = '0x{0:X8}' -f ([System.Int64]$ExitCode -band 0xFFFFFFFF)
        $win = $null
        try { $win = (New-Object System.ComponentModel.Win32Exception([int]($ExitCode -band 0xFFFF))).Message } catch { $win = $null }
        $text = "Not a known installer code ($hex)." + $(if ($win) { " Windows error text: $win" })
    }
    [pscustomobject]@{ ExitCode = $ExitCode; Meaning = $text; IsSuccess = ($ExitCode -in 0, 1707, 3010, 1641) }
}
#endregion

#region ------------------------------------------------------------ Script library
function Get-PKSScriptLibrary
{
    <#
    .SYNOPSIS
        Lists the snippet scripts in a folder. Each script declares "# Category:" and "# Title:" in its header.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.String]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    foreach ($f in (Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File | Sort-Object Name))
    {
        $content = [System.IO.File]::ReadAllText($f.FullName)
        $title = if ($content -match '(?m)^#\s*Title:\s*(.+)$') { $Matches[1].Trim() } else { $f.BaseName }
        $cat = if ($content -match '(?m)^#\s*Category:\s*(.+)$') { $Matches[1].Trim() } else { 'General' }
        $desc = if ($content -match '(?m)^#\s*Description:\s*(.+)$') { $Matches[1].Trim() } else { '' }
        $phase = if ($content -match '(?m)^#\s*Phase:\s*(.+)$') { $Matches[1].Trim() } else { '' }
        [pscustomobject]@{ Title = $title; Category = $cat; Phase = $phase; Description = $desc; File = $f.Name; Path = $f.FullName; Content = $content }
    }
}
#endregion

#region ------------------------------------------------------------ Settings & AI assistant
function Get-PKSSettingsPath { Join-Path ([System.Environment]::GetFolderPath('ApplicationData')) 'PackagerStudio\settings.json' }

function Get-PKSSettings
{
    <#
    .SYNOPSIS
        Reads the per-user settings (AI provider, endpoint, model, template path...).
    #>
    [CmdletBinding()]
    param([System.String]$Path = (Get-PKSSettingsPath))

    $defaults = [ordered]@{
        AiProvider    = 'None'          # None | AzureOpenAI | Anthropic | OpenAICompatible
        AiEndpoint    = ''              # Azure: https://<name>.openai.azure.com  | OpenAI-compatible: https://host
        AiModel       = ''              # Azure: deployment name | Anthropic: model id | OpenAI-compatible: model
        AiKeyProtected = ''             # API key encrypted with Windows DPAPI for the current user
        TemplatePath  = ''              # folder of the PSADT template (defaults to the app's parent folder)
        Architecture  = 'x64'
    }
    if (Test-Path -LiteralPath $Path)
    {
        $saved = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        foreach ($p in $saved.PSObject.Properties) { $defaults[$p.Name] = $p.Value }
    }
    [pscustomobject]$defaults
}

function Save-PKSSettings
{
    <#
    .SYNOPSIS
        Saves the per-user settings. Pass -ApiKey to store a new key (encrypted with DPAPI, current user only).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [System.Security.SecureString]$ApiKey,
        [System.String]$Path = (Get-PKSSettingsPath)
    )

    if ($ApiKey -and $ApiKey.Length -gt 0) { $Settings.AiKeyProtected = ConvertFrom-SecureString -SecureString $ApiKey }
    if ($PSCmdlet.ShouldProcess($Path, 'Save Packager Studio settings'))
    {
        $dir = Split-Path -Path $Path -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $Settings | ConvertTo-Json | Set-Content -LiteralPath $Path -Encoding UTF8
    }
}

function New-PKSAIPrompt
{
    <#
    .SYNOPSIS
        Builds the system + user prompts sent to the AI assistant. Only application metadata is included.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$Question,
        $InstallerInfo,
        $Manifest
    )

    $system = @'
You are an expert Windows application packager helping an enterprise packaging team.
They deploy with Microsoft Intune (Win32 apps) using PSAppDeployToolkit (PSADT) 4.1 - always use v4 syntax
(Start-ADTProcess, Start-ADTMsiProcess, Uninstall-ADTApplication, Set-ADTRegistryKey, Copy-ADTFile, Set-ADTActiveSetup,
Invoke-ADTAllUsersRegistryAction, Write-ADTLogEntry). Team rules: Start Menu shortcuts only (no desktop shortcuts);
set folder permissions with SIDs (locale-independent, French Windows); in SYSTEM context use HKEY_USERS / Invoke-ADTAllUsersRegistryAction instead of HKCU.
Answer concisely with: 1) silent install command, 2) silent uninstall command, 3) detection method,
4) PSADT v4 code, 5) known pitfalls. Say clearly when something is a guess that must be tested. Never invent download URLs.
'@
    $ctx = New-Object System.Text.StringBuilder
    if ($InstallerInfo)
    {
        [void]$ctx.AppendLine("Installer file: $($InstallerInfo.FileName) ($($InstallerInfo.SizeMB) MB), detected technology: $($InstallerInfo.TypeName).")
        if ($InstallerInfo.ProductName) { [void]$ctx.AppendLine("Product: $($InstallerInfo.ProductName) $($InstallerInfo.ProductVersion) by $($InstallerInfo.CompanyName).") }
        if ($InstallerInfo.ProductCode) { [void]$ctx.AppendLine("MSI ProductCode: $($InstallerInfo.ProductCode)") }
    }
    if ($Manifest)
    {
        [void]$ctx.AppendLine("WinGet catalogue: $($Manifest.Name) $($Manifest.Version) by $($Manifest.Publisher) (id $($Manifest.Id)).")
        foreach ($i in @($Manifest.Installers) | Select-Object -First 4)
        {
            [void]$ctx.AppendLine("- installer $($i.Architecture) $($i.Type) scope=$($i.Scope) silent='$($i.Silent)' productcode=$($i.ProductCode)")
        }
    }
    $user = if ($ctx.Length -gt 0) { "Context:`n$($ctx.ToString())`nQuestion: $Question" } else { $Question }
    [pscustomobject]@{ System = $system; User = $user }
}

function Invoke-PKSAIAssist
{
    <#
    .SYNOPSIS
        Asks the configured AI provider for packaging help. Returns the answer text.

    .DESCRIPTION
        Providers: AzureOpenAI (company tenant - recommended for enterprise data rules), Anthropic, or any
        OpenAI-compatible endpoint. Disabled (AiProvider = None) until configured in Settings.
        Only the question and application metadata are sent - never files.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.String]$Question,
        $InstallerInfo,
        $Manifest,
        $Settings = (Get-PKSSettings)
    )

    if (-not $Settings.AiProvider -or $Settings.AiProvider -eq 'None') { throw 'The AI assistant is off. Choose a provider in Settings (use the AI service approved by your company).' }
    if (-not $Settings.AiKeyProtected) { throw 'No API key saved. Add it in Settings.' }
    $key = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR([System.Runtime.InteropServices.Marshal]::SecureStringToBSTR((ConvertTo-SecureString -String $Settings.AiKeyProtected)))
    $prompt = New-PKSAIPrompt -Question $Question -InstallerInfo $InstallerInfo -Manifest $Manifest

    switch ($Settings.AiProvider)
    {
        'AzureOpenAI'
        {
            $uri = "$($Settings.AiEndpoint.TrimEnd('/'))/openai/deployments/$($Settings.AiModel)/chat/completions?api-version=2024-10-21"
            $body = @{ messages = @(@{ role = 'system'; content = $prompt.System }, @{ role = 'user'; content = $prompt.User }); max_tokens = 1500; temperature = 0.2 }
            $r = Invoke-RestMethod -Method Post -Uri $uri -Headers @{ 'api-key' = $key } -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 6)))
            return $r.choices[0].message.content
        }
        'OpenAICompatible'
        {
            $uri = "$($Settings.AiEndpoint.TrimEnd('/'))/v1/chat/completions"
            $body = @{ model = $Settings.AiModel; messages = @(@{ role = 'system'; content = $prompt.System }, @{ role = 'user'; content = $prompt.User }); max_tokens = 1500; temperature = 0.2 }
            $r = Invoke-RestMethod -Method Post -Uri $uri -Headers @{ Authorization = "Bearer $key" } -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 6)))
            return $r.choices[0].message.content
        }
        'Anthropic'
        {
            $model = if ($Settings.AiModel) { $Settings.AiModel } else { 'claude-sonnet-5-5' }
            $body = @{ model = $model; max_tokens = 1500; system = $prompt.System; messages = @(@{ role = 'user'; content = $prompt.User }) }
            $r = Invoke-RestMethod -Method Post -Uri 'https://api.anthropic.com/v1/messages' -Headers @{ 'x-api-key' = $key; 'anthropic-version' = '2023-06-01' } -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 6)))
            return (@($r.content) | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n"
        }
        default { throw "Unknown AI provider '$($Settings.AiProvider)'." }
    }
}
#endregion

Export-ModuleMember -Function Get-PKSSwitchProfile, Get-PKSInstallerInfo, Get-PKSMsiProperty, New-PKSPsadtInstallLine, New-PKSPsadtUninstallLine,
ConvertFrom-PKSYaml, Get-PKSWingetManifestUrl, Get-PKSWingetLatestVersion, Select-PKSLatestVersion, Get-PKSWingetManifest, Find-PKSWingetPackage, ConvertFrom-PKSWingetTable,
Get-PKSPackagingAdvice, Get-PKSUninstallArguments, New-PKSPackageSpec, Get-PKSPackageInfo, Get-PKSPackageCommands, Test-PKSPackage, New-PKSReviewSheet, Test-PKSSandboxAvailable, Get-PKSSandboxRunnerScript, New-PKSSandboxTest, Read-PKSSandboxResult, Get-PKSPackageInventory, Get-PKSUpdateStatus, Set-PKSPackageWinGetId, Find-PKSEmbeddedPayload, Get-PKSSwitchHints, Get-PKSExtractionMethods, Get-PKSReverseReport, Get-PKSCaptureRunnerScript, New-PKSCaptureSession, ConvertFrom-PKSCapture, Get-PKSFileIdentity, Get-PKSCustomActionRisk, Get-PKSMsiDetails, ConvertTo-PKSMsiReport, ConvertFrom-PKSPropertyLines, New-PKSMsiTransform, Get-PKSRecordArguments, Get-PKSInnoVersion, Get-PKSExtractPlan, Get-PKSInnoExtract, Invoke-PKSHostExtraction, Get-PKSInstallShieldKind, Get-PKSInstallShieldResultCode, Get-PKSInstallShieldScript, Compare-PKSVersion, ConvertFrom-PKSChocolateyFeed, Get-PKSChocolateyPackage, Get-PKSGitHubRepoFromUrl, ConvertFrom-PKSGitHubRelease, Get-PKSGitHubLatestRelease, Get-PKSEvergreenLatest, Invoke-PKSAppResearch, Read-PKSCMTraceLog, Get-PKSExitCodeInfo, Get-PKSScriptLibrary, Get-PKSSettingsPath, Get-PKSSettings, Save-PKSSettings, New-PKSAIPrompt, Invoke-PKSAIAssist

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
Get-PKSPackagingAdvice, Get-PKSUninstallArguments, New-PKSPackageSpec, Compare-PKSVersion, ConvertFrom-PKSChocolateyFeed, Get-PKSChocolateyPackage, Get-PKSGitHubRepoFromUrl, ConvertFrom-PKSGitHubRelease, Get-PKSGitHubLatestRelease, Get-PKSEvergreenLatest, Invoke-PKSAppResearch, Read-PKSCMTraceLog, Get-PKSExitCodeInfo, Get-PKSScriptLibrary, Get-PKSSettingsPath, Get-PKSSettings, Save-PKSSettings, New-PKSAIPrompt, Invoke-PKSAIAssist

# Title: $Appdetected gate - skip if already installed
# Category: Detection
# Phase: Pre-Install
# Description: APT pattern in v4: stop early when the right version is already there.

$Appdetected = Invoke-APTCustomDetection -DisplayName '<App Name>*' -MinimumVersion '<x.y.z>'
# Other methods: -ProductCode '{GUID}' | -FilePath '%ProgramFiles%\<App>\app.exe' -MinimumVersion 'x.y' | -RegistryKey 'HKLM:\SOFTWARE\<Vendor>\<App>' -ValueName 'Version' -ExpectedValue 'x.y'
if ($Appdetected)
{
    Write-APTLog '<App Name> is already installed - nothing to do.'
    return
}

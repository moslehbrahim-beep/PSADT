# Title: Visual C++ 2015-2022 x64 prerequisite
# Category: Prerequisites
# Phase: Pre-Install
# Description: Installs the VC++ runtime only when it is missing (put vc_redist.x64.exe in Files).

$vc = Get-ADTApplication -Name 'Microsoft Visual C++ 2015-2022 Redistributable (x64)' -NameMatch Contains
if (-not $vc)
{
    Write-APTLog 'VC++ 2015-2022 x64 missing - installing.'
    Start-ADTProcess -FilePath 'vc_redist.x64.exe' -ArgumentList '/install /quiet /norestart' -SuccessExitCodes 0, 1638, 3010
}

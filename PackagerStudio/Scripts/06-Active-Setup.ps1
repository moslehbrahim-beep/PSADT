# Title: Active Setup (per-user configuration at next logon)
# Category: Registry
# Phase: Post-Install + Uninstall
# Description: Runs a script once per user at logon - for settings that must be applied by the user (files in the profile, add-ins).

## --- Post-Install ---
Copy-ADTFile -Path "$($adtSession.DirSupportFiles)\UserConfig.ps1" -Destination "$envProgramData\<Vendor>\<App>\"
Set-ADTActiveSetup -StubExePath "$envProgramData\<Vendor>\<App>\UserConfig.ps1" -Version '1,0'
# Increase -Version (2,0 ...) when you change the script, so it runs again for everyone.

## --- Uninstall ---
Set-ADTActiveSetup -StubExePath "$envProgramData\<Vendor>\<App>\UserConfig.ps1" -PurgeActiveSetupKey

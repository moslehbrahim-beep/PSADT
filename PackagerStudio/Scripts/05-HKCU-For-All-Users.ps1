# Title: HKCU settings for every user (SYSTEM context)
# Category: Registry
# Phase: Post-Install
# Description: In SYSTEM context HKCU is the SYSTEM profile - write each user's hive through HKEY_USERS instead.

Invoke-ADTAllUsersRegistryAction -ScriptBlock {
    Set-ADTRegistryKey -SID $_.SID -LiteralPath 'HKCU\Software\<Vendor>\<App>' -Name 'AutoUpdate' -Value 0 -Type DWord
    Set-ADTRegistryKey -SID $_.SID -LiteralPath 'HKCU\Software\<Vendor>\<App>' -Name 'LicenseServer' -Value '<server>' -Type String
}
# Includes the Default User profile, so new users get the settings too.

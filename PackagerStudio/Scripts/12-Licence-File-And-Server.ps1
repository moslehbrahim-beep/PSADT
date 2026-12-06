# Title: Licence file and licence server
# Category: Configuration
# Phase: Post-Install
# Description: Copies a licence file from SupportFiles and sets the licence server (machine environment variable + registry).

Copy-ADTFile -Path "$($adtSession.DirSupportFiles)\license.lic" -Destination "$envProgramData\<Vendor>\<App>\"
Set-ADTEnvironmentVariable -Variable '<VENDOR>_LICENSE_FILE' -Value '<port>@<server>' -Target Machine
Set-ADTRegistryKey -LiteralPath 'HKLM\SOFTWARE\<Vendor>\Licensing' -Name 'LicenseServer' -Value '<port>@<server>' -Type String

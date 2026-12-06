# Title: Folder permissions with SIDs (works on French Windows)
# Category: Security
# Phase: Post-Install
# Description: Grants Modify on a folder using well-known SIDs, so it works whatever the Windows language (Users = Utilisateurs).

# *S-1-5-32-545 = BUILTIN\Users  |  *S-1-5-11 = Authenticated Users  |  *S-1-5-32-544 = Administrators  |  *S-1-5-18 = SYSTEM
Set-ADTItemPermission -LiteralPath "$envProgramData\<Vendor>\<App>" -User '*S-1-5-32-545' -Permission Modify -Inheritance ObjectInherit, ContainerInherit

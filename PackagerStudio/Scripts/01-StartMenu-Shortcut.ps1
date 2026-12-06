# Title: Start Menu shortcut (company policy: no desktop shortcuts)
# Category: Shortcuts
# Phase: Post-Install + Uninstall
# Description: Creates the app shortcut in the common Start Menu and removes it at uninstall.

## --- Post-Install ---
New-ADTShortcut -LiteralPath "$envCommonStartMenuPrograms\<App Name>.lnk" `
    -TargetPath "$envProgramFiles\<Vendor>\<App>\<app>.exe" `
    -WorkingDirectory "$envProgramFiles\<Vendor>\<App>" `
    -Description '<App Name>'

## --- Uninstall (Post-Uninstall) ---
Remove-ADTFile -LiteralPath "$envCommonStartMenuPrograms\<App Name>.lnk"

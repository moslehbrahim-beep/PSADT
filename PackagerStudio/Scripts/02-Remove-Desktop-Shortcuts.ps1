# Title: Remove vendor desktop shortcuts
# Category: Shortcuts
# Phase: Post-Install
# Description: Many installers drop shortcuts on the Public Desktop - remove them (company policy: Start Menu only).

Remove-ADTFile -LiteralPath "$envCommonDesktop\<App Name>.lnk"
# Several at once (wildcards):
Remove-ADTFile -Path "$envCommonDesktop\<App>*.lnk"

# Title: Remove every previous version before installing
# Category: Install
# Phase: Pre-Install
# Description: Uninstalls all versions found in the Programs list (MSI with msiexec /x, EXE with your silent switch).

Write-APTLog 'Removing previous versions of <App Name>'
Uninstall-ADTApplication -Name '<App Name>' -NameMatch Contains -ApplicationType MSI
Uninstall-ADTApplication -Name '<App Name>' -NameMatch Contains -ApplicationType EXE -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART'

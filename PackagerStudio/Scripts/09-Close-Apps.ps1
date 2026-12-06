# Title: Close running applications
# Category: Processes
# Phase: Pre-Install
# Description: Silent (SYSTEM) close with Close-APTProcess, or an interactive prompt with deferral.

# Silent: graceful close, then force after 10 s
Close-APTProcess -Name 'excel', 'winword' -TimeoutSeconds 10

# Interactive (user can save work / defer 3 times):
Show-ADTInstallationWelcome -CloseProcesses @{ Name = 'excel'; Description = 'Microsoft Excel' } -AllowDefer -DeferTimes 3 -CheckDiskSpace

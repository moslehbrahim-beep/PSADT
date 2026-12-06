# Title: Find the logged-on user (from SYSTEM)
# Category: Users
# Phase: Any
# Description: Who is logged on, even when the package runs as SYSTEM.

# PSADT v4
$users = Get-ADTLoggedOnUser
foreach ($u in $users) { Write-APTLog "Logged on: $($u.NTAccount) (SID $($u.SID), session $($u.SessionId))" }

# Team's classic pattern (explorer.exe owner)
$explorerOwner = (Get-Process -Name explorer -IncludeUserName -ErrorAction SilentlyContinue | Select-Object -First 1).UserName

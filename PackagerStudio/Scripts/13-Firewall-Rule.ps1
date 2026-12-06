# Title: Windows Firewall rule for the application
# Category: Network
# Phase: Post-Install + Uninstall
# Description: Inbound rule bound to the program path (no prompt for users); removed at uninstall.

## --- Post-Install ---
New-NetFirewallRule -DisplayName '<App Name>' -Direction Inbound -Program "$envProgramFiles\<Vendor>\<App>\<app>.exe" -Action Allow -Profile Domain, Private | Out-Null

## --- Uninstall ---
Remove-NetFirewallRule -DisplayName '<App Name>' -ErrorAction SilentlyContinue

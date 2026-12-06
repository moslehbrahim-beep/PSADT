# Title: MSI with transform, properties and patch
# Category: Install
# Phase: Install
# Description: Typical enterprise MSI: MST + public properties, then an MSP patch.

Start-ADTMsiProcess -Action Install -FilePath '<app>.msi' -Transforms '<app>_FR.mst' -AdditionalArgumentList 'ALLUSERS=1 INSTALLDIR="C:\Program Files\<App>"'
Start-ADTMspProcess -FilePath '<app>_update.msp'

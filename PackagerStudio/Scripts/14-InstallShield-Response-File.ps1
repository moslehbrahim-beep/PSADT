# Title: InstallShield InstallScript with response file
# Category: Install
# Phase: Install
# Description: Record once on a test PC: setup.exe /r /f1"C:\temp\setup.iss"  then put setup.iss in Files.

Start-ADTProcess -FilePath 'setup.exe' -ArgumentList "/s /f1`"$($adtSession.DirFiles)\setup.iss`" /f2`"$envWinDir\Logs\Software\<App>_setup.log`""
# InstallShield returns 0 even on some failures: check ResultCode in the .log written by /f2.

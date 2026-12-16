# Torben's Powershell scripts

## rm-corupted-win-update.ps1
Removes and reinstalles corupted windows updates

### Usage
if windows blocks the scirpt when you run it run:
``powershell -ExecutionPolicy Bypass -File .\rm-corupted-win-update.ps1``

**full reset, repair and reinstall**
``.\rm-corupted-win-update.ps1``

**remove a specific update first, then restart automatically**
``.\rm-corupted-win-update.ps1 -RemoveKB 5034441 -AutoReboot``

**skip DISM/SFC Repair (saves 10–30 minutes)**
``.\rm-corupted-win-update.ps1 -SkipRepair``         

**only reset and repair, don't install**
``.\rm-corupted-win-update.ps1 -SkipInstall``         


## courrpt-update.ps1
purposely courrpts windows update to test the removal script

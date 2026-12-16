<#
.SYNOPSIS
    Repairs Windows Update: removes corrupted or failed updates and installs them again.

.DESCRIPTION
    1. Lists updates that failed, from the Windows Update history.
    2. Uninstalls specific KBs if you pass them with -RemoveKB.
    3. Stops the Windows Update services and resets the update cache
       (SoftwareDistribution, catroot2, BITS queue).
    4. Repairs the component store (DISM /RestoreHealth) and system files (SFC).
    5. Starts the services again, then searches, downloads and installs all
       pending updates through the Windows Update API, which includes the ones that failed.

    Must be run as Administrator. A log is written to $env:SystemRoot\Logs\WUReset_<date>.log.

.PARAMETER RemoveKB
    KB numbers to uninstall before the reset, e.g. -RemoveKB 5034441,KB5035853

.PARAMETER SkipRepair
    Skip DISM and SFC (saves 10-30 minutes).

.PARAMETER SkipInstall
    Only reset and repair; do not install updates.

.PARAMETER AutoReboot
    Restart automatically if an install requires it.

.EXAMPLE
    .\rm-corupted-win-update.ps1
.EXAMPLE
    .\rm-corupted-win-update.ps1 -RemoveKB 5034441 -AutoReboot
#>
[CmdletBinding()]
param(
    [string[]]$RemoveKB,
    [switch]$SkipRepair,
    [switch]$SkipInstall,
    [switch]$AutoReboot
)

# --- Admin check ---------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "This script must be run as Administrator."
    exit 1
}

$logFile = Join-Path $env:SystemRoot ("Logs\WUReset_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $logFile | Out-Null

function Write-Step([string]$Message) {
    Write-Host ""
    Write-Host "=== $Message ===" -ForegroundColor Cyan
}

$rebootNeeded = $false
$services = 'wuauserv', 'bits', 'cryptsvc', 'msiserver', 'usosvc', 'dosvc'

try {
    # --- 1. Show failed updates from history ------------------------------------
    Write-Step "Checking Windows Update history for failed updates"
    try {
        $session  = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $count    = $searcher.GetTotalHistoryCount()
        if ($count -gt 0) {
            # ResultCode: 4 = Failed, 5 = Aborted
            $failed = $searcher.QueryHistory(0, $count) |
                Where-Object { $_.ResultCode -in 4, 5 -and $_.Title } |
                Sort-Object Date -Descending |
                Select-Object Date, @{n = 'Result'; e = { if ($_.ResultCode -eq 4) { 'Failed' } else { 'Aborted' } } },
                              @{n = 'HResult'; e = { '0x{0:X8}' -f $_.HResult } }, Title
            if ($failed) {
                $failed | Format-Table -AutoSize -Wrap | Out-String | Write-Host
            } else {
                Write-Host "No failed updates found in history."
            }
        }
    } catch {
        Write-Warning "Could not read update history: $($_.Exception.Message)"
    }

    # --- 2. Uninstall specified KBs ---------------------------------------------
    foreach ($kb in $RemoveKB) {
        $num = $kb -replace '[^0-9]', ''
        if (-not $num) { continue }
        Write-Step "Uninstalling KB$num"

        $p = Start-Process -FilePath wusa.exe -ArgumentList "/uninstall /kb:$num /quiet /norestart" -Wait -PassThru
        switch ($p.ExitCode) {
            0       { Write-Host "KB$num removed." -ForegroundColor Green }
            3010    { Write-Host "KB$num removed (restart required)." -ForegroundColor Green; $rebootNeeded = $true }
            2359303 { Write-Host "KB$num is not installed." -ForegroundColor Yellow }
            default {
                # wusa can't remove some packages (e.g. cumulative updates); try DISM.
                Write-Host "wusa returned $($p.ExitCode); trying DISM..." -ForegroundColor Yellow
                $pkgs = Get-WindowsPackage -Online | Where-Object { $_.PackageName -match "KB$num" }
                if (-not $pkgs) {
                    Write-Warning "No DISM package matches KB$num. Remove it from Settings > Windows Update > Update history > Uninstall updates."
                }
                foreach ($pkg in $pkgs) {
                    try {
                        $r = Remove-WindowsPackage -Online -PackageName $pkg.PackageName -NoRestart -ErrorAction Stop
                        if ($r.RestartNeeded) { $rebootNeeded = $true }
                        Write-Host "Removed $($pkg.PackageName)" -ForegroundColor Green
                    } catch {
                        Write-Warning "Failed to remove $($pkg.PackageName): $($_.Exception.Message)"
                    }
                }
            }
        }
    }

    # --- 3. Stop services ----------------------------------------------------------
    Write-Step "Stopping Windows Update services"
    foreach ($svc in $services) {
        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if (-not $s -or $s.Status -eq 'Stopped') { continue }
        for ($i = 1; $i -le 3; $i++) {
            try {
                Stop-Service -Name $svc -Force -ErrorAction Stop
                Write-Host "Stopped $svc"
                break
            } catch {
                Start-Sleep -Seconds 3
                if ($i -eq 3) { Write-Warning "Could not stop $svc : $($_.Exception.Message)" }
            }
        }
    }

    # --- 4. Reset update cache ------------------------------------------------------
    Write-Step "Resetting the update cache"
    $folders = @(
        Join-Path $env:SystemRoot 'SoftwareDistribution'
        Join-Path $env:SystemRoot 'System32\catroot2'
    )
    foreach ($folder in $folders) {
        if (-not (Test-Path $folder)) { continue }
        $backup = "$folder.old"
        try {
            if (Test-Path $backup) { Remove-Item $backup -Recurse -Force -ErrorAction Stop }
            Rename-Item -Path $folder -NewName (Split-Path $backup -Leaf) -ErrorAction Stop
            Write-Host "Renamed $folder -> $backup"
        } catch {
            Write-Warning "Could not reset $folder : $($_.Exception.Message)"
        }
    }

    # BITS job queue
    $qmgr = Join-Path $env:ProgramData 'Microsoft\Network\Downloader'
    Get-ChildItem -Path $qmgr -Filter 'qmgr*.dat' -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
    Write-Host "Cleared BITS queue."

    # Pending.xml from a broken servicing operation blocks further installs
    $pending = Join-Path $env:SystemRoot 'WinSxS\pending.xml'
    if (Test-Path $pending) {
        Write-Warning "$pending exists: a servicing operation is waiting for a restart. Restart and run this script again if installs keep failing."
    }

    # --- 5. Repair component store and system files ---------------------------------
    if (-not $SkipRepair) {
        Write-Step "DISM: cleaning up superseded components"
        & dism.exe /Online /Cleanup-Image /StartComponentCleanup
        Write-Step "DISM: repairing the component store (this can take a while)"
        & dism.exe /Online /Cleanup-Image /RestoreHealth
        if ($LASTEXITCODE -ne 0) { Write-Warning "DISM RestoreHealth exited with code $LASTEXITCODE" }

        Write-Step "SFC: checking system files"
        & sfc.exe /scannow
    }

    # --- 6. Start services -----------------------------------------------------------
    Write-Step "Starting Windows Update services"
    foreach ($svc in 'cryptsvc', 'bits', 'wuauserv', 'usosvc') {
        try {
            Start-Service -Name $svc -ErrorAction Stop
            Write-Host "Started $svc"
        } catch {
            Write-Warning "Could not start $svc : $($_.Exception.Message)"
        }
    }

    # --- 7. Search, download and install updates --------------------------------------
    if (-not $SkipInstall) {
        Write-Step "Searching for updates"
        $session  = New-Object -ComObject Microsoft.Update.Session
        $session.ClientApplicationID = 'WUReset script'
        $searcher = $session.CreateUpdateSearcher()
        $result   = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")

        if ($result.Updates.Count -eq 0) {
            Write-Host "No updates to install." -ForegroundColor Green
        } else {
            $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
            foreach ($u in $result.Updates) {
                if (-not $u.EulaAccepted) { $u.AcceptEula() }
                Write-Host " - $($u.Title)"
                [void]$toInstall.Add($u)
            }

            Write-Step "Downloading $($toInstall.Count) update(s)"
            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $toInstall
            $dl = $downloader.Download()
            Write-Host "Download result code: $($dl.ResultCode) (2 = succeeded, 3 = with errors)"

            $ready = New-Object -ComObject Microsoft.Update.UpdateColl
            foreach ($u in $toInstall) { if ($u.IsDownloaded) { [void]$ready.Add($u) } }

            if ($ready.Count -gt 0) {
                Write-Step "Installing $($ready.Count) update(s)"
                $installer = $session.CreateUpdateInstaller()
                $installer.Updates = $ready
                $inst = $installer.Install()

                $codes = @{ 0 = 'Not started'; 1 = 'In progress'; 2 = 'Succeeded'; 3 = 'Succeeded with errors'; 4 = 'Failed'; 5 = 'Aborted' }
                for ($i = 0; $i -lt $ready.Count; $i++) {
                    $r = $inst.GetUpdateResult($i)
                    $color = 'Green'
                    if ($r.ResultCode -ge 3) { $color = 'Red' }
                    $msg = "{0}: {1}" -f $codes[[int]$r.ResultCode], $ready.Item($i).Title
                    if ($r.HResult -ne 0) { $msg += " (0x{0:X8})" -f $r.HResult }
                    Write-Host $msg -ForegroundColor $color
                }
                if ($inst.RebootRequired) { $rebootNeeded = $true }
            } else {
                Write-Warning "No updates were downloaded successfully."
            }
        }
    }
}
finally {
    Write-Step "Done"
    Write-Host "Log file: $logFile"
    Write-Host "Old cache folders were kept as *.old; delete them once updates work again."
    Stop-Transcript | Out-Null
}

if ($rebootNeeded) {
    if ($AutoReboot) {
        Write-Host "Restarting in 30 seconds..." -ForegroundColor Yellow
        shutdown.exe /r /t 30 /c "Restart to finish installing Windows updates"
    } else {
        Write-Host "A restart is required to finish. Run 'Restart-Computer' when ready." -ForegroundColor Yellow
    }
}

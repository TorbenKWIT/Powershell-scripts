<#
.SYNOPSIS
    TEST TOOL: deliberately corrupts the Windows Update cache on this PC, so that
    rm-corupted-win-update.ps1 can be tested.

.DESCRIPTION
    Only touches C:\Windows\SoftwareDistribution:
      - downloaded update files (Download folder)
      - the update database (DataStore\DataStore.edb)
    Installed updates, WinSxS and system files are never changed.

    Each file is backed up before it is damaged. Damaged files start with a marker
    text, which is how -Verify and -Restore recognise them.

    Must be run as Administrator. Use a virtual machine with a snapshot if you can.

.PARAMETER Target
    What to corrupt: Download, DataStore or All (default).

.PARAMETER MaxFiles
    How many downloaded files to corrupt, largest first. Default 5.

.PARAMETER DownloadFirst
    Download (not install) the smallest pending update first, so there is something
    to corrupt when the Download folder is empty.

.PARAMETER Verify
    Change nothing; report whether the corrupted files are still in place.

.PARAMETER Restore
    Put the originals back where the corrupted files are still in place, then
    delete the backup.

.EXAMPLE
    .\courrpt-update.ps1 -DownloadFirst
.EXAMPLE
    .\courrpt-update.ps1 -WhatIf
.EXAMPLE
    .\courrpt-update.ps1 -Verify
.EXAMPLE
    .\courrpt-update.ps1 -Restore
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High', DefaultParameterSetName = 'Corrupt')]
param(
    [Parameter(ParameterSetName = 'Corrupt')]
    [ValidateSet('Download', 'DataStore', 'All')]
    [string]$Target = 'All',

    [Parameter(ParameterSetName = 'Corrupt')]
    [ValidateRange(1, 100)]
    [int]$MaxFiles = 5,

    [Parameter(ParameterSetName = 'Corrupt')]
    [switch]$DownloadFirst,

    [Parameter(ParameterSetName = 'Verify', Mandatory = $true)]
    [switch]$Verify,

    [Parameter(ParameterSetName = 'Restore', Mandatory = $true)]
    [switch]$Restore
)

$ErrorActionPreference = 'Stop'

$marker    = 'WU-CORRUPTION-TEST'
$cache     = Join-Path $env:SystemRoot 'SoftwareDistribution'
$backupDir = Join-Path $env:ProgramData 'WUCorruptionTest'
$manifest  = Join-Path $backupDir 'manifest.csv'
$services  = 'usosvc', 'wuauserv', 'bits', 'dosvc'

function Get-FileState([string]$Path) {
    # Returns Corrupted, Replaced (exists without the marker) or Removed.
    if (-not (Test-Path -LiteralPath $Path)) { return 'Removed' }
    $buffer = New-Object byte[] $marker.Length
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try { [void]$stream.Read($buffer, 0, $buffer.Length) } finally { $stream.Dispose() }
    if ([Text.Encoding]::ASCII.GetString($buffer) -eq $marker) { return 'Corrupted' }
    return 'Replaced'
}

function Set-FileCorrupted([string]$Path, [string]$Backup) {
    # Recreate the file from its backup first, so that if the original is hard-linked
    # elsewhere, only this copy gets damaged.
    Remove-Item -LiteralPath $Path -Force -Confirm:$false -WhatIf:$false
    Copy-Item -LiteralPath $Backup -Destination $Path -Confirm:$false -WhatIf:$false
    (Get-Item -LiteralPath $Path -Force).IsReadOnly = $false

    $random = New-Object Random
    $stream = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
    try {
        $header = [Text.Encoding]::ASCII.GetBytes($marker)
        $stream.Write($header, 0, $header.Length)
        # Then overwrite blocks at 25, 50 and 75 percent. File size stays the same.
        $junk = New-Object byte[] 512
        foreach ($fraction in 0.25, 0.5, 0.75) {
            $random.NextBytes($junk)
            $offset = [long]($stream.Length * $fraction)
            $length = [int][Math]::Min($junk.Length, $stream.Length - $offset)
            [void]$stream.Seek($offset, 'Begin')
            $stream.Write($junk, 0, $length)
        }
    } finally { $stream.Dispose() }
}

function Stop-UpdateService {
    # Windows restarts these on demand, so go round until all are stopped together.
    for ($i = 1; $i -le 5; $i++) {
        $running = @(Get-Service -Name $services -ErrorAction SilentlyContinue | Where-Object { $_.Status -ne 'Stopped' })
        if ($running.Count -eq 0) { return }
        foreach ($svc in $running) {
            try { Stop-Service -Name $svc.Name -Force -Confirm:$false -WhatIf:$false } catch { Write-Verbose $_.Exception.Message }
        }
        Start-Sleep -Seconds 2
    }
    $left = @(Get-Service -Name $services -ErrorAction SilentlyContinue | Where-Object { $_.Status -ne 'Stopped' })
    if ($left.Count -gt 0) { Write-Warning "Still running: $($left.Name -join ', '). Some files may be locked." }
}

function Start-UpdateService {
    foreach ($name in 'bits', 'wuauserv', 'usosvc') {
        try { Start-Service -Name $name -Confirm:$false -WhatIf:$false } catch { Write-Warning "Could not start ${name}: $($_.Exception.Message)" }
    }
}

# --- Admin check ---------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "This script must be run as Administrator." -ForegroundColor Red
    exit 1
}

# --- Verify / Restore ------------------------------------------------------------
if ($Verify -or $Restore) {
    if (-not (Test-Path -LiteralPath $manifest)) {
        Write-Host "No corruption test found (no backup in $backupDir)."
        exit 1
    }
    $entries = @(Import-Csv -LiteralPath $manifest)

    if ($Verify) {
        $report = foreach ($e in $entries) {
            [pscustomobject]@{ State = (Get-FileState $e.Path); Path = $e.Path }
        }
        $report | Format-Table -AutoSize -Wrap | Out-String | Write-Host
        $bad = @($report | Where-Object { $_.State -eq 'Corrupted' }).Count
        if ($bad -gt 0) {
            Write-Host "FAIL: $bad corrupted file(s) still in place." -ForegroundColor Red
            exit 2
        }
        Write-Host "PASS: no corrupted files left in the update cache." -ForegroundColor Green
        Write-Host "Run this script with -Restore to delete the leftover backup."
        exit 0
    }

    if (-not $PSCmdlet.ShouldProcess($cache, 'Restore the original files and delete the backup')) { exit 0 }
    Stop-UpdateService
    $errors = 0
    foreach ($e in $entries) {
        try {
            if ((Get-FileState $e.Path) -eq 'Corrupted') {
                Copy-Item -LiteralPath $e.Backup -Destination $e.Path -Force -Confirm:$false
                Write-Host "Restored $($e.Path)" -ForegroundColor Green
            } else {
                Write-Host "Skipped (already removed or replaced) $($e.Path)"
            }
        } catch {
            $errors++
            Write-Warning "Could not restore $($e.Path): $($_.Exception.Message)"
        }
    }
    Start-UpdateService
    if ($errors -gt 0) {
        Write-Warning "$errors file(s) not restored. The backup was kept in $backupDir; run -Restore again."
        exit 1
    }
    Remove-Item -LiteralPath $backupDir -Recurse -Force -Confirm:$false
    Write-Host "Backup deleted."
    exit 0
}

# --- Safety checks -----------------------------------------------------------------
if (Test-Path -LiteralPath $backupDir) {
    Write-Host "A previous test is still present in $backupDir. Run -Restore first." -ForegroundColor Red
    exit 1
}
$rebootKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
              'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
if ($rebootKeys | Where-Object { Test-Path $_ }) {
    Write-Host "An update is waiting for a restart. Restart first, so a half-installed update isn't damaged." -ForegroundColor Red
    exit 1
}

# --- Optional: download an update to corrupt ------------------------------------------
if ($DownloadFirst -and $PSCmdlet.ShouldProcess('smallest pending update', 'Download without installing')) {
    Write-Host "Searching for pending updates..."
    $session = New-Object -ComObject Microsoft.Update.Session
    $found   = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    $update  = $found.Updates | Where-Object { -not $_.IsDownloaded } | Sort-Object MaxDownloadSize | Select-Object -First 1
    if ($update) {
        Write-Host "Downloading: $($update.Title)"
        if (-not $update.EulaAccepted) { $update.AcceptEula() }
        $collection = New-Object -ComObject Microsoft.Update.UpdateColl
        [void]$collection.Add($update)
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $collection
        $result = $downloader.Download()
        if ($result.ResultCode -ne 2) { Write-Warning "Download did not succeed (result code $($result.ResultCode))." }
    } else {
        Write-Host "No pending updates left to download."
    }
}

# --- Pick files --------------------------------------------------------------------------
$files = @()
if ($Target -in 'Download', 'All') {
    $files += @(Get-ChildItem -LiteralPath (Join-Path $cache 'Download') -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -ge 4KB } |
        Sort-Object Length -Descending |
        Select-Object -First $MaxFiles)
    if ($files.Count -eq 0) { Write-Warning "No downloaded updates to corrupt. Try -DownloadFirst." }
}
if ($Target -in 'DataStore', 'All') {
    $db = Join-Path $cache 'DataStore\DataStore.edb'
    if (Test-Path -LiteralPath $db) { $files += Get-Item -LiteralPath $db -Force } else { Write-Warning "$db not found." }
}
if ($files.Count -eq 0) {
    Write-Host "Nothing to corrupt." -ForegroundColor Yellow
    exit 1
}

$totalBytes = ($files | Measure-Object Length -Sum).Sum
Write-Host "`nFiles to corrupt ($([Math]::Round($totalBytes / 1MB, 1)) MB, backed up first):"
$files | ForEach-Object { Write-Host "  $($_.FullName)" }

$freeBytes = (New-Object IO.DriveInfo $env:ProgramData.Substring(0, 1)).AvailableFreeSpace
if ($freeBytes -lt $totalBytes + 1GB) {
    Write-Host "Not enough free disk space for the backup. Use a lower -MaxFiles." -ForegroundColor Red
    exit 1
}
if (-not $PSCmdlet.ShouldProcess("$($files.Count) file(s) in $cache", 'Back up and CORRUPT')) { exit 0 }

# --- Back up everything, then corrupt --------------------------------------------------------
Stop-UpdateService
try {
    [void](New-Item -ItemType Directory -Path $backupDir)
    $index = 0
    $entries = foreach ($f in $files) {
        $backup = Join-Path $backupDir "$index.bak"
        Copy-Item -LiteralPath $f.FullName -Destination $backup -Confirm:$false
        [pscustomobject]@{ Path = $f.FullName; Backup = $backup }
        $index++
    }
    $entries | Export-Csv -LiteralPath $manifest -NoTypeInformation -Encoding UTF8 -Confirm:$false
} catch {
    Write-Host "Backup failed, nothing was corrupted: $($_.Exception.Message)" -ForegroundColor Red
    Remove-Item -LiteralPath $backupDir -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue
    Start-UpdateService
    exit 1
}

$done = 0
foreach ($e in $entries) {
    try {
        Set-FileCorrupted -Path $e.Path -Backup $e.Backup
        $done++
        Write-Host "Corrupted $($e.Path)" -ForegroundColor Yellow
    } catch {
        Write-Warning "Could not corrupt $($e.Path): $($_.Exception.Message)"
        # Don't leave a gap if the original was already deleted.
        if (-not (Test-Path -LiteralPath $e.Path)) {
            Copy-Item -LiteralPath $e.Backup -Destination $e.Path -Confirm:$false -ErrorAction Continue
        }
    }
}

if ($done -eq 0) {
    Write-Host "`nNo files were corrupted. Run -Restore to clean up, then try again." -ForegroundColor Red
    exit 1
}
Write-Host "`n$done file(s) corrupted. The update services were left stopped so Windows doesn't repair them first." -ForegroundColor Cyan
Write-Host "Next:"
Write-Host "  1. .\courrpt-update.ps1 -Verify          (should say FAIL)"
Write-Host "  2. .\rm-corupted-win-update.ps1"
Write-Host "  3. .\courrpt-update.ps1 -Verify          (should say PASS)"
Write-Host "  4. .\courrpt-update.ps1 -Restore         (deletes the backup; also undoes the corruption if you skip step 2)"

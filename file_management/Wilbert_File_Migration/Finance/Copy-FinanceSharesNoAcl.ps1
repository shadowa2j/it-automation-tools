[CmdletBinding()]
param(
    # Robocopy /MT max is 128. 8-16 is a reasonable starting point for typical file server links.
    # Push higher only if you have the bandwidth and the destination can keep up.
    [ValidateRange(1,128)]
    [int]$ThreadCount = 16,

    [string]$LogDirectory = 'C:\Logs\Robocopy',

    # Number of retries per failed file before giving up on it.
    [int]$RetryCount = 1,

    # Seconds to wait between retries. Kept short since most failures here will be
    # genuine access problems, not transient network blips, no point waiting long.
    [int]$RetryWaitSeconds = 1,

    # Backup mode (/B) requires the "Back up files and directories" user right
    # (SeBackupPrivilege), which is only present in an elevated process token, even for
    # local admin accounts. Left available here as a toggle in case an unexpected ACL
    # resolution issue turns up on one of these sources, but it is not expected to be
    # needed for this migration (unlike the ECPSYN run, IQMS05 and WPS-INAP-FS01W do not
    # have the same broken domain SID resolution problem).
    [switch]$UseBackupMode
)

<#
.SYNOPSIS
    Copies the Finance migration source shares to their consolidated destination shares,
    preserving last-modified timestamps but NOT NTFS permissions or ownership, so copied
    files/folders inherit permissions from the destination folder instead.

.DESCRIPTION
    Hardcoded list of source/destination pairs (see $copyPairs below), since this migration
    consolidates multiple sources into two destination shares rather than a single 1:1 copy.
    Each pair is run through Robocopy independently. If one pair fails outright (source or
    destination not reachable, or Robocopy reports failures), that failure is logged and the
    script moves on to the next pair rather than stopping the whole run, since a problem with
    one source share should not block the others from copying.

    Two of the three pairs (corp\finance and bel\data\finance) both land in the same
    destination share (\\wps-inap-fs01w\dfs_shares\finance). Robocopy is run once per source
    against that same destination, so files from both sources end up merged in the destination
    tree. No top-level folder name collisions between those two sources have been confirmed,
    but this does NOT check for top-level FILE (not folder) name collisions between them,
    if both sources have a loose file with the same name at their root, whichever copies
    second will overwrite the first with no warning.

    Robocopy's default behavior (compare by size and timestamp) means this script is safe to
    run more than once. The intended pattern for this migration is:
      1. Run once now, ahead of the weekend, to get the bulk of the data copied while shares
         are still live and in use.
      2. Take the shares offline Friday, then run this script again. Files that already
         copied clean and are unchanged get skipped quickly. Anything new, modified, or that
         was locked/in-use during the first pass gets picked up on this second run.

    Uses:
      - /COPY:DAT to preserve Data, Attributes, and Timestamps only, explicitly skipping
        S (Security/NTFS permissions), O (Owner), and U (aUditing), so files inherit fresh
        permissions from the destination folder.
      - /DCOPY:DAT does the same for folders.
      - /MT multithreading for faster large-scale copies.
      - /E to copy all subfolders including empty ones (non-destructive, does not delete
        anything at destination not present at source).
      - Retry and wait tuning for flaky network conditions.
      - A single combined log file across all pairs, appended to as each pair runs, so the
        whole run's history lives in one place.

.NOTES
    IMPORTANT: Because /COPY:DAT explicitly excludes S (Security), copied files and folders
    will NOT carry over source permissions. Whether they inherit destination permissions
    depends entirely on the destination folder having NTFS inheritance enabled. This script
    does NOT verify that for you.

    Ownership will still need to be taken and permissions reset to inherit-only afterward via
    Reset-InheritedPermissions.ps1, same as the ESC migration, since subfolder permissions on
    these sources are not fully known ahead of time.

    Robocopy does NOT copy SMB share-level permissions either way, this only ever affects
    NTFS permissions on files/folders.

    This script does NOT use /MIR. It will not delete anything at any destination.

    Each pair is wrapped in its own try/catch. A failure on one pair (path not reachable,
    or Robocopy reporting exit code 8+) is logged and the script continues to the next pair.
    The script's own exit code will be 1 if ANY pair failed, so it can still be used to signal
    a problem in a scheduled/unattended context, even though it did not stop early.

.EXAMPLE
    .\Copy-FinanceSharesNoAcl.ps1

.EXAMPLE
    .\Copy-FinanceSharesNoAcl.ps1 -ThreadCount 8 -Verbose
#>

$ErrorActionPreference = 'Stop'

# Hardcoded source/destination pairs for this migration. Update this list directly if any
# path changes, rather than passing -Source/-Destination on the command line.
$copyPairs = @(
    [PSCustomObject]@{ Source = '\\wps-inap-iqms05\CorpFinRpt';        Destination = '\\wps-inap-fs01w\dfs_shares\finance - confidential' }
    [PSCustomObject]@{ Source = '\\wps-inap-fs01w\corp\finance';       Destination = '\\wps-inap-fs01w\dfs_shares\finance' }
    [PSCustomObject]@{ Source = '\\wps-inap-fs01w\bel\data\finance';   Destination = '\\wps-inap-fs01w\dfs_shares\finance' }
)

function Test-PathAccessible {
    param([Parameter(Mandatory)][string]$Path)
    return (Test-Path -LiteralPath $Path)
}

if (-not (Test-Path -LiteralPath $LogDirectory)) {
    Write-Verbose "Log directory does not exist, creating: $LogDirectory"
    New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
}

$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$logFile   = Join-Path $LogDirectory "Robocopy_Finance_$timestamp.log"

Write-Host "Finance migration copy starting. Combined log: $logFile"
Write-Host "Pairs to process: $($copyPairs.Count)"
Write-Host ""

$pairResults  = [System.Collections.Generic.List[object]]::new()
$anyFailures  = $false

foreach ($pair in $copyPairs) {
    $source      = $pair.Source
    $destination = $pair.Destination

    Write-Host "----------------------------------------------------------------------"
    Write-Host "Pair: '$source' -> '$destination'"

    $record = [PSCustomObject]@{
        Source      = $source
        Destination = $destination
        Status      = ''
        Detail      = ''
    }

    try {
        if (-not (Test-PathAccessible -Path $source)) {
            throw "Source path is not accessible or does not exist: $source"
        }
        if (-not (Test-PathAccessible -Path $destination)) {
            throw "Destination path is not accessible or does not exist: $destination"
        }

        # A quoted path ending in a single trailing backslash breaks command line argument
        # parsing, since the backslash escapes the closing quote. Strip any trailing
        # backslash before passing to Robocopy.
        $sourceClean      = $source.TrimEnd('\')
        $destinationClean = $destination.TrimEnd('\')

        $robocopyArgs = @(
            $sourceClean
            $destinationClean
            '/E'
            '/COPY:DAT'
            '/DCOPY:DAT'
            "/MT:$ThreadCount"
            "/R:$RetryCount"
            "/W:$RetryWaitSeconds"
            '/TEE'
            "/LOG+:$logFile"
            '/NP'
        )

        if ($UseBackupMode) {
            Write-Verbose "Backup mode requested for this pair. Requires an elevated PowerShell session."
            $robocopyArgs += '/B'
        }

        Write-Host "Copying, permissions NOT preserved (inherit from destination). $ThreadCount threads."

        # Robocopy writes its own per-file error lines to stdout rather than stderr, but
        # relaxing ErrorActionPreference here anyway as cheap insurance against Windows
        # PowerShell 5.1 escalating any stray stderr line into a script-terminating error
        # before the exit code below gets checked.
        $priorEAP = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & robocopy.exe @robocopyArgs
            $exitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $priorEAP
        }

        # Robocopy exit codes are a bitmask, not a normal 0=success code. 0-7 are all
        # "success" in some form. 8+ means at least one failure occurred.
        switch ($exitCode) {
            0 { $record.Status = 'NoChanges';   Write-Host "No files needed copying. Destination already matched source." }
            1 { $record.Status = 'Copied';      Write-Host "Files copied successfully, no errors." }
            2 { $record.Status = 'ExtraFiles';  Write-Host "Extra files or directories detected at destination, no errors." }
            3 { $record.Status = 'CopiedExtra'; Write-Host "Files copied and extra files detected, no errors." }
            4 { $record.Status = 'Mismatch';    Write-Warning "Mismatched files detected. Review log: $logFile" }
            5 { $record.Status = 'CopiedMismatch'; Write-Warning "Files copied and mismatches detected. Review log: $logFile" }
            6 { $record.Status = 'MismatchExtra';  Write-Warning "Mismatches and extra files detected. Review log: $logFile" }
            7 { $record.Status = 'CopiedMismatchExtra'; Write-Warning "Files copied, mismatches, and extras detected. Review log: $logFile" }
            default {
                if ($exitCode -ge 8) {
                    throw "Robocopy reported failures (exit code $exitCode). At least one file or directory failed to copy. Review log: $logFile"
                } else {
                    $record.Status = 'UnexpectedExitCode'
                    Write-Warning "Robocopy returned an unexpected exit code: $exitCode. Review log: $logFile"
                }
            }
        }

        $record.Detail = "Robocopy exit code $exitCode"
    }
    catch {
        $record.Status = 'Failed'
        $record.Detail = $_.Exception.Message
        $anyFailures = $true
        Write-Warning "Pair failed: '$source' -> '$destination'. $($_.Exception.Message)"
        Write-Warning "Continuing to next pair."
    }

    $pairResults.Add($record)
    Write-Host ""
}

Write-Host "----------------------------------------------------------------------"
Write-Host "Summary:"
foreach ($r in $pairResults) {
    Write-Host ("  [{0}] '{1}' -> '{2}' ({3})" -f $r.Status, $r.Source, $r.Destination, $r.Detail)
}
Write-Host ""
Write-Host "Full log: $logFile"

if ($anyFailures) {
    Write-Warning "One or more pairs failed. Review the summary above and the log before proceeding."
    exit 1
}

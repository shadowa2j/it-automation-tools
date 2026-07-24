[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Source,

    [Parameter(Mandatory)]
    [string]$Destination,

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
    # local admin accounts. Defaulting to off since connecting with local admin credentials
    # directly (via net use) may already provide clean access without needing backup mode.
    # Set this switch AND run PowerShell elevated if you still hit Access Denied errors.
    [switch]$UseBackupMode
)

<#
.SYNOPSIS
    Copies all shares and content from ECPSYN to a destination file share, preserving
    last-modified timestamps but NOT NTFS permissions or ownership, so copied files/folders
    inherit permissions from the destination folder instead.

.DESCRIPTION
    Wraps Robocopy with:
      - /COPY:DAT to preserve Data, Attributes, and Timestamps only, explicitly skipping
        S (Security/NTFS permissions), O (Owner), and U (aUditing). This is the opposite
        intent of the Wilbert migration script, that one preserves ACLs, this one deliberately
        drops them so files inherit fresh permissions from the destination folder.
      - /DCOPY:DAT does the same for folders, so folder timestamps carry over but folder-level
        ACLs are also skipped and inherited from the destination parent instead.
      - /B (Backup mode) so the copy can read through ECPSYN's source ACLs even though domain
        SID resolution is currently broken there post-reset. Backup mode bypasses traversal
        checks using backup semantics rather than relying on the broken ACL entries resolving
        correctly. Requires the account running this to have the "Back up files and directories"
        user right, which local admin has by default.
      - /MT multithreading for faster large-scale copies
      - /E to copy all subfolders including empty ones (non-destructive, does not delete
        anything at destination not present at source)
      - Retry and wait tuning for flaky network conditions
      - Logging to a timestamped file for review after the run
      - Exit code check against Robocopy's known-good range (0-7)

.NOTES
    IMPORTANT: Because /COPY:DAT explicitly excludes S (Security), copied files and folders
    will NOT carry over source permissions. Whether they inherit destination permissions
    depends entirely on the destination folder having NTFS inheritance enabled. This script
    does NOT verify that for you. Test against a single subfolder first and confirm the
    resulting permissions look right before running the full copy.

    /B (backup mode) lets the copy read past broken/unresolvable ACLs on ECPSYN using the
    running account's backup privilege rather than the file's actual permission entries.
    This means a file that's unreadable due to a different problem (corruption, in-use lock)
    will still show up as a real failure in the log, /B only helps with the ACL resolution
    issue, not other read failures.

    Robocopy does NOT copy SMB share-level permissions either way, this only ever affects
    NTFS permissions on files/folders. Not relevant here since we're deliberately not copying
    NTFS permissions in this version, but noting it for consistency with the other script.

    This script does NOT use /MIR. It will not delete anything at the destination.

    AUTHENTICATION: This script does not handle credentials itself. Given the domain auth
    issue on ECPSYN, map a drive letter using the LOCAL admin account first, in the same
    session you'll run this script from:
        net use Z: \\10.175.10.35\sharename /user:admin YourNewPassword
    Then pass Z:\ as -Source. Drive mappings are tied to the logon session that created them,
    so map and run from the same window/context.

.EXAMPLE
    .\Copy-EcpsynSharesNoAcl.ps1 -Source 'Z:\' -Destination 'Y:\'

.EXAMPLE
    .\Copy-EcpsynSharesNoAcl.ps1 -Source '\\10.175.10.35\sharename' -Destination '\\destserver\share\path' -ThreadCount 16
#>

$ErrorActionPreference = 'Stop'

function Test-PathAccessible {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Path is not accessible or does not exist: $Path. If this is a network path or mapped drive requiring authentication, confirm the drive is mapped in this same session first."
    }
}

try {
    Write-Verbose "Validating source and destination paths are reachable..."
    Test-PathAccessible -Path $Source
    Test-PathAccessible -Path $Destination

    # A quoted path ending in a single trailing backslash (e.g. "Z:\") breaks command line
    # argument parsing, since the backslash escapes the closing quote. Strip any trailing
    # backslash before quoting for Robocopy.
    $sourceClean      = $Source.TrimEnd('\')
    $destinationClean = $Destination.TrimEnd('\')

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        Write-Verbose "Log directory does not exist, creating: $LogDirectory"
        New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
    }

    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $logFile   = Join-Path $LogDirectory "Robocopy_EcpsynNoAcl_$timestamp.log"

    Write-Verbose "Log file will be written to: $logFile"

    # Using the call operator (&) instead of Start-Process -ArgumentList so PowerShell
    # handles argument quoting itself.
    Write-Verbose "Starting Robocopy: $sourceClean -> $destinationClean"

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
        Write-Verbose "Backup mode requested. This requires an elevated PowerShell session, otherwise Robocopy will fail with a missing user rights error."
        $robocopyArgs += '/B'
    }

    Write-Host "Copying '$sourceClean' -> '$destinationClean' using $ThreadCount threads, permissions NOT preserved (inherit from destination). Backup mode: $($UseBackupMode.IsPresent). Logging to $logFile"

    # Robocopy normally writes everything, including its own per-file error lines, to stdout
    # rather than stderr, so this hasn't been an issue in practice. Relaxing ErrorActionPreference
    # here anyway as cheap insurance: if robocopy ever did write a genuine error to stderr (a
    # fatal startup-level problem, for instance), Windows PowerShell 5.1 would otherwise convert
    # that into a script-terminating NativeCommandError before the exit code below gets checked.
    $priorEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & robocopy.exe @robocopyArgs
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $priorEAP
    }

    # Robocopy exit codes are a bitmask, not a normal 0=success code.
    # 0-7 are all "success" in some form. 8+ means at least one failure occurred.
    switch ($exitCode) {
        0 { Write-Host "Robocopy completed. No files were copied, no failures. Destination already matched source." }
        1 { Write-Host "Robocopy completed successfully. Files were copied with no errors." }
        2 { Write-Host "Robocopy completed. Extra files or directories were detected at destination, no errors." }
        3 { Write-Host "Robocopy completed. Files copied and extra files detected, no errors." }
        4 { Write-Warning "Robocopy completed with mismatched files detected. Review log: $logFile" }
        5 { Write-Warning "Robocopy completed with files copied and mismatches detected. Review log: $logFile" }
        6 { Write-Warning "Robocopy completed with mismatches and extra files. Review log: $logFile" }
        7 { Write-Warning "Robocopy completed with files copied, mismatches, and extras. Review log: $logFile" }
        default {
            if ($exitCode -ge 8) {
                throw "Robocopy reported failures (exit code $exitCode). At least one file or directory failed to copy. Review log: $logFile"
            } else {
                Write-Warning "Robocopy returned an unexpected exit code: $exitCode. Review log: $logFile"
            }
        }
    }

    Write-Host "Done. Full log available at $logFile"
}
catch {
    Write-Error "Copy operation failed: $($_.Exception.Message)"
    exit 1
}

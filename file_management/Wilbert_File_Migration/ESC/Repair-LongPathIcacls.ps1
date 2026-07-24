[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$FailuresCsv,

    # The UNC share root that was originally passed to Reset-InheritedPermissions.ps1,
    # used to compute each failed item's path relative to the share.
    [Parameter(Mandatory)]
    [string]$ShareRoot,

    # An unused drive letter to temporarily map the share to. Checked for availability
    # before use, script will not proceed if it's already in use by something else.
    [string]$DriveLetter = 'Z',

    [string]$LogDirectory = 'C:\Logs\PermissionsReset',

    [switch]$Force
)

<#
.SYNOPSIS
    Retries icacls /reset against only the specific files that failed in a prior run due to
    exceeding the Windows MAX_PATH (260 character) limit, using a drive-letter mapping
    combined with the \\?\ extended-length path prefix to bypass that limit.

.DESCRIPTION
    icacls (and takeown) are older Win32 tools that do not reliably handle paths over 260
    characters, even on systems with Windows' long path policy enabled. The \\?\ prefix is
    the documented Windows mechanism for bypassing MAX_PATH, but it has inconsistent real-world
    support when applied directly to UNC paths (\\?\UNC\server\share\...). The more reliable
    combination, confirmed across multiple real-world reports of this exact icacls failure, is
    to map the UNC share to a local drive letter first, then apply the \\?\ prefix to that
    drive letter.

    This script:
      1. Reads the parsed failures CSV produced by Get-IcaclsLogFailures.ps1 (columns: Path,
         ErrorMessage).
      2. Maps -ShareRoot to -DriveLetter via net use.
      3. For each failed file, computes its path relative to -ShareRoot and constructs the
         \\?\<DriveLetter>:\<relative path> form.
      4. Runs icacls /reset /Q against that specific file (not recursive, since each failure
         is an individual file, not a folder).
      5. Unmaps the drive letter when done, even if the script is interrupted (handled in a
         finally block).

.NOTES
    Supports -WhatIf. Running with -WhatIf shows which files would be retried without mapping
    a drive or changing any permissions.

    This targets files specifically, not folders. If any of the original 5605 failures were
    actually folders rather than files (unlikely given the error pattern, but not something
    this script assumes away), those would need a recursive /T pass instead, this script will
    still attempt it but a folder-level failure may need different handling. Check the retry
    results CSV afterward.

    Only worth using if you've confirmed (as with this run) that the failures are genuinely all
    long-path related. If any failures are a different root cause (locked files, corrupted
    entries, etc.), retrying with this method will just fail again for those, with a different
    error message that should show up clearly in the retry results.

.EXAMPLE
    .\Repair-LongPathIcacls.ps1 -FailuresCsv 'C:\Logs\PermissionsReset\IcaclsFailures_Parsed.csv' -ShareRoot '\\wps-inap-fs01w\dfs_shares\esc' -WhatIf

.EXAMPLE
    .\Repair-LongPathIcacls.ps1 -FailuresCsv 'C:\Logs\PermissionsReset\IcaclsFailures_Parsed.csv' -ShareRoot '\\wps-inap-fs01w\dfs_shares\esc' -Force
#>

$ErrorActionPreference = 'Stop'

try {
    if (-not (Test-Path -LiteralPath $FailuresCsv)) {
        throw "Failures CSV not found: $FailuresCsv"
    }

    $driveTestPath = "${DriveLetter}:\"
    if (Test-Path -LiteralPath $driveTestPath) {
        throw "Drive letter '$DriveLetter`:' is already in use. Pick a different -DriveLetter or free it up first."
    }

    $shareRootClean = $ShareRoot.TrimEnd('\')

    $failures = Import-Csv -Path $FailuresCsv
    if (-not $failures -or $failures.Count -eq 0) {
        Write-Host "No rows found in the failures CSV. Nothing to retry."
        return
    }

    Write-Host "Loaded $($failures.Count) failed item(s) from $FailuresCsv"

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
    }
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $retryLog  = Join-Path $LogDirectory "IcaclsRetry_$timestamp.csv"

    if (-not $Force -and -not $WhatIfPreference) {
        $confirmation = Read-Host "This will map drive $DriveLetter`: to '$shareRootClean' and retry $($failures.Count) file(s) using the \\?\ long-path prefix. Type YES to continue"
        if ($confirmation -ne 'YES') {
            Write-Host "Cancelled. No changes made."
            return
        }
    }

    if ($WhatIfPreference) {
        Write-Host "WhatIf: would map $DriveLetter`: to '$shareRootClean' and retry the following files:"
        foreach ($f in $failures) {
            Write-Host "  WhatIf: would retry '$($f.Path)'"
        }
        return
    }

    Write-Host "Mapping $DriveLetter`: to '$shareRootClean'..."
    & net.exe use "${DriveLetter}:" "$shareRootClean" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to map drive letter $DriveLetter`: to $shareRootClean (net use exit code $LASTEXITCODE). Confirm the share path and that the drive letter isn't already in use."
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $retrySuccessCount = 0
    $retryFailCount    = 0

    try {
        foreach ($item in $failures) {
            $originalPath = $item.Path

            if (-not $originalPath.StartsWith($shareRootClean, [System.StringComparison]::OrdinalIgnoreCase)) {
                $results.Add([PSCustomObject]@{
                    OriginalPath = $originalPath
                    RetryPath    = ''
                    Status       = 'Skipped'
                    Detail       = "Path does not start with the provided ShareRoot ('$shareRootClean'), cannot compute a relative path safely."
                })
                $retryFailCount++
                continue
            }

            $relativePath = $originalPath.Substring($shareRootClean.Length).TrimStart('\')
            $retryPath    = "\\?\${DriveLetter}:\$relativePath"

            $record = [PSCustomObject]@{
                OriginalPath = $originalPath
                RetryPath    = $retryPath
                Status       = ''
                Detail       = ''
            }

            $itemLog = Join-Path $LogDirectory "IcaclsRetry_Item_$timestamp.log"

            $priorEAP = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                & icacls.exe $retryPath /reset /Q *>> $itemLog
                $exitCode = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $priorEAP
            }

            if ($exitCode -eq 0) {
                $record.Status = 'Succeeded'
                $retrySuccessCount++
            }
            else {
                $record.Status = 'Failed'
                $record.Detail = "icacls exit code $exitCode, see $itemLog"
                $retryFailCount++
            }

            $results.Add($record)
        }
    }
    finally {
        Write-Host "Unmapping $DriveLetter`:..."
        & net.exe use "${DriveLetter}:" /delete /y *> $null
    }

    $results | Export-Csv -Path $retryLog -NoTypeInformation

    Write-Host ""
    Write-Host "Done. Retried: $($failures.Count) | Succeeded: $retrySuccessCount | Still failed: $retryFailCount"
    Write-Host "Full detail: $retryLog"

    if ($retryFailCount -gt 0) {
        Write-Warning "$retryFailCount item(s) still failed on retry. These likely need individual attention, review $retryLog for specifics."
    }
}
catch {
    Write-Error "Long path repair failed: $($_.Exception.Message)"
    # Best-effort cleanup of the drive mapping if something went wrong before the main
    # try/finally block was reached.
    & net.exe use "${DriveLetter}:" /delete /y *> $null 2>&1
    exit 1
}

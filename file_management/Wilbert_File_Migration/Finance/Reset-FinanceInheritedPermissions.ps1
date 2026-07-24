[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$Path,

    [string]$LogDirectory = 'C:\Logs\PermissionsReset',

    # Skips the interactive confirmation prompt. Off by default since this is destructive
    # and irreversible without a prior permissions backup.
    [switch]$Force,

    # Skips the takeown pass entirely. Use this if ownership was already successfully taken
    # in a prior run and only the icacls reset needs to be redone.
    [switch]$SkipTakeOwnership,

    # An unused drive letter to temporarily map $Path to, used only if icacls reports
    # failures on the initial pass, so the retry can use the \\?\ prefix on a mapped drive
    # letter rather than a raw UNC path. Checked for availability before use.
    [string]$DriveLetter = 'Z',

    # Path to SetACL.exe, used only as a final fallback for items that still fail after the
    # drive-letter + \\?\ prefix retry. Download from https://helgeklein.com/setacl/ if not
    # already present.
    [string]$SetAclPath = 'C:\Tools\SetACL.exe',

    # Skips the SetACL fallback stage entirely. If set, anything still failing after the
    # drive-letter retry is left in the final failures CSV for manual handling instead.
    [switch]$SkipSetAclFallback
)

<#
.SYNOPSIS
    Recursively takes ownership of everything under a path, resets NTFS permissions to
    inherit-only, then automatically detects and repairs any long-path-related failures from
    that reset in the same run.

.DESCRIPTION
    This combines what were previously four separate ESC-migration scripts into one:

      1. takeown /F /R /D Y - recursively takes ownership of every file and folder under
         the path (skipped if -SkipTakeOwnership).
      2. icacls /reset /T /C /Q - strips all explicit ACEs recursively and resets every
         file/folder to inherit-only from its parent.
      3. The resulting icacls log is parsed inline (same logic as the old
         Get-IcaclsLogFailures.ps1) to find every per-item failure line, without needing a
         separate script run or manual log inspection.
      4. If any failures are found, they are retried automatically: $Path is temporarily
         mapped to a drive letter, and each failed item is retried via icacls /reset /Q
         against the \\?\<DriveLetter>:\<relative path> form, which reliably bypasses the
         260-character MAX_PATH limit that icacls does not otherwise handle (same logic as
         the old Repair-LongPathIcacls.ps1).
      5. Anything still failing after that retry is passed to SetACL.exe as a final
         fallback, which has native long-path support built in (same logic as the old
         Repair-LongPathSetAcl.ps1). Skipped if -SkipSetAclFallback is set or SetACL.exe is
         not found at -SetAclPath.

    A final CSV log lists anything that is STILL failing after all three passes (icacls,
    drive-letter retry, SetACL), so those specific items can be reviewed and handled
    individually. If everything succeeds, the CSV is not created and the summary says so.

.NOTES
    REQUIRES AN ELEVATED SESSION for the takeown/icacls stages. SeTakeOwnershipPrivilege is
    only present in an elevated process token, even for local admin accounts. The script
    checks for this and stops before making any changes if it's not elevated.

    THIS IS DESTRUCTIVE AND NOT EASILY REVERSIBLE. Once explicit ACEs are stripped, the
    original permission structure is gone unless exported first. There is no backup step
    built into this script. If a rollback option is wanted, export existing ACLs first with:
        icacls "$Path" /save acl_backup.txt /T

    This does NOT touch ownership or permissions on $Path's PARENT. Only $Path and everything
    beneath it are affected.

    The drive-letter retry targets FILES specifically, not folders, since a recursive /T pass
    against a mapped drive is a different operation. If any failed item turns out to be a
    folder rather than a file, this script will still attempt the same retry against it, but
    the result may need individual follow-up, check the final failures CSV.

    The drive-letter retry stage is skipped (with a warning, not an error) if -DriveLetter is
    already in use by something else on this machine. In that case, all initial failures fall
    straight through to the SetACL fallback stage instead.

    Supports -WhatIf for the takeown/icacls stages. Running with -WhatIf shows what would
    happen without taking ownership or modifying any permissions. The repair stages only run
    when actual changes were made, so -WhatIf naturally skips them too since there would be
    nothing to repair.

.EXAMPLE
    .\Reset-FinanceInheritedPermissions.ps1 -Path '\\wps-inap-fs01w\dfs_shares\finance' -WhatIf

.EXAMPLE
    .\Reset-FinanceInheritedPermissions.ps1 -Path '\\wps-inap-fs01w\dfs_shares\finance - confidential' -Force
#>

$ErrorActionPreference = 'Stop'

function Test-IsElevated {
    $identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-IcaclsLogFailures {
    # Parses an icacls log written via PowerShell's *> redirection (UTF-16 encoded) and
    # extracts every per-item failure line. Same matching logic as the old
    # Get-IcaclsLogFailures.ps1 script.
    param([Parameter(Mandatory)][string]$LogPath)

    if (-not (Test-Path -LiteralPath $LogPath)) {
        return @()
    }

    $rawContent = Get-Content -LiteralPath $LogPath -Encoding Unicode -Raw -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($rawContent)) {
        $rawContent = Get-Content -LiteralPath $LogPath -Raw -ErrorAction Stop
    }
    if ([string]::IsNullOrWhiteSpace($rawContent)) {
        return @()
    }

    $normalized = $rawContent -replace '\r?\n', ' ' -replace '\s{2,}', ' '
    $pattern = '(?<Path>(?:\\\\|[A-Za-z]:\\)[^:]+?):\s*(?<Error>[^\\]+?)(?=\s+(?:\\\\|[A-Za-z]:\\)|$)'
    $matches = [regex]::Matches($normalized, $pattern)

    $results = foreach ($m in $matches) {
        [PSCustomObject]@{
            Path         = $m.Groups['Path'].Value.Trim()
            ErrorMessage = $m.Groups['Error'].Value.Trim()
        }
    }
    return $results
}

try {
    if (-not (Test-IsElevated)) {
        throw "This session is not elevated. SeTakeOwnershipPrivilege requires an elevated PowerShell session even for local admin accounts. Reopen PowerShell as Administrator and try again."
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Path does not exist or is not accessible: $Path"
    }

    $pathClean = $Path.TrimEnd('\')

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        Write-Verbose "Log directory does not exist, creating: $LogDirectory"
        New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
    }

    $timestamp   = Get-Date -Format 'yyyyMMdd_HHmmss'
    $takeownLog  = Join-Path $LogDirectory "TakeOwn_$timestamp.log"
    $icaclsLog   = Join-Path $LogDirectory "IcaclsReset_$timestamp.log"
    $retryLog    = Join-Path $LogDirectory "LongPathRetry_$timestamp.csv"
    $itemLog     = Join-Path $LogDirectory "LongPathRetry_Item_$timestamp.log"
    $setAclLog   = Join-Path $LogDirectory "SetAclRetry_$timestamp.log"
    $finalFailCsv = Join-Path $LogDirectory "StillFailing_$timestamp.csv"

    Write-Warning "This will take ownership of EVERYTHING under '$pathClean' and strip ALL explicit permissions, resetting to inherit-only from the parent. This is not easily reversible."

    if (-not $Force -and -not $PSCmdlet.ShouldProcess($pathClean, "Take ownership and reset permissions to inherit-only")) {
        Write-Host "No changes made. Re-run with -Force to skip this prompt, or without -WhatIf to actually apply changes."
        return
    }

    # ---- Step 1: Take ownership ----
    if ($SkipTakeOwnership) {
        Write-Host "Skipping Step 1 (takeown) as requested via -SkipTakeOwnership. Assuming ownership was already taken in a prior run."
    }
    else {
        Write-Host "Step 1 of 3: Taking ownership recursively under '$pathClean'. Logging to $takeownLog"

        # Native tools write per-file problems to stderr as their normal way of reporting and
        # continuing. With $ErrorActionPreference = 'Stop' set above, Windows PowerShell 5.1
        # would otherwise convert ANY stderr line into a script-terminating error, defeating
        # /D Y's continue-past-errors behavior. Relaxed temporarily just for this call.
        $priorEAP = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & takeown.exe /F $pathClean /R /D Y *> $takeownLog
            $takeownExit = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $priorEAP
        }

        if ($takeownExit -ne 0) {
            Write-Warning "takeown reported a non-zero exit code ($takeownExit). Some files or folders may not have had ownership taken. Review log: $takeownLog"
        } else {
            Write-Host "Ownership take completed."
        }
    }

    # ---- Step 2: Reset permissions ----
    Write-Host "Step 2 of 3: Resetting permissions to inherit-only under '$pathClean'. Logging to $icaclsLog"

    $priorEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & icacls.exe $pathClean /reset /T /C /Q *> $icaclsLog
        $icaclsExit = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $priorEAP
    }

    if ($icaclsExit -ne 0) {
        Write-Warning "icacls reported a non-zero exit code ($icaclsExit). Checking the log for specific failures next."
    } else {
        Write-Host "Permissions reset completed with exit code 0."
    }

    # ---- Step 3: Parse the icacls log for per-item failures ----
    Write-Host "Step 3 of 3: Checking icacls log for per-item failures (likely long-path related)..."
    $initialFailures = Get-IcaclsLogFailures -LogPath $icaclsLog

    if (-not $initialFailures -or $initialFailures.Count -eq 0) {
        Write-Host ""
        Write-Host "No per-item failures detected. Permissions reset completed cleanly under '$pathClean'."
        Write-Host "Logs: $takeownLog / $icaclsLog"
        return
    }

    Write-Warning "$($initialFailures.Count) item(s) failed during the icacls reset. Attempting automatic long-path repair..."

    $repairResults    = [System.Collections.Generic.List[object]]::new()
    $icaclsRetryOk     = 0
    $icaclsRetryFail   = 0
    $driveMappingUsable = $true

    $driveTestPath = "${DriveLetter}:\"
    if (Test-Path -LiteralPath $driveTestPath) {
        Write-Warning "Drive letter '$DriveLetter`:' is already in use on this machine. Skipping the drive-letter retry stage, all initial failures will go straight to the SetACL fallback instead."
        $driveMappingUsable = $false
    }

    if ($driveMappingUsable) {
        Write-Host "Mapping $DriveLetter`: to '$pathClean' for the long-path retry..."
        & net.exe use "${DriveLetter}:" "$pathClean" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Failed to map drive letter $DriveLetter`: to $pathClean (net use exit code $LASTEXITCODE). Skipping the drive-letter retry stage, all initial failures will go straight to the SetACL fallback instead."
            $driveMappingUsable = $false
        }
    }

    if ($driveMappingUsable) {
        try {
            foreach ($item in $initialFailures) {
                $originalPath = $item.Path

                $record = [PSCustomObject]@{
                    OriginalPath = $originalPath
                    RetryPath    = ''
                    Stage        = 'IcaclsDriveRetry'
                    Status       = ''
                    Detail       = ''
                }

                if (-not $originalPath.StartsWith($pathClean, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $record.Status = 'Skipped'
                    $record.Detail = "Path does not start with '$pathClean', cannot compute a relative path safely."
                    $icaclsRetryFail++
                    $repairResults.Add($record)
                    continue
                }

                $relativePath = $originalPath.Substring($pathClean.Length).TrimStart('\')
                $retryPath    = "\\?\${DriveLetter}:\$relativePath"
                $record.RetryPath = $retryPath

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
                    $icaclsRetryOk++
                }
                else {
                    $record.Status = 'Failed'
                    $record.Detail = "icacls exit code $exitCode, see $itemLog"
                    $icaclsRetryFail++
                }

                $repairResults.Add($record)
            }
        }
        finally {
            Write-Host "Unmapping $DriveLetter`:..."
            & net.exe use "${DriveLetter}:" /delete /y *> $null
        }
    }
    else {
        # Drive mapping wasn't usable, so every initial failure is carried forward untried
        # to the SetACL stage.
        foreach ($item in $initialFailures) {
            $repairResults.Add([PSCustomObject]@{
                OriginalPath = $item.Path
                RetryPath    = ''
                Stage        = 'IcaclsDriveRetry'
                Status       = 'Skipped'
                Detail       = 'Drive-letter mapping was not usable, see warning above.'
            })
            $icaclsRetryFail++
        }
    }

    $repairResults | Export-Csv -Path $retryLog -NoTypeInformation
    Write-Host "Drive-letter retry stage done. Succeeded: $icaclsRetryOk | Still failing: $icaclsRetryFail"
    Write-Host "Retry detail: $retryLog"

    # ---- SetACL fallback for anything still failing ----
    $stillFailing = $repairResults | Where-Object { $_.Status -ne 'Succeeded' }
    $setAclResults    = [System.Collections.Generic.List[object]]::new()
    $setAclOk    = 0
    $setAclFail  = 0

    if ($stillFailing.Count -gt 0 -and -not $SkipSetAclFallback) {
        if (-not (Test-Path -LiteralPath $SetAclPath)) {
            Write-Warning "SetACL.exe not found at '$SetAclPath'. Skipping the SetACL fallback stage. $($stillFailing.Count) item(s) remain unresolved, see the final failures CSV."
        }
        else {
            Write-Host "Attempting SetACL fallback for $($stillFailing.Count) still-failing item(s)..."
            foreach ($row in $stillFailing) {
                $targetPath = $row.OriginalPath

                $record = [PSCustomObject]@{
                    Path   = $targetPath
                    Stage  = 'SetAclFallback'
                    Status = ''
                    Detail = ''
                }

                $priorEAP = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    & $SetAclPath -on $targetPath -ot file `
                        -actn clear -clr "dacl" `
                        -actn setprot -op "dacl:np" `
                        -log $setAclLog -silent -ignoreerr
                    $exitCode = $LASTEXITCODE
                }
                finally {
                    $ErrorActionPreference = $priorEAP
                }

                if ($exitCode -eq 0) {
                    $record.Status = 'Succeeded'
                    $setAclOk++
                }
                else {
                    $record.Status = 'Failed'
                    $record.Detail = "SetACL exit code $exitCode, see $setAclLog"
                    $setAclFail++
                }

                $setAclResults.Add($record)
            }
            Write-Host "SetACL fallback done. Succeeded: $setAclOk | Still failing: $setAclFail"
            Write-Host "SetACL log: $setAclLog"
        }
    }
    elseif ($stillFailing.Count -gt 0 -and $SkipSetAclFallback) {
        Write-Warning "SkipSetAclFallback was set. $($stillFailing.Count) item(s) remain unresolved, see the final failures CSV."
    }

    # ---- Final still-failing list ----
    $setAclSucceededPaths = $setAclResults | Where-Object { $_.Status -eq 'Succeeded' } | Select-Object -ExpandProperty Path
    $finalStillFailing = $stillFailing | Where-Object { $setAclSucceededPaths -notcontains $_.OriginalPath }

    Write-Host ""
    Write-Host "----------------------------------------------------------------------"
    Write-Host "Summary for '$pathClean':"
    Write-Host "  Initial icacls failures     : $($initialFailures.Count)"
    Write-Host "  Fixed by drive-letter retry : $icaclsRetryOk"
    Write-Host "  Fixed by SetACL fallback    : $setAclOk"
    Write-Host "  STILL FAILING               : $($finalStillFailing.Count)"

    if ($finalStillFailing.Count -gt 0) {
        $finalStillFailing | Select-Object @{N='Path';E={$_.OriginalPath}}, @{N='LastKnownDetail';E={$_.Detail}} |
            Export-Csv -Path $finalFailCsv -NoTypeInformation
        Write-Warning "$($finalStillFailing.Count) item(s) are still failing after all repair attempts. These need individual review, see: $finalFailCsv"
    }
    else {
        Write-Host "All initially-failed items were successfully repaired."
    }

    Write-Host ""
    Write-Host "All logs: $takeownLog / $icaclsLog / $retryLog$(if (Test-Path -LiteralPath $setAclLog) { " / $setAclLog" })$(if ($finalStillFailing.Count -gt 0) { " / $finalFailCsv" })"
}
catch {
    Write-Error "Permissions reset failed: $($_.Exception.Message)"
    # Best-effort cleanup of the drive mapping if something went wrong before its own
    # try/finally block was reached.
    & net.exe use "${DriveLetter}:" /delete /y *> $null 2>&1
    exit 1
}

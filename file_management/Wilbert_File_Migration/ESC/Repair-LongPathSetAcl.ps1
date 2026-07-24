[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$RetryCsv,

    # Path to SetACL.exe. Download from https://helgeklein.com/setacl/ if not already present.
    [string]$SetAclPath = 'C:\Tools\SetACL.exe',

    [string]$LogDirectory = 'C:\Logs\PermissionsReset',

    [switch]$Force
)

<#
.SYNOPSIS
    Retries permission resets for files that still failed after the drive-letter + \\?\ prefix
    approach, using SetACL.exe, which has native long-path handling built in.

.DESCRIPTION
    Reads the retry results CSV produced by Repair-LongPathIcacls.ps1, filters to rows with
    Status = 'Failed', and for each one runs SetACL.exe against the ORIGINAL absolute UNC path
    (not the \\?\ drive-letter form used previously). SetACL documents that it converts
    absolute paths to the kernel's required long-path format internally, so no manual prefix
    or drive mapping is needed here.

    For each file, two SetACL actions are combined in one call:
      - clear (dacl): strips any leftover non-inherited (explicit) permissions
      - setprot (dacl:np): sets the DACL to "not protected", meaning it inherits from its
        parent folder

    SetACL processes 'clear' before 'setprot' regardless of the order they're specified on the
    command line (documented action processing order), so this correctly mirrors what
    icacls /reset does: strip explicit ACEs, then enable inheritance.

.NOTES
    Supports -WhatIf. Running with -WhatIf lists which files would be retried without calling
    SetACL or changing anything.

    Requires SetACL.exe, a free third-party tool, not included with Windows. Download it from
    https://helgeklein.com/setacl/ before running this script.

    SetACL has its own -log parameter for native logging, avoiding the PowerShell redirection
    encoding/buffering issues seen with icacls in this migration. This script still wraps each
    call with a relaxed ErrorActionPreference as defensive insurance, consistent with the other
    scripts in this migration, in case SetACL ever writes to stderr in a way that would
    otherwise be escalated into a terminating error under Windows PowerShell 5.1.

.EXAMPLE
    .\Repair-LongPathSetAcl.ps1 -RetryCsv 'C:\Logs\PermissionsReset\IcaclsRetry_20260711_163911.csv' -WhatIf

.EXAMPLE
    .\Repair-LongPathSetAcl.ps1 -RetryCsv 'C:\Logs\PermissionsReset\IcaclsRetry_20260711_163911.csv' -SetAclPath 'C:\Tools\SetACL.exe' -Force
#>

$ErrorActionPreference = 'Stop'

try {
    if (-not (Test-Path -LiteralPath $RetryCsv)) {
        throw "Retry CSV not found: $RetryCsv"
    }

    if (-not (Test-Path -LiteralPath $SetAclPath)) {
        throw "SetACL.exe not found at '$SetAclPath'. Download it from https://helgeklein.com/setacl/ first, or pass the correct path via -SetAclPath."
    }

    $allRows = Import-Csv -Path $RetryCsv
    $stillFailed = $allRows | Where-Object { $_.Status -eq 'Failed' }

    if (-not $stillFailed -or $stillFailed.Count -eq 0) {
        Write-Host "No rows with Status = 'Failed' found in $RetryCsv. Nothing to retry."
        return
    }

    Write-Host "Found $($stillFailed.Count) still-failing item(s) to retry with SetACL."

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
    }
    $timestamp   = Get-Date -Format 'yyyyMMdd_HHmmss'
    $resultsCsv  = Join-Path $LogDirectory "SetAclRetry_$timestamp.csv"
    $setAclLog   = Join-Path $LogDirectory "SetAclRetry_$timestamp.log"

    if ($WhatIfPreference) {
        Write-Host "WhatIf: would retry the following files using SetACL:"
        foreach ($row in $stillFailed) {
            Write-Host "  WhatIf: would retry '$($row.OriginalPath)'"
        }
        return
    }

    if (-not $Force) {
        $confirmation = Read-Host "This will run SetACL against $($stillFailed.Count) file(s) to clear explicit permissions and re-enable inheritance. Type YES to continue"
        if ($confirmation -ne 'YES') {
            Write-Host "Cancelled. No changes made."
            return
        }
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $successCount = 0
    $failCount    = 0

    foreach ($row in $stillFailed) {
        $targetPath = $row.OriginalPath

        $record = [PSCustomObject]@{
            Path   = $targetPath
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
            $successCount++
        }
        else {
            $record.Status = 'Failed'
            $record.Detail = "SetACL exit code $exitCode, see $setAclLog"
            $failCount++
        }

        $results.Add($record)
    }

    $results | Export-Csv -Path $resultsCsv -NoTypeInformation

    Write-Host ""
    Write-Host "Done. Retried: $($stillFailed.Count) | Succeeded: $successCount | Still failed: $failCount"
    Write-Host "Results: $resultsCsv"
    Write-Host "SetACL log: $setAclLog"

    if ($failCount -gt 0) {
        Write-Warning "$failCount item(s) still failed even with SetACL. These are likely a genuinely different problem (not path length) and need individual review."
    }
}
catch {
    Write-Error "SetACL retry failed: $($_.Exception.Message)"
    exit 1
}

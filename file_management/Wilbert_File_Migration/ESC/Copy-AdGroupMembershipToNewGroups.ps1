[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$LogDirectory = 'C:\Logs\ADGroupMigration'
)

<#
.SYNOPSIS
    Copies AD group memberships from legacy ESC groups to their new standardized DFS
    permission group equivalents, based on a fixed mapping table.

.DESCRIPTION
    For each source/target pair below, reads the DIRECT members of the source group and adds
    any that aren't already members of the target group. This is additive only: no one is
    removed from the target group, and the source (old) groups are left completely untouched.

    Mapping used:
      ESC-Public      -> WPS-INAP-FS01W_DFS_ESC_Public_Modify
      ESC-U           -> WPS-INAP-FS01W_DFS_ESC_ISO_TS-16949_Modify
      ESC-U-ReadOnly  -> WPS-INAP-FS01W_DFS_ESC_ISO_TS-16949_Read
      ESC-X           -> WPS-INAP-FS01W_DFS_ESC_Quality_Modify
      ESC-Q           -> WPS-INAP-FS01W_DFS_ESC_Quality_Modify

    Note ESC-X and ESC-Q both feed the same target group. Members of either source group end
    up in that one target group, with duplicates across the two handled automatically (a
    member already added from one source is simply skipped when found again in the other).

.NOTES
    Requires the ActiveDirectory PowerShell module (RSAT) to be installed and importable.

    Uses direct group membership only (Get-ADGroupMember without -Recursive). If any source
    group has another GROUP nested inside it as a member, that nested group itself gets added
    to the target group as a single object, its underlying users are not expanded out
    individually. If you need nested groups flattened to individual users instead, this script
    would need -Recursive added and a filter for user objects specifically, let me know if
    that's actually the case here before relying on this as-is.

    Each add is wrapped in its own try/catch so one bad account (disabled, in a different OU
    scope than expected, whatever) doesn't stop the rest of the run. Every action, success or
    failure, is logged to a CSV for review afterward.

    Supports -WhatIf to preview every add that would happen without changing any group
    membership.

.EXAMPLE
    .\Copy-AdGroupMembershipToNewGroups.ps1 -WhatIf

.EXAMPLE
    .\Copy-AdGroupMembershipToNewGroups.ps1
#>

$ErrorActionPreference = 'Stop'

$mappings = @(
    [PSCustomObject]@{ Source = 'ESC-Public';     Target = 'WPS-INAP-FS01W_DFS_ESC_Public_Modify' }
    [PSCustomObject]@{ Source = 'ESC-U';           Target = 'WPS-INAP-FS01W_DFS_ESC_ISO_TS-16949_Modify' }
    [PSCustomObject]@{ Source = 'ESC-U-ReadOnly';  Target = 'WPS-INAP-FS01W_DFS_ESC_ISO_TS-16949_Read' }
    [PSCustomObject]@{ Source = 'ESC-X';           Target = 'WPS-INAP-FS01W_DFS_ESC_Quality_Modify' }
    [PSCustomObject]@{ Source = 'ESC-Q';           Target = 'WPS-INAP-FS01W_DFS_ESC_Quality_Modify' }
)

try {
    if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
        throw "The ActiveDirectory PowerShell module is not available. Install RSAT / the AD module first."
    }
    Import-Module ActiveDirectory -ErrorAction Stop

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
    }
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $logFile   = Join-Path $LogDirectory "ADGroupMigration_$timestamp.csv"

    $results = [System.Collections.Generic.List[object]]::new()
    $addedCount   = 0
    $skippedCount = 0
    $errorCount   = 0

    foreach ($mapping in $mappings) {
        Write-Host ""
        Write-Host "Processing: $($mapping.Source) -> $($mapping.Target)"

        # Validate both groups exist before doing anything for this mapping. If either is
        # missing, log it clearly and move on to the next mapping rather than guessing.
        try {
            $sourceGroup = Get-ADGroup -Identity $mapping.Source -ErrorAction Stop
        }
        catch {
            Write-Warning "Source group '$($mapping.Source)' not found or not accessible: $($_.Exception.Message)"
            $results.Add([PSCustomObject]@{
                SourceGroup = $mapping.Source
                TargetGroup = $mapping.Target
                Member      = ''
                Status      = 'SourceGroupNotFound'
                Detail      = $_.Exception.Message
            })
            $errorCount++
            continue
        }

        try {
            $targetGroup = Get-ADGroup -Identity $mapping.Target -ErrorAction Stop
        }
        catch {
            Write-Warning "Target group '$($mapping.Target)' not found or not accessible: $($_.Exception.Message)"
            $results.Add([PSCustomObject]@{
                SourceGroup = $mapping.Source
                TargetGroup = $mapping.Target
                Member      = ''
                Status      = 'TargetGroupNotFound'
                Detail      = $_.Exception.Message
            })
            $errorCount++
            continue
        }

        try {
            $sourceMembers = Get-ADGroupMember -Identity $sourceGroup -ErrorAction Stop
        }
        catch {
            Write-Warning "Could not read members of '$($mapping.Source)': $($_.Exception.Message)"
            $results.Add([PSCustomObject]@{
                SourceGroup = $mapping.Source
                TargetGroup = $mapping.Target
                Member      = ''
                Status      = 'CouldNotReadSourceMembers'
                Detail      = $_.Exception.Message
            })
            $errorCount++
            continue
        }

        if (-not $sourceMembers) {
            Write-Host "  No members found in '$($mapping.Source)'. Nothing to copy."
            continue
        }

        # Build a lookup of who's already in the target group, so we can skip them cleanly
        # instead of relying on Add-ADGroupMember to error out on duplicates.
        try {
            $existingTargetMembers = Get-ADGroupMember -Identity $targetGroup -ErrorAction Stop |
                Select-Object -ExpandProperty DistinguishedName
        }
        catch {
            Write-Warning "Could not read existing members of '$($mapping.Target)' to check for duplicates: $($_.Exception.Message)"
            $existingTargetMembers = @()
        }

        foreach ($member in $sourceMembers) {
            $record = [PSCustomObject]@{
                SourceGroup = $mapping.Source
                TargetGroup = $mapping.Target
                Member      = $member.SamAccountName
                Status      = ''
                Detail      = ''
            }

            if ($existingTargetMembers -contains $member.DistinguishedName) {
                $record.Status = 'AlreadyMember'
                $skippedCount++
                $results.Add($record)
                continue
            }

            try {
                if ($PSCmdlet.ShouldProcess("$($member.SamAccountName) -> $($mapping.Target)", "Add to group")) {
                    Add-ADGroupMember -Identity $targetGroup -Members $member -ErrorAction Stop
                    $record.Status = 'Added'
                    $addedCount++
                }
                else {
                    $record.Status = 'WouldAdd'
                }
            }
            catch {
                $record.Status = 'Error'
                $record.Detail = $_.Exception.Message
                $errorCount++
                Write-Warning "Failed to add '$($member.SamAccountName)' to '$($mapping.Target)': $($_.Exception.Message)"
            }

            $results.Add($record)
        }
    }

    $results | Export-Csv -Path $logFile -NoTypeInformation

    Write-Host ""
    Write-Host "Done. Added: $addedCount | Already members (skipped): $skippedCount | Errors: $errorCount"
    Write-Host "Full detail log: $logFile"

    if ($errorCount -gt 0) {
        Write-Warning "$errorCount issue(s) encountered. Review the log for details."
    }
}
catch {
    Write-Error "AD group membership migration failed: $($_.Exception.Message)"
    exit 1
}

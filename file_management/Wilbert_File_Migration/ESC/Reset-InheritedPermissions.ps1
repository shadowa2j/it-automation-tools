[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$Path,

    [string]$LogDirectory = 'C:\Logs\PermissionsReset',

    # Skips the interactive confirmation prompt. Off by default since this is destructive
    # and irreversible without a prior permissions backup.
    [switch]$Force,

    # Skips the takeown pass entirely. Use this if ownership was already successfully taken
    # in a prior run and only the icacls reset needs to be redone, avoids re-walking the
    # entire tree unnecessarily.
    [switch]$SkipTakeOwnership
)

<#
.SYNOPSIS
    Recursively takes ownership of everything under a path, then resets NTFS permissions
    to inherit-only, wiping all explicit ACEs so the folder structure inherits cleanly from
    its parent.

.DESCRIPTION
    Two-step process:
      1. takeown /F /R /D Y - recursively takes ownership of every file and folder under
         the path, including ones the current account currently cannot access. Ownership
         uses SeTakeOwnershipPrivilege, which bypasses the existing DACL entirely, this is
         what lets it work even on files you're currently locked out of. /D Y auto-answers
         yes to any prompt that would otherwise appear on access-denied files.
      2. icacls /reset /T /C /Q - strips all explicit ACEs recursively and resets every
         file/folder to inherit-only from its parent. /C continues past individual errors
         instead of aborting the whole run, /Q suppresses success spam.

.NOTES
    REQUIRES AN ELEVATED SESSION. SeTakeOwnershipPrivilege is only present in an elevated
    process token, even for local admin accounts. The script checks for this and stops
    before making any changes if it's not elevated, rather than failing partway through.

    THIS IS DESTRUCTIVE AND NOT EASILY REVERSIBLE. Once explicit ACEs are stripped, the
    original permission structure is gone unless you exported it first. There is no backup
    step built into this script. If you want a rollback option, export existing ACLs first
    with something like:
        icacls "$Path" /save acl_backup.txt /T
    That backup can be restored later with icacls /restore, but only if the file/folder
    paths haven't changed in the meantime.

    This does NOT touch ownership or permissions on the $Path folder's PARENT. Only $Path
    and everything beneath it are affected. Whatever the parent's permissions are is exactly
    what will propagate down once this runs, so it's worth confirming the parent's effective
    permissions are actually correct before running this broadly.

    Supports -WhatIf. Running with -WhatIf will show what would happen without taking
    ownership or modifying any permissions.

    KNOWN LIMITATION: takeown and icacls are older Win32 console tools that do not reliably
    support paths beyond 260 characters (MAX_PATH), even on systems with Windows' long path
    policy enabled. A file with a long full path (deep folder nesting plus a long filename)
    can fail with an error like "The system cannot find the path specified" even though the
    file is perfectly accessible through Explorer or other long-path-aware tools. This script
    is built to continue past that (see the ErrorActionPreference handling below) rather than
    abort the whole run, but the specific file/folder will still end up skipped, not reset.
    Check the icacls log afterward for any such entries and handle them individually if found,
    for example by shortening the path or reaching the file via a shorter mapped path.

    ERROR HANDLING NOTE: takeown and icacls report per-file problems by writing to their own
    stderr, that's what lets /D Y and /C do their job of logging an issue and continuing. In
    Windows PowerShell 5.1, $ErrorActionPreference = 'Stop' causes ANY stderr line from a
    native command to be escalated into a script-terminating error, which would defeat /C
    entirely and abort the whole run at the first problem file. This script temporarily
    relaxes ErrorActionPreference around just those two calls so the native tools' own
    continue-past-errors behavior actually works as intended.

.EXAMPLE
    .\Reset-InheritedPermissions.ps1 -Path 'Y:\' -WhatIf

.EXAMPLE
    .\Reset-InheritedPermissions.ps1 -Path 'Y:\SomeSubfolder' -Force
#>

$ErrorActionPreference = 'Stop'

function Test-IsElevated {
    $identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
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

    Write-Warning "This will take ownership of EVERYTHING under '$pathClean' and strip ALL explicit permissions, resetting to inherit-only from the parent. This is not easily reversible."

    if (-not $Force -and -not $PSCmdlet.ShouldProcess($pathClean, "Take ownership and reset permissions to inherit-only")) {
        Write-Host "No changes made. Re-run with -Force to skip this prompt, or without -WhatIf to actually apply changes."
        return
    }

    if ($SkipTakeOwnership) {
        Write-Host "Skipping Step 1 (takeown) as requested via -SkipTakeOwnership. Assuming ownership was already taken in a prior run."
    }
    else {
        Write-Host "Step 1 of 2: Taking ownership recursively under '$pathClean'. Logging to $takeownLog"

        # Native tools write per-file problems to stderr as their normal way of reporting and
        # continuing (that's what /D Y and /C are for). But with $ErrorActionPreference = 'Stop'
        # set above, Windows PowerShell 5.1 converts ANY stderr line from a native command into
        # a script-terminating NativeCommandError, which would abort the entire run at the very
        # first problem file instead of letting takeown/icacls continue past it as intended.
        # Temporarily relaxing ErrorActionPreference just for these two calls avoids that, while
        # $LASTEXITCODE still gets checked afterward for real go/no-go signal.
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

    Write-Host "Step 2 of 2: Resetting permissions to inherit-only under '$pathClean'. Logging to $icaclsLog"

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
        Write-Warning "icacls reported a non-zero exit code ($icaclsExit). Some files or folders may not have been reset. Review log: $icaclsLog"
    } else {
        Write-Host "Permissions reset completed."
    }

    Write-Host "Done. Review both logs for any per-file errors that were skipped over by /C: $takeownLog / $icaclsLog"
}
catch {
    Write-Error "Permissions reset failed: $($_.Exception.Message)"
    exit 1
}

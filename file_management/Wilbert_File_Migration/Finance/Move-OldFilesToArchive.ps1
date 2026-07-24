[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$SourcePath,

    [Parameter(Mandatory)]
    [string]$ArchivePath,

    # Files with a LastWriteTime older than this many years get moved. Kept as a parameter
    # rather than hardcoded 2 in case the threshold needs to change later without editing code.
    # Ignored if -CutoffDate is also supplied, see below.
    [int]$YearsOld = 2,

    # Fixed calendar date cutoff. Files with a LastWriteTime older than this date get moved.
    # If supplied, this takes priority over -YearsOld, since a fixed date (e.g. "everything
    # before Jan 1, 2023") is a different requirement than a rolling age threshold and the
    # two should not be combined. -YearsOld is a moving target that gives a different actual
    # date every time the script is run; -CutoffDate is not, it always means the same date
    # regardless of when the script runs.
    [Nullable[datetime]]$CutoffDate = $null,

    [string]$LogDirectory = 'C:\Logs\ArchiveMove',

    # Skips the interactive confirmation prompt. Off by default since this moves data.
    [switch]$Force
)

<#
.SYNOPSIS
    Moves files older than a given age threshold (based on LastWriteTime) from a source
    share into an archive folder, preserving the original relative folder structure.

.DESCRIPTION
    Walks every file under -SourcePath recursively. For any file whose LastWriteTime is
    older than the cutoff, it moves that file into -ArchivePath at the same relative path it
    had under -SourcePath, creating destination subfolders as needed.

    The cutoff is either a fixed calendar date via -CutoffDate (e.g. -CutoffDate '2023-01-01'
    archives everything with a LastWriteTime before Jan 1, 2023, regardless of what today's
    date is), or a rolling age via -YearsOld (Today minus -YearsOld years). If -CutoffDate is
    supplied, -YearsOld is ignored.

    If -ArchivePath is nested inside -SourcePath, the script automatically excludes it from
    the scan so previously archived files don't get re-evaluated or moved again on subsequent
    runs.

    Collision handling: if a file already exists at the computed destination path (e.g. from
    a prior run, or a same-named file that was later recreated at the source), the move is
    skipped and logged rather than overwriting silently.

    Empty folders left behind at the source after their files are moved out ARE removed,
    working from the deepest folders up so a folder only gets removed once everything
    underneath it is confirmed empty too. The source root itself is never removed, only
    folders underneath it. Folders under the archive path (if nested inside the source) are
    never touched by this cleanup, they're the destination structure being built, not leftovers.

    Any folder the initial scan cannot read into (permission issue, etc.) is captured and
    logged as its own row with Status 'EnumerationError' rather than being silently dropped.

.NOTES
    Supports -WhatIf. Running with -WhatIf will show exactly which files would move and
    which empty folders would be removed, without changing anything.

    LONG PATH HANDLING: this share is known to contain many paths over the Windows MAX_PATH
    limit (260 characters), confirmed during the permissions reset phase of this migration.
    Windows PowerShell 5.1's filesystem cmdlets (Get-ChildItem, Move-Item, Test-Path, New-Item,
    Remove-Item) enforce this limit by default, the same underlying constraint that affected
    icacls and takeown earlier, unlike icacls, PowerShell's own cmdlets reliably support
    bypassing it via the \\?\ (local) or \\?\UNC\ (network) extended-length path prefix when
    used with -LiteralPath. This script converts -SourcePath and -ArchivePath to that prefixed
    form internally and uses the prefixed form for every actual filesystem operation, so long
    paths that would otherwise fail are handled transparently. The CSV log still shows the
    normal, readable path for each entry, the prefix is purely an internal implementation
    detail and never shown to you.

    Cross-volume moves (source and archive on different drives/shares) are not true renames
    at the filesystem level, PowerShell's Move-Item handles this as a copy-then-delete
    internally, so this can be slower than a same-volume move for large files, but is
    functionally safe either way.

    Each file move is wrapped in its own try/catch. A single failure (locked file, permission
    issue, or a path issue this long-path handling still couldn't resolve) is logged and
    skipped rather than stopping the entire run, since stopping partway through a large share
    would leave things in a hard-to-track partial state.

.EXAMPLE
    .\Move-OldFilesToArchive.ps1 -SourcePath 'Y:\' -ArchivePath 'Y:\_Archive' -WhatIf

.EXAMPLE
    .\Move-OldFilesToArchive.ps1 -SourcePath '\\server\share\esc' -ArchivePath '\\server2\Archive\ESC' -YearsOld 2 -Force

.EXAMPLE
    .\Move-OldFilesToArchive.ps1 -SourcePath '\\wps-inap-fs01w\dfs_shares\finance' -ArchivePath '\\wps-inap-fs01w\dfs_shares\finance\_Archive' -CutoffDate '2023-01-01' -Force
#>

$ErrorActionPreference = 'Stop'

function ConvertTo-LongPath {
    # Converts a normal path into its \\?\ (local) or \\?\UNC\ (network) extended-length form,
    # which Windows PowerShell 5.1's filesystem cmdlets use to bypass the 260 character
    # MAX_PATH limit when used with -LiteralPath. Leaves already-prefixed paths untouched.
    param([Parameter(Mandatory)][string]$Path)

    # Safety net: strip a stray PowerShell provider-qualifier prefix if one is present (e.g.
    # "Microsoft.PowerShell.Core\FileSystem::"), which can leak in if a path came from
    # Resolve-Path's .Path property instead of .ProviderPath for a UNC location. Without this,
    # the prefix would be mistaken for a local path and get the wrong \\?\ form applied.
    if ($Path -match '^[^:]+::') {
        $Path = $Path -replace '^[^:]+::', ''
    }

    if ($Path.StartsWith('\\?\')) {
        return $Path
    }
    elseif ($Path.StartsWith('\\')) {
        return '\\?\UNC\' + $Path.TrimStart('\')
    }
    else {
        return '\\?\' + $Path
    }
}

function Write-CsvRecord {
    # Writes a single record to the shared stream writer, with its own error handling so a
    # transient log-write failure (disk hiccup, etc.) can't propagate up and abort the entire
    # run, the file move it's recording already succeeded or failed independently of this.
    param([Parameter(Mandatory)]$Record)

    try {
        $csvLines = $Record | ConvertTo-Csv -NoTypeInformation
        if (-not $script:csvHeaderWritten) {
            $script:streamWriter.WriteLine($csvLines[0])
            $script:csvHeaderWritten = $true
        }
        $script:streamWriter.WriteLine($csvLines[1])
        $script:streamWriter.Flush()
    }
    catch {
        Write-Warning "Failed to write log entry for '$($Record.SourcePath)': $($_.Exception.Message). Processing continues, but this one entry may be missing from the log."
    }
}

try {
    if (-not (Test-Path -LiteralPath $SourcePath)) {
        throw "SourcePath does not exist or is not accessible: $SourcePath"
    }

    if (-not (Test-Path -LiteralPath $ArchivePath)) {
        Write-Verbose "ArchivePath does not exist, creating: $ArchivePath"
        New-Item -Path $ArchivePath -ItemType Directory -Force | Out-Null
    }

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        Write-Verbose "Log directory does not exist, creating: $LogDirectory"
        New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
    }

    $sourceFull  = (Resolve-Path -LiteralPath $SourcePath).ProviderPath.TrimEnd('\')
    $archiveFull = (Resolve-Path -LiteralPath $ArchivePath).ProviderPath.TrimEnd('\')

    if ($sourceFull.Equals($archiveFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "SourcePath and ArchivePath resolve to the same location ('$sourceFull'). This would cause every file to collide with itself and appear as 'Skipped' rather than actually erroring, so it's blocked here instead. Point -ArchivePath somewhere distinct."
    }

    # Long-path-prefixed versions used for every actual filesystem call. The plain (unprefixed)
    # $sourceFull / $archiveFull are kept for display and for the friendly paths written to the
    # CSV log.
    $sourceLong  = ConvertTo-LongPath $sourceFull
    $archiveLong = ConvertTo-LongPath $archiveFull

    if ($CutoffDate) {
        $cutoffDate = $CutoffDate.Value.Date
    }
    else {
        $cutoffDate = (Get-Date).AddYears(-$YearsOld)
    }

    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $logFile   = Join-Path $LogDirectory "ArchiveMove_$timestamp.csv"

    Write-Host "Source: $sourceFull"
    Write-Host "Archive: $archiveFull"
    Write-Host "Cutoff date (files older than this move): $($cutoffDate.ToString('yyyy-MM-dd')) $(if ($CutoffDate) { '(fixed -CutoffDate)' } else { "(-YearsOld $YearsOld, relative to today)" })"
    Write-Host "Log: $logFile"

    # If the archive lives inside the source tree, exclude it from the scan so we don't
    # re-process files we already archived on a previous run. This check is done on the plain
    # (unprefixed) roots since it's just a nested-or-not decision, independent of long-path
    # handling.
    $archiveIsNested = $archiveFull.Equals($sourceFull, [System.StringComparison]::OrdinalIgnoreCase) `
        -or $archiveFull.StartsWith($sourceFull + '\', [System.StringComparison]::OrdinalIgnoreCase)
    if ($archiveIsNested) {
        Write-Verbose "Archive path is nested inside source path. It will be excluded from the scan."
    }

    if (-not $Force -and -not $WhatIfPreference) {
        $confirmation = Read-Host "This will move files from '$sourceFull' older than $($cutoffDate.ToString('yyyy-MM-dd')) to '$archiveFull'. Type YES to continue"
        if ($confirmation -ne 'YES') {
            Write-Host "Cancelled. No changes made."
            return
        }
    }

    Write-Verbose "Enumerating and processing files under $sourceFull (streaming, not pre-loading the full list)..."

    $movedCount     = 0
    $skippedCount   = 0
    $errorCount     = 0
    $wouldMoveCount = 0
    $enumErrorCount = 0
    $removedFolderCount = 0
    $folderErrorCount = 0
    $processedCount = 0

    # Open the log file once up front and write incrementally as each file is handled, rather
    # than accumulating everything in memory and writing only at the end. On a tree this size,
    # writing only at the end means a crash or interruption partway through loses the entire
    # record of what was already moved on disk, even though the moves themselves already
    # happened. Streaming the write means the log is always current up to the last file
    # processed, no matter when the script stops.
    $csvHeaderWritten = $false
    $streamWriter = New-Object System.IO.StreamWriter($logFile, $false, [System.Text.Encoding]::UTF8)

    try {
        $gciErrors = $null
        Get-ChildItem -LiteralPath $sourceLong -Recurse -File -ErrorAction SilentlyContinue -ErrorVariable gciErrors |
            ForEach-Object {
                $file = $_
                $processedCount++

                if ($processedCount % 1000 -eq 0) {
                    Write-Host "...processed $processedCount files so far (moved: $movedCount, skipped: $skippedCount, errors: $errorCount)"
                }

                # $file.FullName is already in the long-path-prefixed form here, since it was
                # enumerated via $sourceLong. Compare against $archiveLong (also prefixed).
                if ($archiveIsNested -and $file.FullName.StartsWith($archiveLong + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                    return
                }

                if ($file.LastWriteTime -ge $cutoffDate) {
                    return
                }

                $relativePath        = $file.FullName.Substring($sourceLong.Length).TrimStart('\')
                $destinationPath     = Join-Path $archiveFull $relativePath
                $destinationPathLong = Join-Path $archiveLong $relativePath
                $destinationDirLong  = Split-Path -Path $destinationPathLong -Parent

                if ($file.FullName.StartsWith('\\?\UNC\')) {
                    $displayPath = '\\' + $file.FullName.Substring(8)
                }
                elseif ($file.FullName.StartsWith('\\?\')) {
                    $displayPath = $file.FullName.Substring(4)
                }
                else {
                    $displayPath = $file.FullName
                }

                $record = [PSCustomObject]@{
                    SourcePath      = $displayPath
                    DestinationPath = $destinationPath
                    LastWriteTime   = $file.LastWriteTime
                    Status          = ''
                    Detail          = ''
                }

                try {
                    if (Test-Path -LiteralPath $destinationPathLong) {
                        $record.Status = 'Skipped'
                        $record.Detail = 'Destination already exists, not overwritten'
                        $skippedCount++
                    }
                    else {
                        if (-not (Test-Path -LiteralPath $destinationDirLong)) {
                            New-Item -Path $destinationDirLong -ItemType Directory -Force | Out-Null
                        }

                        if ($PSCmdlet.ShouldProcess($record.SourcePath, "Move to $destinationPath")) {
                            Move-Item -LiteralPath $file.FullName -Destination $destinationPathLong -ErrorAction Stop
                            $record.Status = 'Moved'
                            $movedCount++
                        }
                        else {
                            $record.Status = 'WouldMove'
                            $record.Detail = 'Preview only (-WhatIf), no changes made'
                            $wouldMoveCount++
                        }
                    }
                }
                catch {
                    $record.Status = 'Error'
                    $record.Detail = $_.Exception.Message
                    $errorCount++
                    Write-Warning "Failed to move '$($record.SourcePath)': $($_.Exception.Message)"
                }

                # Write this single record to the log immediately via the safe helper, which
                # won't let a log-write failure abort the run.
                Write-CsvRecord -Record $record
            }

        foreach ($enumError in $gciErrors) {
            $errRecord = [PSCustomObject]@{
                SourcePath      = "$($enumError.TargetObject)"
                DestinationPath = ''
                LastWriteTime   = $null
                Status          = 'EnumerationError'
                Detail          = $enumError.Exception.Message
            }
            Write-CsvRecord -Record $errRecord
            $enumErrorCount++
        }
        $streamWriter.Flush()
        if ($enumErrorCount -gt 0) {
            Write-Warning "$enumErrorCount folder(s) could not be fully read during the scan. Files inside them were not evaluated. See log for details."
        }

        Write-Verbose "Scanning for empty folders to remove under $sourceFull..."
        $folderRemovalErrors = $null
        $candidateDirs = Get-ChildItem -LiteralPath $sourceLong -Recurse -Directory -Force -ErrorAction SilentlyContinue -ErrorVariable folderRemovalErrors |
            Where-Object {
                -not ($archiveIsNested -and (
                    $_.FullName.Equals($archiveLong, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $_.FullName.StartsWith($archiveLong + '\', [System.StringComparison]::OrdinalIgnoreCase)
                ))
            } |
            Sort-Object { ($_.FullName -split '\\').Count } -Descending

        foreach ($dir in $candidateDirs) {
            try {
                $itemsInside = Get-ChildItem -LiteralPath $dir.FullName -Force -ErrorAction Stop
                if (-not $itemsInside) {
                    if ($PSCmdlet.ShouldProcess($dir.FullName, "Remove empty folder")) {
                        Remove-Item -LiteralPath $dir.FullName -Force -ErrorAction Stop
                        $removedFolderCount++
                        Write-Verbose "Removed empty folder: $($dir.FullName)"
                    }
                }
            }
            catch {
                $errRecord = [PSCustomObject]@{
                    SourcePath      = $dir.FullName
                    DestinationPath = ''
                    LastWriteTime   = $null
                    Status          = 'FolderRemovalError'
                    Detail          = $_.Exception.Message
                }
                Write-CsvRecord -Record $errRecord
                $folderErrorCount++
                Write-Warning "Could not check or remove folder '$($dir.FullName)': $($_.Exception.Message)"
            }
        }

        foreach ($scanError in $folderRemovalErrors) {
            $errRecord = [PSCustomObject]@{
                SourcePath      = "$($scanError.TargetObject)"
                DestinationPath = ''
                LastWriteTime   = $null
                Status          = 'FolderScanError'
                Detail          = $scanError.Exception.Message
            }
            Write-CsvRecord -Record $errRecord
            $folderErrorCount++
        }
        $streamWriter.Flush()
        if ($folderRemovalErrors.Count -gt 0) {
            Write-Warning "$($folderRemovalErrors.Count) folder(s) could not be scanned during the empty-folder cleanup pass. See log for details."
        }

        if (-not $csvHeaderWritten) {
            Write-Host "No files matched the age cutoff and no errors occurred. Log contains no rows."
        }
    }
    finally {
        $streamWriter.Close()
    }

    Write-Host ""
    Write-Host "Done. Moved: $movedCount | Would move (WhatIf preview): $wouldMoveCount | Skipped (already existed): $skippedCount | File errors: $errorCount | Folder scan errors: $enumErrorCount | Empty folders removed: $removedFolderCount | Folder cleanup errors: $folderErrorCount"
    Write-Host "Full detail log: $logFile"

    if ($errorCount -gt 0 -or $enumErrorCount -gt 0 -or $folderErrorCount -gt 0) {
        Write-Warning "Some files or folders had errors. Review the log for details."
    }
}
catch {
    Write-Error "Archive move failed: $($_.Exception.Message)"
    exit 1
}

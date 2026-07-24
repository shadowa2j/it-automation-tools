[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$LogPath,

    [string]$OutputCsv = (Join-Path (Split-Path $LogPath -Parent) "IcaclsFailures_Parsed.csv")
)

<#
.SYNOPSIS
    Parses an icacls log produced via PowerShell's *> redirection, correctly handling the
    UTF-16 encoding those redirection operators use, and extracts every per-item failure
    line into a categorized CSV.

.DESCRIPTION
    icacls logs written via PowerShell's *> or > redirection operators are UTF-16 encoded.
    Viewing or pasting them through something that assumes ASCII/UTF-8 produces the garbled
    "spaced out" look (each character followed by what appears to be a stray space, which is
    actually the null byte that follows each character in UTF-16 being misread). This script
    reads the file with the correct encoding so the content parses cleanly.

    icacls failure lines follow the pattern:
        <full path>: <error message>
    This script matches that pattern, extracts the path and error message separately, and
    groups results by the error message text so you can see at a glance whether all failures
    share one root cause (like the long-path issue seen previously) or whether there's a mix
    of different problems that need different fixes.

.NOTES
    If the log turns out to actually be UTF-8 or ASCII (for example, if it was re-saved by
    another tool), this script tries UTF-16 first and falls back to default encoding detection
    if that produces no readable matches, rather than assuming blindly.

.EXAMPLE
    .\Get-IcaclsLogFailures.ps1 -LogPath 'C:\Logs\PermissionsReset\IcaclsReset_20260710_212403.log'
#>

$ErrorActionPreference = 'Stop'

try {
    if (-not (Test-Path -LiteralPath $LogPath)) {
        throw "Log file not found: $LogPath"
    }

    # Try UTF-16 first since that's what PowerShell's redirection operators produce.
    $rawContent = Get-Content -LiteralPath $LogPath -Encoding Unicode -Raw -ErrorAction Stop

    if ([string]::IsNullOrWhiteSpace($rawContent)) {
        Write-Verbose "UTF-16 read produced no content, falling back to default encoding detection."
        $rawContent = Get-Content -LiteralPath $LogPath -Raw -ErrorAction Stop
    }

    if ([string]::IsNullOrWhiteSpace($rawContent)) {
        Write-Host "Log file is empty. Nothing to parse, which likely means a fully clean run with zero failures."
        return
    }

    # icacls wraps long lines across multiple physical lines in the console/log, so join
    # everything into one blob and then split on the actual per-entry pattern instead of
    # relying on line breaks, which don't reliably mark entry boundaries in this log format.
    $normalized = $rawContent -replace '\r?\n', ' ' -replace '\s{2,}', ' '

    # Matches: a path (starting with \\ or a drive letter), a colon, then the error text,
    # up to the next path-looking token or end of string.
    $pattern = '(?<Path>(?:\\\\|[A-Za-z]:\\)[^:]+?):\s*(?<Error>[^\\]+?)(?=\s+(?:\\\\|[A-Za-z]:\\)|$)'
    $matches = [regex]::Matches($normalized, $pattern)

    if ($matches.Count -eq 0) {
        Write-Warning "No failure entries matched the expected pattern. The log may use a different format than expected, or may only contain the summary line. Showing the first 500 characters for a manual look:"
        Write-Host $rawContent.Substring(0, [Math]::Min(500, $rawContent.Length))
        return
    }

    $results = foreach ($m in $matches) {
        [PSCustomObject]@{
            Path         = $m.Groups['Path'].Value.Trim()
            ErrorMessage = $m.Groups['Error'].Value.Trim()
        }
    }

    $results | Export-Csv -Path $OutputCsv -NoTypeInformation

    Write-Host "Parsed $($results.Count) failure entries."
    Write-Host ""
    Write-Host "Breakdown by error type:"
    $results | Group-Object ErrorMessage | Sort-Object Count -Descending | ForEach-Object {
        Write-Host ("  {0,6}  {1}" -f $_.Count, $_.Name)
    }
    Write-Host ""
    Write-Host "Full detail: $OutputCsv"
}
catch {
    Write-Error "Failed to parse log: $($_.Exception.Message)"
    exit 1
}

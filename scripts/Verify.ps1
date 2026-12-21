# SPDX-License-Identifier: Apache-2.0
# Verify the extracted bundle without changing its contents.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RootDirectory = [IO.Path]::GetFullPath($PSScriptRoot)
$Prefix = $RootDirectory.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
$Seen = @{}
$Manifest = Get-Item -LiteralPath (Join-Path $RootDirectory 'SHA256SUMS')
if ($Manifest.PSIsContainer -or ($Manifest.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Expected a regular SHA256SUMS file'
}
$Rows = Get-Content -LiteralPath $Manifest.FullName -Encoding UTF8
foreach ($Row in $Rows) {
    if ($Row -cnotmatch '^([a-f0-9]{64})  ([^\\:]+)$') { throw 'Invalid SHA256SUMS row' }
    $Expected = $Matches[1]
    $Name = $Matches[2]
    if ([IO.Path]::IsPathRooted($Name) -or $Seen.ContainsKey($Name) -or $Name -eq 'SHA256SUMS' -or
        $Name -match '(^|/)\.\.?(/|$)|//|[. ](/|$)|/$') { throw "Unexpected file name $Name" }
    $Path = [IO.Path]::GetFullPath((Join-Path $RootDirectory $Name))
    if (-not $Path.StartsWith($Prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "File outside bundle $Name"
    }
    $Parent = [IO.Path]::GetDirectoryName($Path)
    while ($Parent -ne $RootDirectory) {
        $Folder = Get-Item -LiteralPath $Parent
        if (-not $Folder.PSIsContainer -or ($Folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Expected regular folder for $Name"
        }
        $Parent = [IO.Path]::GetDirectoryName($Parent)
    }
    $File = Get-Item -LiteralPath $Path
    if ($File.PSIsContainer -or ($File.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected regular file $Name"
    }
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Expected) {
        throw "SHA-256 mismatch $Name"
    }
    $Seen[$Name] = $true
    Write-Output "OK  $Name"
}
# Detect a truncated manifest even when its remaining rows are valid.
if ($Seen.ContainsKey('morecore-os-1_1_0-ac880-pro.zip')) {
    if ($Seen.Count -ne 21 -or
        -not $Seen.ContainsKey('src-morecore-os-1_1_0-ac880-pro.zip') -or
        -not $Seen.ContainsKey('hp26yz2-1.1.html') -or
        -not $Seen.ContainsKey('MoreCore-OS-1.1.ipynb') -or
        -not $Seen.ContainsKey('measurements.json')) {
        throw 'Incomplete or unexpected 1.1.0 file list'
    }
} elseif ($Seen.Count -ne 22 -or -not $Seen.ContainsKey('morecore-os-1_0_0-ac880-pro.zip')) {
    throw 'Incomplete or unknown MoreCore OS file list'
}
Write-Output "Verified $($Seen.Count) files"

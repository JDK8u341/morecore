# SPDX-License-Identifier: Apache-2.0
# Run with 64-bit PowerShell 7.4+ and the existing Windows D2XX driver.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^C307[A-Z0-9]{8}$')][string]$Serial,
    [ValidateRange(10,900)][int]$Seconds=300,
    [ValidateSet(1,2,3,5,6,10)][int]$MHz=10,
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or ![Environment]::Is64BitProcess -or $PSVersionTable.PSVersion -lt [version]'7.4') {
    throw 'Use 64-bit PowerShell 7.4 or newer on Windows.'
}
if (!(Test-Path -LiteralPath "$env:WINDIR\System32\ftd2xx.dll" -PathType Leaf)) {
    throw 'The installed FTDI D2XX driver is required.'
}
Add-Type -Path (Join-Path $PSScriptRoot 'McCable.cs')
$divisor = 30 / $MHz - 1
if ($CheckOnly) {
    [McCable]::CheckId($Serial, $divisor)
} else {
    [McCable]::Run($Serial, $divisor, $Seconds)
}

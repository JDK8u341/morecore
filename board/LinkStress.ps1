# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4
# Pair this with shortcheck.py --network. Authenticate to the PL on every transfer.
param(
    [Parameter(Mandatory)][string]$KnownHostsFile,
    [string]$IdentityFile,
    [string]$StopFile,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9-]*$')][string]$Name='morecore'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$options = @{KnownHostsFile=$KnownHostsFile; Repeat=1}
if ($IdentityFile) { $options.IdentityFile = $IdentityFile }
$active = [long]0
$longest = [long]0
$n = 0
$addresses = @()
$timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
Write-Output "LAN start=$timestamp name=$Name"
while ($active -lt 600000) {
    if ($StopFile -and (Test-Path -LiteralPath $StopFile)) {
        Write-Output "PAUSED stage=lan completed=$n"
        throw 'LAN test stopped between transfers'
    }
    $peer = if ($n % 2 -eq 0) { "$Name.local" } else { $Name }
    $v4 = @([System.Net.Dns]::GetHostAddresses($peer) |
        Where-Object AddressFamily -EQ InterNetwork |
        ForEach-Object IPAddressToString | Sort-Object -Unique)
    if ($v4.Count -ne 1) { throw "Expected one IPv4 address for $peer" }
    if ($n -eq 0) { $addresses = $v4 }
    if ($v4[0] -ne $addresses[0]) { throw "Address changed during the LAN test" }
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $row = & "$PSScriptRoot/LanBench.ps1" -Board $peer @options
    $timer.Stop()
    if ($row.MiB -ne 8 -or [double]$row.pl_to_pc_MiBs -le 0 -or [double]$row.pc_to_pl_MiBs -le 0) {
        throw 'Missing verified bidirectional transfer'
    }
    $elapsed = $timer.ElapsedMilliseconds
    $longest = [Math]::Max($longest, $elapsed)
    $active += $elapsed
    $n++
    Write-Output ("LAN round=$n name=$peer ip=$($v4[0]) elapsed_ms=$elapsed active_ms=$active " +
        "pl_to_pc=$($row.pl_to_pc_MiBs) pc_to_pl=$($row.pc_to_pl_MiBs)")
}
$end = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
Write-Output "LAN PASS rounds=$n active_ms=$active max_ms=$longest end=$end"

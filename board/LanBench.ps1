# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4
# Use a direct, known PL SSH host. Test bytes are synthetic, not SSH traffic.
param(
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$Board='morecore.local',
    [ValidateRange(1,32)][int]$Repeat=5,
    [string]$IdentityFile,
    [string]$KnownHostsFile
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if (-not [BitConverter]::IsLittleEndian) { throw 'Expected little-endian host' }
$ssh=(Get-Command ssh -CommandType Application | Select-Object -First 1).Source
$psi=[System.Diagnostics.ProcessStartInfo]::new($ssh)
$psi.UseShellExecute=$false
$psi.CreateNoWindow=$true
$psi.RedirectStandardOutput=$true
$psi.RedirectStandardError=$true
$flags=@('-4','-T','-n','-o','BatchMode=yes','-o','StrictHostKeyChecking=yes',
         '-o','ConnectTimeout=12','-o','ServerAliveInterval=12','-o','ServerAliveCountMax=2')
if ($IdentityFile) {
    $flags+=@('-o','IdentitiesOnly=yes','-i',(Resolve-Path -LiteralPath $IdentityFile).Path)
}
if ($KnownHostsFile) {
    $known=(Resolve-Path -LiteralPath $KnownHostsFile).Path.Replace('\','/')
    if ($known -match '[\r\n"%]') { throw 'Invalid known hosts file path' }
    $flags+=@('-o',('UserKnownHostsFile="'+$known+'"'))
}
foreach ($arg in $flags+@("root@$Board",'exec','mcio','lan','8')) {
    $psi.ArgumentList.Add($arg)
}
$payload=[byte[]]::new(8388608)
$size=[BitConverter]::GetBytes($payload.Length)
$reply=[byte[]]::new(4)
foreach ($trial in 1..$Repeat) {
    $job=[System.Diagnostics.Process]::Start($psi)
    try {
        $errors=$job.StandardError.ReadToEndAsync()
        $announce=$job.StandardOutput.ReadLineAsync()
        if (-not $announce.Wait(30000)) { throw 'Timed out waiting for guest' }
        $line=$announce.GetAwaiter().GetResult()
        if ($line -notmatch '^[0-9]{4,5}$') {
            if ($job.WaitForExit(1000)) { throw ('Guest unavailable. '+$errors.GetAwaiter().GetResult()) }
            throw 'Unexpected guest announcement'
        }
        $port=[int]$line
        if ($port -lt 1024 -or $port -gt 65535) { throw 'Unexpected guest port' }
        $socket=[Net.Sockets.TcpClient]::new([Net.Sockets.AddressFamily]::InterNetwork)
        try {
            $socket.NoDelay=$true
            $socket.SendTimeout=30000
            $socket.ReceiveTimeout=30000
            if (-not $socket.ConnectAsync($Board,$port).Wait(12000)) { throw 'Guest TCP timeout' }
            $net=$socket.GetStream()
            $net.Write($size,0,4)
            $net.ReadExactly($payload,0,$payload.Length)
            $net.Write($size,0,4)
            $hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($payload))
            if ($hash -ne '1594900a615c646c23109a9c5f350a2831d4d3420accfa6b2afbeed38bbea3fc') {
                throw 'Payload mismatch'
            }
            $net.Write($size,0,4)
            $net.ReadExactly($reply,0,4)
            if ([BitConverter]::ToInt32($reply,0) -ne $payload.Length) { throw 'Length mismatch' }
            $net.Write($payload,0,$payload.Length)
        } finally { $socket.Dispose() }
        if (-not $job.WaitForExit(30000)) { throw 'Guest verification timeout' }
        $out=$job.StandardOutput.ReadToEnd().Trim()
        if ($job.ExitCode -ne 0 -or $out -notmatch '^MC LAN TCP PASS 8 MiB PL-to-PC=([0-9.]+) PC-to-PL=([0-9.]+) MiB/s$') {
            throw ('Guest transfer failed. '+$errors.GetAwaiter().GetResult())
        }
        [pscustomobject]@{trial=$trial; MiB=8; pl_to_pc_MiBs=$Matches[1]; pc_to_pl_MiBs=$Matches[2]}
    } finally {
        if (-not $job.HasExited) { $job.Kill() }
        $job.Dispose()
    }
}

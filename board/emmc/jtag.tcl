# SPDX-License-Identifier: Apache-2.0
# Volatile AC850-CORE maintenance boot. Run only on a freshly powered
# JTAG target, empty SD socket, after checking JTAG.SHA256.
if {[llength $argv] ni {1 2} ||
    ([llength $argv] == 2 && [lindex $argv 1] ne "local-xvc")} {
    error "usage: xsdb jtag.tcl PROBE_DIRECTORY ?local-xvc?"
}
set folder [file normalize [lindex $argv 0]]
foreach item {fsbl.bin arm-start.bin zImage jtag.dtb ramdisk.gz JTAG.SHA256} {
    if {![file isfile $folder/$item]} {error "Missing $item"}
}
if {[file size $folder/fsbl.bin] != 98312 || [file size $folder/arm-start.bin] != 24 ||
    [file size $folder/zImage] != 5869440 || [file size $folder/jtag.dtb] > 65536 ||
    [file size $folder/ramdisk.gz] > 4194304} {error "Unexpected RAM images"}

connect -url tcp:127.0.0.1:3121
if {[lindex $argv 1] eq "local-xvc"} {
    catch {jtag servers -close xilinx-null:}
    jtag servers -open xilinx-xvc:127.0.0.1:10201
    after 2000
}
# Require an unambiguous CPU 0. A live SD/other boot must never be reset.
targets -set -filter {name =~ "*Cortex-A9*#0"}
if {([lindex [mrd -value 0xf8000530] 0] & 0x0fffffff) != 0x03727093} {
    error "Expected XC7Z020. No change made."
}
set straps [lindex [mrd -value 0xf800025c] 0]
if {($straps & 15) != 0} {error "BOOT_MODE is not JTAG. No change made."}
proc readpc {} {
    set raw [rrd pc]
    if {![regexp -nocase {pc[[:space:]]*:[[:space:]]*(?:0x)?([0-9a-f]+)} $raw all addr]} {
        error "Unexpected program counter format: $raw"
    }
    scan $addr %x pc
    return $pc
}
if {[catch {stop} msg] && ![string match -nocase "*already stopped*" $msg]} {
    error $msg
}
set startpc [readpc]
# BootROM or OCM only. Do not replace an existing DDR application.
if {$startpc > 0x3ffff && $startpc < 0xfffc0000} {
    error [format "CPU is outside the boot area, stopped at 0x%08x" $startpc]
}
dow -data $folder/fsbl.bin 0x00000000
con -addr 0x00000000
after 2600
stop
set pc [readpc]
if {$pc != 0xe5cc && $pc != 0xe5d0} {
    error [format "Expected the verified FSBL JTAG handoff. PC is 0x%08x" $pc]
}
puts "AC850-CORE FSBL handoff confirmed"
foreach {name addr} {arm-start.bin 0x03000000 zImage 0x04000000 jtag.dtb 0x09000000 ramdisk.gz 0x09800000} {
    dow -data $folder/$name $addr
}
foreach {addr expected} {0x03000000 0xf10c00c0 0x04000024 0x016f2818 0x09000000 0xedfe0dd0} {
    if {[lindex [mrd -value $addr] 0] != $expected} {error "DDR check failed at $addr"}
}
# This path skips U-Boot's arch_cpu_init. The FSBL left 192 KiB of OCM
# at zero, followed by a hole up to 1 MiB. Map contiguous DDR before
# decompressing the kernel at 0x8000. All changes are reset by power-off.
if {[lindex [mrd -value 0xf8f00040] 0] != 0x100000 ||
    [lindex [mrd -value 0xf8000910] 0] != 0x18 ||
    [lindex [mrd -value 0xf800000c] 0] != 1} {error "Unexpected OCM/SCU layout"}
mwr 0xf8000008 0xdf0d
set failed [catch {
    mwr 0xf8f00040 0
    mwr 0xf8000910 0x1f
} message]
mwr 0xf8000004 0x767b
if {$failed} {error $message}
foreach {addr expected} {0xf8f00040 0 0xf8000910 0x1f 0xf800000c 1} {
    if {[lindex [mrd -value $addr] 0] != $expected} {error "DDR remap failed at $addr"}
}
mrd -value 0x30000
puts "Running the read-only RAM probe. Check the PS UART."
con -addr 0x03000000
disconnect

set root [file normalize [file join [file dirname [info script]] ..]]
set platform [expr {[lindex $argv 0] in {platform platform-irq}}]
set irq [expr {[lindex $argv 0] eq "platform-irq"}]
set ipdir vivado_n
set mig $root/board/mig_b.prj
if {$platform} {
    source $root/board/profile.tcl
    set ipdir $hp_ipdir
    if {$irq} {set ipdir "vivado_irq_$board_id"}
    set mig $root/$bsp(MIG)
}
if {![file isfile $mig]} {
    error "Missing DDR profile $mig. For AC880 run scripts/import_mig.py first."
}
file mkdir $root/build/$ipdir
cd $root/build/$ipdir
create_project mc ./mc -part xc7z020clg484-2 -force
set_property target_language Verilog [current_project]
set_param general.maxThreads 4
create_ip -name mig_7series -vendor xilinx.com -library ip -module_name mig_7series_0
# Keep pin assignments, DDR timings and geometry intact. Only change
# the user port. One cache line needs at most four BL8 commands.
set fp [open $mig r]
# Preserve the UTF-8 byte order mark on non-UTF-8 Windows systems.
fconfigure $fp -translation binary
set xml [read $fp]
close $fp
if {[regsub {<PortInterface>AXI</PortInterface>\s*<AXIParameters>.*?</AXIParameters>} $xml {<PortInterface>NATIVE</PortInterface>} xml]!=1} {
    error "Missing AXI port description in AC880 profile"
}
if {[regsub {<BankMachineCnt>8</BankMachineCnt>} $xml {<BankMachineCnt>4</BankMachineCnt>} xml]!=1} {
    error "Unexpected MIG bank machine count"
}
set fp [open native.prj w]
fconfigure $fp -translation binary
puts -nonewline $fp $xml
close $fp
set_property CONFIG.XML_INPUT_FILE [file normalize native.prj] [get_ips mig_7series_0]
create_ip -name processing_system7 -vendor xilinx.com -library ip -module_name rv_ps
set_property -dict [list CONFIG.PCW_USE_M_AXI_GP0 1 CONFIG.PCW_USE_M_AXI_GP1 0 CONFIG.PCW_EN_CLK0_PORT 0 CONFIG.PCW_EN_RST0_PORT 0] [get_ips rv_ps]
if {$platform} {
    set_property -dict [list CONFIG.PCW_USE_S_AXI_HP0 1 CONFIG.PCW_S_AXI_HP0_DATA_WIDTH 64 CONFIG.PCW_S_AXI_HP0_FREQMHZ 100] [get_ips rv_ps]
    if {$irq} {
        set_property -dict [list CONFIG.PCW_USE_FABRIC_INTERRUPT 1 CONFIG.PCW_IRQ_F2P_INTR 1 CONFIG.PCW_IRQ_F2P_MODE DIRECT] [get_ips rv_ps]
    }
}
generate_target all [get_ips]
export_ip_user_files -of_objects [get_ips] -sync -force
foreach i [get_ips] {create_ip_run $i}
set rs [get_runs -filter {IS_SYNTHESIS && NAME != "synth_1"}]
launch_runs $rs -jobs 1
foreach r $rs {
    wait_on_run $r
    if {[get_property PROGRESS $r] ne "100%"} { error "IP synthesis failed for $r" }
}
if {$platform} {
    file copy -force $mig $root/build/$ipdir/mig.input
    file copy -force $board_file $root/build/$ipdir/board.conf
}
puts IP_READY

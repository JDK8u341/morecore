set root [file normalize [file join [file dirname [info script]] ..]]
if {![file isfile $root/board/mig_b.prj]} {
    error "Missing AC880 profile. Run python3 scripts/import_mig.py with the board DDR test directory."
}
file mkdir $root/build/vivado_n
cd $root/build/vivado_n
create_project mc ./mc -part xc7z020clg484-2 -force
set_property target_language Verilog [current_project]
set_param general.maxThreads 4
create_ip -name clk_wiz -vendor xilinx.com -library ip -module_name clk_wiz_0
set_property -dict [list CONFIG.PRIM_IN_FREQ 50.000 CONFIG.CLKOUT1_REQUESTED_OUT_FREQ 200.000 CONFIG.RESET_TYPE ACTIVE_LOW CONFIG.RESET_PORT resetn CONFIG.PRIM_SOURCE Single_ended_clock_capable_pin CONFIG.CLKOUT2_USED true CONFIG.CLKOUT2_REQUESTED_OUT_FREQ 166.667] [get_ips clk_wiz_0]
create_ip -name mig_7series -vendor xilinx.com -library ip -module_name mig_7series_0
# Keep pin assignments, DDR timings and geometry intact. Only change
# the user port. One cache line needs at most four BL8 commands.
set fp [open $root/board/mig_b.prj r]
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
generate_target all [get_ips]
export_ip_user_files -of_objects [get_ips] -sync -force
foreach i [get_ips] {create_ip_run $i}
set rs [get_runs -filter {IS_SYNTHESIS && NAME != "synth_1"}]
launch_runs $rs -jobs 1
foreach r $rs {
    wait_on_run $r
    if {[get_property PROGRESS $r] ne "100%"} { error "IP synthesis failed for $r" }
}
puts IP_READY

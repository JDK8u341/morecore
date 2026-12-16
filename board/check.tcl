set root [file normalize [file join [file dirname [info script]] ..]]
set top [lindex $argv 0]
set_param general.maxThreads 4
read_verilog -sv [glob $root/rtl/*.sv]
synth_design -top $top -part xc7z020clg484-2 -mode out_of_context -include_dirs $root/rtl -flatten_hierarchy rebuilt
create_clock -name mc -period 6 [get_ports clk]
report_utilization -hierarchical -file $root/reports/${top}_synth.rpt
report_timing_summary -file $root/reports/${top}_synth_time.rpt -max_paths 25 -nworst 2
opt_design
place_design
route_design
report_utilization -hierarchical -file $root/reports/${top}_route.rpt
report_timing_summary -file $root/reports/${top}_route_time.rpt -max_paths 10

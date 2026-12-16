# Vivado batch implementation. Run ip.tcl once to produce the reusable IP.
set root [file normalize [file join [file dirname [info script]] ..]]
set n 28
if {[llength $argv]>0} {set n [lindex $argv 0]}
if {$n<1 || $n>32} {error "bad hart count"}
set name mc$n
if {[llength $argv]>1} {set name [lindex $argv 1]}
if {![regexp {^[a-zA-Z0-9_]+$} $name]} {error "bad run name"}
set out $root/build/$name
set reports $root/reports/$name
file mkdir $out $reports $root/images
cd $out
# Preserve the exact inputs even when the next revision is under development.
foreach subdir {rtl board} {
    file mkdir $out/source/$subdir
    foreach f [glob $root/$subdir/*] {
        if {[file isfile $f]} {file copy -force $f $out/source/$subdir/}
    }
}
set design $out/source
set_param general.maxThreads 6
create_project -in_memory -part xc7z020clg484-2
set_property XPM_LIBRARIES {XPM_CDC XPM_FIFO XPM_MEMORY} [current_project]
foreach ip {rv_ps mig_7series_0} {
    read_ip $root/build/vivado_n/mc/mc.srcs/sources_1/ip/$ip/$ip.xci
}
read_verilog -sv [glob $design/rtl/*.sv]
read_verilog -sv [glob $design/board/*.sv]
read_xdc $design/board/ac880.xdc
synth_design -shreg_min_size 7 -directive AreaOptimized_high -top mc_top -generic N=$n -part xc7z020clg484-2 -include_dirs $design/rtl -flatten_hierarchy rebuilt
write_checkpoint -force synth.dcp
report_utilization -hierarchical -file $reports/synth.rpt
report_clocks -file $reports/clocks.rpt
report_timing_summary -max_paths 12 -file $reports/synth_timing.rpt
source $design/board/timing.tcl
pathlist $reports/synth_paths.txt
core_histogram $reports/core_cells.txt
opt_design -directive ExploreArea
set place_method ExtraNetDelay_high
if {[llength $argv]>2} {set place_method [lindex $argv 2]}
place_design -directive $place_method
phys_opt_design -directive AggressiveExplore
write_checkpoint -force placed.dcp
report_timing_summary -max_paths 8 -file $reports/place_timing.rpt
pathlist $reports/place_paths.txt
route_design -directive AggressiveExplore
write_checkpoint -force routed.dcp
pathlist $reports/route_paths.txt
lassign [slacks] wns whs
if {$wns<0 || $whs<0} {
    phys_opt_design -directive AggressiveExplore
}
source $design/board/rates.tcl
select_rate $reports
write_checkpoint -force final.dcp
core_histogram $reports/core_routed_cells.txt
reports_and_bit $root $name

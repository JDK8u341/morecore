# Restart from a named build checkpoint with the same physical clocks.
# vivado -mode batch -source board/resume.tcl -tclargs start placed reroute
set root [file normalize [file join [file dirname [info script]] ..]]
source $root/board/timing.tcl
source $root/board/rates.tcl
lassign $argv src step name
foreach arg [list $src $step $name] {
    if {![regexp {^[a-zA-Z0-9_]+$} $arg]} {error "invalid argument"}
}
set out $root/build/$name
set reports $root/reports/$name
file mkdir $out $reports $root/images
cd $out
set_param general.maxThreads 4
open_checkpoint $root/build/$src/$step.dcp
read_pll
if {$step eq "synth"} {
    opt_design
    place_design
    write_checkpoint -force placed.dcp
    pathlist $reports/place_paths.txt
}
if {$step in {synth placed}} {
    route_design
    write_checkpoint -force routed.dcp
    pathlist $reports/route_paths.txt
}
lassign [slacks] wns whs
if {$wns<0 || $whs<0} {phys_opt_design -directive Explore}
select_rate $reports
write_checkpoint -force final.dcp
reports_and_bit $root $name

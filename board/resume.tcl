# vivado -mode batch -source board/resume.tcl -tclargs first synth debug14 10
# Set a different physical MMCM divisor for diagnostic bitstreams only.
set root [file normalize [file join [file dirname [info script]] ..]]
source $root/board/timing.tcl
lassign $argv src step name div
foreach arg [list $src $step $name] {
    if {![regexp {^[a-zA-Z0-9_]+$} $arg]} {error "invalid argument"}
}
set out $root/build/$name
set reports $root/reports/$name
file mkdir $out $reports $root/images
cd $out
set_param general.maxThreads 4
open_checkpoint $root/build/$src/$step.dcp
if {$div ne ""} {clock_divider $div}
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
write_checkpoint -force final.dcp
reports_and_bit $root $name

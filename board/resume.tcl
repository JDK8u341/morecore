# Restart from a named build checkpoint with the same physical clocks.
# vivado -mode batch -source board/resume.tcl -tclargs start placed reroute
set root [file normalize [file join [file dirname [info script]] ..]]
source $root/board/timing.tcl
source $root/board/rates.tcl
lassign $argv src step name mode
if {$step ni {synth placed routed final} || $mode ni {{} platform platform-170} || [llength $argv] > 4} {
    error "Usage: resume.tcl -tclargs SOURCE synth|placed|routed|final NAME ?platform|platform-170?"
}
set tuned [expr {$mode ne ""}]
set fast [expr {$mode eq "platform-170"}]
if {$fast && $step ne "synth"} {error "platform-170 starts at synthesis"}
foreach arg [list $src $step $name] {
    if {![regexp {^[a-zA-Z0-9_]+$} $arg]} {error "invalid argument"}
}
set out $root/build/$name
set reports $root/reports/$name
if {$src eq $name || [file exists $out] || [file exists $reports]} {
    error "Use a new run name for the resumed implementation"
}
file mkdir $out $reports $root/images
if {[file isdirectory $root/build/$src/source]} {
    file copy $root/build/$src/source $out/source
}
if {[file isfile $root/reports/$src/board.conf]} {
    file copy $root/reports/$src/board.conf $reports/board.conf
}
if {[file isfile $root/reports/$src/fabric_irq.txt]} {
    file copy $root/reports/$src/fabric_irq.txt $reports/fabric_irq.txt
}
if {[file isfile $root/reports/$src/isa.txt]} {
    file copy $root/reports/$src/isa.txt $reports/isa.txt
}
set meta [open $reports/resume.txt w]
puts $meta [string trim "$src $step $mode"]
close $meta
cd $out
set_param general.maxThreads [expr {$tuned ? 6 : 4}]
open_checkpoint $root/build/$src/$step.dcp
read_pll
if {[lrange [read_pll] 0 2] ne {20 1 6}} {configure_pll 20 1 6}
if {$fast} {configure_pll 17 1 5}
if {$step eq "synth"} {
    if {$tuned} {
        opt_design -directive ExploreArea
        place_design -directive ExtraNetDelay_high
        phys_opt_design -directive AggressiveExplore
    } else {
        opt_design
        place_design
    }
    write_checkpoint -force placed.dcp
    report_timing_summary -max_paths 8 -file $reports/place_timing.rpt
    pathlist $reports/place_paths.txt
}
if {$step in {synth placed}} {
    if {$tuned} {route_design -directive AggressiveExplore} else {route_design}
    write_checkpoint -force routed.dcp
    pathlist $reports/route_paths.txt
}
lassign [slacks] wns whs
if {$wns<0 || $whs<0} {
    if {$tuned} {phys_opt_design -directive AggressiveExplore} else {phys_opt_design -directive Explore}
}
if {$fast} {configure_pll 20 1 6}
select_rate $reports
write_checkpoint -force final.dcp
reports_and_bit $root $name

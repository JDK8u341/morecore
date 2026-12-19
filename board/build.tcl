# Vivado batch implementation. Run ip.tcl once to produce the reusable IP.
set root [file normalize [file join [file dirname [info script]] ..]]
set n 26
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
set ipdir vivado_n
set xdc $design/board/ac880.xdc
set fast [expr {[lindex $argv 4] eq "170"}]
if {[lindex $argv 3] in {platform platform-irq}} {
    source $root/board/profile.tcl
    set ipdir $hp_ipdir
    set irq [expr {[lindex $argv 3] eq "platform-irq"}]
    if {$irq} {set ipdir "vivado_irq_$board_id"}
    if {[mc_read_input $board_file] ne [mc_read_input $root/build/$ipdir/board.conf] ||
        [mc_read_input $root/$bsp(MIG)] ne [mc_read_input $root/build/$ipdir/mig.input]} {
        error "Board inputs changed. Regenerate IP before implementation."
    }
    file copy -force $board_file $reports/board.conf
    file copy -force $root/$bsp(XDC) $design/constraints.xdc
    set xdc $design/constraints.xdc
    set defs [list MC_HP0]
    # Opt in per carrier. Never infer two safe pins from the SoC part.
    set i2c $root/profiles/$board_id.i2c.xdc
    if {[file isfile $i2c]} {
        file copy -force $i2c $design/i2c.xdc
        lappend defs MC_PL_I2C
    }
    if {[lindex $argv 5] eq "standard"} {
        lappend defs MC_STANDARD
        set fd [open $reports/isa.txt w]
        puts $fd "rv32imafd_zicsr_zifencei"
        close $fd
    } elseif {[lindex $argv 5] ne ""} {
        error "Unknown CPU profile"
    }
    if {$irq} {
        lappend defs MC_FABRIC_IRQ
        set fd [open $reports/fabric_irq.txt w]
        puts $fd "IRQ_F2P 0"
        close $fd
    }
    if {$bsp(GP0_BASE) != 0x40000000} {
        lappend defs [format "MC_GP0_BASE=%d" $bsp(GP0_BASE)]
    }
    set_property verilog_define $defs [current_fileset]
}
foreach ip {rv_ps mig_7series_0} {
    read_ip $root/build/$ipdir/mc/mc.srcs/sources_1/ip/$ip/$ip.xci
}
read_verilog -sv [glob $design/rtl/*.sv]
read_verilog -sv [glob $design/board/*.sv]
read_xdc $xdc
if {[info exists defs] && "MC_PL_I2C" in $defs} {read_xdc $design/i2c.xdc}
synth_design -shreg_min_size 7 -directive AreaOptimized_high -top mc_top -generic N=$n -part xc7z020clg484-2 -include_dirs $design/rtl -flatten_hierarchy rebuilt
write_checkpoint -force synth.dcp
report_utilization -hierarchical -file $reports/synth.rpt
report_clocks -file $reports/clocks.rpt
report_timing_summary -max_paths 12 -file $reports/synth_timing.rpt
source $design/board/timing.tcl
source $design/board/rates.tcl
# Optional implementation target. The final sweep always starts from
# the same physical 166.67 MHz PLL and reports its chosen hardware rate.
if {$fast} {configure_pll 17 1 5}
pathlist $reports/synth_paths.txt
core_histogram $reports/core_cells.txt
opt_design -directive ExploreArea
# A timing-clean implementation of the same board can seed a new
# placement. Vivado controls reuse. All final checks still run.
set reference [lindex $argv 6]
if {$reference ne ""} {
    if {![regexp {^[a-zA-Z0-9_]+$} $reference] || $reference eq $name ||
        ![info exists board_file] || ![file isfile $root/images/$reference.bit] ||
        [mc_read_input $root/reports/$reference/board.conf] ne [mc_read_input $board_file] ||
        [file exists $root/reports/$reference/fabric_irq.txt] != $irq} {
        error "Expected a different qualified reference on the same board and IRQ profile"
    }
    if {[catch {read_checkpoint -incremental $root/build/$reference/final.dcp} reason options]} {
        # Some editions support this part but lack incremental placement.
        # Only license denial permits a full run. Preserve all other errors.
        if {[string first {Vivado 12-29181} $reason]<0} {
            return -options $options $reason
        }
        puts "Incremental placement unavailable. Running a full placement and route."
        set reference ""
    } else {
        set fd [open $reports/reference.txt w]
        puts $fd $reference
        close $fd
    }
}
set place_method ExtraNetDelay_high
if {[llength $argv]>2} {set place_method [lindex $argv 2]}
place_design -directive $place_method
phys_opt_design -directive AggressiveExplore
write_checkpoint -force placed.dcp
report_timing_summary -max_paths 8 -file $reports/place_timing.rpt
pathlist $reports/place_paths.txt
route_design -directive AggressiveExplore
if {$reference ne ""} {
    report_incremental_reuse -file $reports/reuse.rpt
}
write_checkpoint -force routed.dcp
pathlist $reports/route_paths.txt
lassign [slacks] wns whs
if {$wns<0 || $whs<0} {
    phys_opt_design -directive AggressiveExplore
}
if {$fast} {configure_pll 20 1 6}
select_rate $reports
write_checkpoint -force final.dcp
core_histogram $reports/core_routed_cells.txt
reports_and_bit $root $name

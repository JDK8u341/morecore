# Shared reporting and bitstream release checks, 7-series MMCM.
proc core_histogram {fname} {
    # Profile the actual synthesized primitives for a representative hart.
    # This is a tuning aid. Only report_utilization is used for final totals.
    set hart [lindex [get_cells -quiet -hierarchical -filter {REF_NAME == mc_core}] 0]
    if {$hart eq ""} {return}
    set prefix "[get_property NAME $hart]/"
    set cells [get_cells -quiet -hierarchical -filter {REF_NAME =~ LUT* || REF_NAME =~ RAM* || REF_NAME =~ MUXF*}]
    set counts {}
    foreach name [get_property NAME $cells] ref [get_property REF_NAME $cells] {
        if {[string first $prefix $name] != 0} {continue}
        set leaf [string range $name [string length $prefix] end]
        regsub {\[.*$|_i_[0-9].*$|_INST.*$|_reg.*$} $leaf "" leaf
        if {[string match "LUT*" $ref]} {set ref LUT}
        dict incr counts "$ref $leaf"
    }
    set f [open $fname w]
    puts $f "# $prefix"
    dict for {key n} $counts {puts $f "$n $key"}
    close $f
}
proc pathlist {fname} {
    set f [open $fname w]
    foreach path [get_timing_paths -quiet -max_paths 6000 -nworst 1 -slack_lesser_than 0.25] {
        puts $f "[get_property SLACK $path] [get_property STARTPOINT_PIN $path] [get_property ENDPOINT_PIN $path]"
    }
    close $f
}
proc slacks {} {
    set wns [get_property SLACK [get_timing_paths -delay_type max -max_paths 1]]
    set whs [get_property SLACK [get_timing_paths -delay_type min -max_paths 1]]
    if {![string is double -strict $wns] || ![string is double -strict $whs]} {
        error "missing setup or hold measurement"
    }
    puts "MEASURED WNS=$wns WHS=$whs"
    return [list $wns $whs]
}
proc clock_divider {div} {
    if {![string is integer -strict $div] || $div<6 || $div>20} {error "bad divisor"}
    set mm [get_cells clocks/inst/mmcm_adv_inst]
    set_property CLKOUT1_DIVIDE $div $mm
    update_timing
    set p [get_property PERIOD [get_clocks -of_objects [get_pins clocks/inst/mmcm_adv_inst/CLKOUT1]]]
    set r [get_property PERIOD [get_clocks -of_objects [get_pins clocks/inst/mmcm_adv_inst/CLKOUT0]]]
    puts "Actual MMCM CLKOUT1_DIVIDE=[get_property CLKOUT1_DIVIDE $mm] CPU_PERIOD=$p MIG_REFERENCE_PERIOD=$r"
    if {abs($p-$div)>0.001 || abs($r-5)>0.001} {error "generated clock mismatch"}
}
proc reports_and_bit {root name} {
    set reports $root/reports/$name
    file mkdir $reports
    report_timing_summary -max_paths 12 -report_unconstrained -file $reports/timing.rpt
    pathlist $reports/paths.txt
    report_clocks -file $reports/clocks.rpt
    report_utilization -hierarchical -file $reports/hierarchy.rpt
    report_utilization -file $reports/utilization.rpt
    report_route_status -file $reports/route.rpt
    report_drc -file $reports/drc.rpt
    report_cdc -details -file $reports/cdc.rpt
    report_bus_skew -file $reports/skew.rpt
    report_clock_interaction -file $reports/clock_interaction.rpt
    check_timing -verbose -file $reports/constraints.rpt
    lassign [slacks] wns whs
    if {$wns<0 || $whs<0} {error "timing violations, withholding release bitstream"}
    write_bitstream -force $root/images/$name.bit
}

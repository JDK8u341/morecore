# SPDX-License-Identifier: Apache-2.0
# The primary clock is constrained only in ac880.xdc. The following
# changes the integer PLL settings in the actual routed circuit, then
# reads the generated periods from the timing engine. The DDR reference
# is an independent MMCM with an integer divide by five.
proc source_cell {type} {
    set cells [get_cells -hierarchical -filter "REF_NAME =~ ${type}* && NAME =~ clocks/*"]
    if {[llength $cells] != 1} {error "Expected one ${type} in the clocks module"}
    return [lindex $cells 0]
}
proc output_period {cell} {
    set src [get_pins $cell/CLKOUT0]
    set c [get_clocks -of_objects $src]
    if {[llength $c] != 1} {error "Missing or ambiguous generated clock at $src"}
    return [get_property PERIOD $c]
}
proc read_pll {} {
    set pll [source_cell PLLE2]
    set mm [source_cell MMCME2]
    set m [get_property CLKFBOUT_MULT $pll]
    set d [get_property DIVCLK_DIVIDE $pll]
    set o [get_property CLKOUT0_DIVIDE $pll]
    set p [output_period $pll]
    set r [output_period $mm]
    if {abs($p-20.0*$d*$o/$m)>0.001 || abs($r-5.0)>0.001} {error "Wrong generated clock"}
    set hz [expr {round(50000000.0*$m/($d*$o))}]
    puts "CLOCKS ${m}/${d}/${o} CORE_HZ=$hz PERIOD_NS=$p MIG_NS=$r"
    return [list $m $d $o $hz $p $r $pll/CLKOUT0 $mm/CLKOUT0]
}
proc configure_pll {m d o} {
    foreach x [list $m $d $o] {
        if {![string is integer -strict $x] || $x < 1} {error "Invalid PLL value"}
    }
    set vco [expr {50.0*$m/$d}]
    if {$m<2 || $m>64 || $d>2 || $o>128 || $vco<800 || $vco>1866 || $vco/$o<=160} {
        error "PLL ratio outside the operating range"
    }
    set cell [source_cell PLLE2]
    set_property -dict [list CLKFBOUT_MULT $m DIVCLK_DIVIDE $d CLKOUT0_DIVIDE $o] $cell
    update_timing
    set actual [read_pll]
    if {[lrange $actual 0 2] ne [list $m $d $o]} {error "PLL did not accept request"}
    return $actual
}
proc select_rate {report_dir} {
    # Test actual PLL configurations. Do not add clock exceptions or
    # assign an estimated frequency to the implementation.
    set f [open $report_dir/pll_sweep.txt w]
    set initial [read_pll]
    lassign [slacks] w h
    puts $f "[join $initial] $w $h"
    set ok [expr {$w>=0 && $h>=0}]
    if {$ok} {
        set winner $initial
        set ratios {{47 2 7} {37 1 11} {27 1 8} {61 2 9} {17 1 5} {41 2 6}
                    {24 1 7} {55 2 8} {31 1 9} {21 1 6} {32 1 9} {57 2 8} {25 1 7} {43 2 6} {18 1 5}}
    } else {
        set ratios {{53 2 8} {33 1 10} {23 1 7} {59 2 9} {36 1 11} {26 1 8} {29 1 9} {45 2 7}}
    }
    foreach ratio $ratios {
        set trial [configure_pll {*}$ratio]
        lassign [slacks] w h
        puts $f "[join $trial] $w $h"
        flush $f
        if {$w>=0 && $h>=0} {
            set winner $trial
            if {!$ok} break
        } elseif {$ok && $w < -0.025} {
            break
        }
    }
    close $f
    if {![info exists winner]} {
        puts "No PLL setting passed setup and hold above 160 MHz"
        set winner $initial
    }
    if {[read_pll] ne $winner} {configure_pll {*}[lrange $winner 0 2]}
}

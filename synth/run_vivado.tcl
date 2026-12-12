# =============================================================================
# Vivado non-project flow: out-of-context synthesis + implementation
# Target board: Digilent Nexys A7 (default part xc7a100tcsg324-1; the 50T is
# xc7a50ticsg324-1L).
#
# Usage (from the repository root):
#   vivado -mode batch -source synth/run_vivado.tcl
#   vivado -mode batch -source synth/run_vivado.tcl -tclargs <part> <top> [<top> ...]
#
# Every top uses identical settings. Reports go to results/<subdir>/<top>_*.rpt
# and one row per top is written to results/fpga_summary.csv.
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set repo_dir   [file dirname $script_dir]
set out_dir    [file join $repo_dir results]
set build_dir  [file join $repo_dir build vivado]

set part "xc7a100tcsg324-1"
set tops {winograd_top direct_conv_top winograd_stream_top}
set max_channels 4
if {[llength $argv] >= 1} { set part [lindex $argv 0] }
if {[llength $argv] >= 2} { set tops [lrange $argv 1 end] }

foreach d {utilization timing power} { file mkdir [file join $out_dir $d] }
file mkdir $build_dir

set sources [concat [glob [file join $repo_dir rtl *.sv]] \
                    [glob [file join $repo_dir baseline *.sv]]]
set xdc [file join $script_dir nexys_a7_clk.xdc]

proc util_value {rpt label} {
    # Matches table rows such as "| Slice LUTs    |  1234 | ..." (first number column).
    if {[regexp -line "^\\|\\s*${label}\\*?\\s*\\|\\s*(\[0-9.\]+)" $rpt -> v]} { return $v }
    return 0
}

set csv [open [file join $out_dir fpga_summary.csv] w]
puts $csv "top,part,max_channels,clock_ns,lut,ff,dsp,bram_tile,wns_ns,whs_ns,whs_reg2reg_ns,fmax_mhz,total_power_w,dynamic_power_w,static_power_w,clocks_w,signals_w,slice_logic_w,dsp_w,power_confidence"

foreach top $tops {
    puts "=== $top on $part ==="
    close_project -quiet
    create_project -in_memory -part $part
    read_verilog -sv $sources
    read_xdc -mode out_of_context $xdc

    # Both tile cores are compared at the same MAX_CHANNELS; the stream wrapper
    # keeps its own defaults (8x8 image, 1 channel, 1 filter).
    set generics {}
    if {$top ne "winograd_stream_top"} { set generics [list -generic MAX_CHANNELS=$max_channels] }
    synth_design -top $top -part $part -mode out_of_context \
                 -flatten_hierarchy rebuilt {*}$generics
    report_utilization -file [file join $out_dir utilization ${top}_synth_util.rpt]

    opt_design
    place_design
    phys_opt_design
    route_design
    write_checkpoint -force [file join $build_dir ${top}_routed.dcp]

    set util_rpt [report_utilization -return_string]
    set fh [open [file join $out_dir utilization ${top}_impl_util.rpt] w]
    puts $fh $util_rpt
    close $fh
    report_utilization -hierarchical -file [file join $out_dir utilization ${top}_impl_util_hier.rpt]
    report_timing_summary -max_paths 10 -report_unconstrained \
        -file [file join $out_dir timing ${top}_timing_summary.rpt]
    report_timing -max_paths 1 -nworst 1 -delay_type max -input_pins \
        -file [file join $out_dir timing ${top}_critical_path.rpt]
    set pwr_rpt [report_power -return_string]
    set fh [open [file join $out_dir power ${top}_power.rpt] w]
    puts $fh $pwr_rpt
    close $fh

    set period [get_property PERIOD [get_clocks clk]]
    set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
    set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
    # Zero-delay input ports give artificial hold failures out-of-context (the
    # clock reaches the flops after the data); report internal hold separately.
    set whs_int [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold \
                     -from [all_registers] -to [all_registers]]]
    set fmax [format %.1f [expr {1000.0 / ($period - $wns)}]]

    set lut  [util_value $util_rpt "Slice LUTs"]
    set ff   [util_value $util_rpt "Slice Registers"]
    set dsp  [util_value $util_rpt "DSPs"]
    set bram [util_value $util_rpt "Block RAM Tile"]

    set ptot 0; set pdyn 0; set psta 0
    regexp {Total On-Chip Power \(W\)\s*\|\s*([0-9.]+)} $pwr_rpt -> ptot
    regexp {Dynamic \(W\)\s*\|\s*([0-9.]+)} $pwr_rpt -> pdyn
    regexp {Device Static \(W\)\s*\|\s*([0-9.]+)} $pwr_rpt -> psta
    set pclk 0; set psig 0; set plog 0; set pdsp 0; set conf "?"
    regexp -line {^\|\s*Clocks\s*\|\s*([0-9.<]+)} $pwr_rpt -> pclk
    regexp -line {^\|\s*Signals\s*\|\s*([0-9.<]+)} $pwr_rpt -> psig
    regexp -line {^\|\s*Slice Logic\s*\|\s*([0-9.<]+)} $pwr_rpt -> plog
    regexp -line {^\|\s*DSPs\s*\|\s*([0-9.<]+)} $pwr_rpt -> pdsp
    regexp {Confidence Level\s*\|\s*(\w+)} $pwr_rpt -> conf

    set mc [expr {$top eq "winograd_stream_top" ? 1 : $max_channels}]
    puts $csv "$top,$part,$mc,$period,$lut,$ff,$dsp,$bram,$wns,$whs,$whs_int,$fmax,$ptot,$pdyn,$psta,$pclk,$psig,$plog,$pdsp,$conf"
    flush $csv
    puts "=== $top: LUT=$lut FF=$ff DSP=$dsp BRAM=$bram WNS=$wns Fmax=${fmax}MHz P=${ptot}W ==="
}

close $csv

# =============================================================================
# Full Nexys A7 build: synthesis, implementation and bitstream for
# board/nexys_a7_top.sv (UART <-> winograd_stream_top).
#
# Usage (from the repository root):
#   vivado -mode batch -source board/build_bitstream.tcl
#   vivado -mode batch -source board/build_bitstream.tcl -tclargs BAUD_RATE=921600 OVERSAMPLING_RATE=12
#
# Arguments are top-level generics (NAME=value). PART=<part> picks another
# device (default xc7a100tcsg324-1; the Nexys A7-50T is xc7a50ticsg324-1L).
# Outputs: build/board/nexys_a7_top.bit and reports in results/board/.
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set repo_dir   [file dirname $script_dir]
set build_dir  [file join $repo_dir build board]
set rpt_dir    [file join $repo_dir results board]
file mkdir $build_dir
file mkdir $rpt_dir

set part "xc7a100tcsg324-1"
set generics {}
foreach arg $argv {
    if {[regexp {^PART=(.+)$} $arg -> p]} { set part $p } else { lappend generics -generic $arg }
}

close_project -quiet
create_project -in_memory -part $part
# The package must be compiled before the modules that import it.
read_verilog -sv [file join $repo_dir rtl uart uart_pkg.sv]
foreach f [lsort [glob [file join $repo_dir rtl uart *.sv]]] {
    if {[file tail $f] ne "uart_pkg.sv"} { read_verilog -sv $f }
}
read_verilog -sv [glob [file join $repo_dir rtl *.sv]]
read_verilog -sv [glob [file join $script_dir *.sv]]
read_xdc [file join $script_dir nexys_a7.xdc]

synth_design -top nexys_a7_top -part $part -flatten_hierarchy rebuilt {*}$generics
report_utilization -file [file join $rpt_dir nexys_a7_top_synth_util.rpt]

opt_design
place_design
phys_opt_design
route_design
write_checkpoint -force [file join $build_dir nexys_a7_top_routed.dcp]

report_utilization -file [file join $rpt_dir nexys_a7_top_impl_util.rpt]
report_utilization -hierarchical -file [file join $rpt_dir nexys_a7_top_impl_util_hier.rpt]
report_timing_summary -max_paths 10 -file [file join $rpt_dir nexys_a7_top_timing_summary.rpt]
report_drc -file [file join $rpt_dir nexys_a7_top_drc.rpt]

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "=== nexys_a7_top: WNS=$wns ns WHS=$whs ns ==="
if {$wns < 0 || $whs < 0} {
    puts "ERROR: timing not met; see results/board/nexys_a7_top_timing_summary.rpt"
    exit 1
}

write_bitstream -force [file join $build_dir nexys_a7_top.bit]
puts "=== bitstream: [file join $build_dir nexys_a7_top.bit] ==="

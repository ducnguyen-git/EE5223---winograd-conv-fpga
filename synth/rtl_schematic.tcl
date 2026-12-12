# =============================================================================
# Export Vivado's elaborated RTL schematic (synth_design -rtl) for each top.
#
# show_schematic / write_schematic only work in the Vivado IDE, so this script
# must run in GUI mode; it closes Vivado when it is done:
#   vivado -mode gui -source synth/rtl_schematic.tcl
#   vivado -mode gui -source synth/rtl_schematic.tcl -tclargs <part> <top> [<top> ...]
#
# Output, per top, in results/schematic/:
#   <top>_rtl_blocks.pdf / .svg   submodule instances and top-level ports only
#   <top>_rtl.pdf / .svg          top level: submodules as boxes, wires, RTL ops
#   <top>_rtl_full.pdf / .svg     every level of hierarchy expanded
# Elaboration uses the same parts/generics as synth/run_vivado.tcl.
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set repo_dir   [file dirname $script_dir]
set out_dir    [file join $repo_dir results schematic]
file mkdir $out_dir

set part "xc7a100tcsg324-1"
set tops {winograd_stream_top winograd_top}
set max_channels 4
if {[llength $argv] >= 1} { set part [lindex $argv 0] }
if {[llength $argv] >= 2} { set tops [lrange $argv 1 end] }

set sources [concat [glob [file join $repo_dir rtl *.sv]] \
                    [glob [file join $repo_dir baseline *.sv]]]

proc export_view {name objs base} {
    show_schematic -name $name $objs
    foreach fmt {pdf svg} {
        write_schematic -force -format $fmt -orientation portrait -scope all \
            -name $name ${base}.$fmt
    }
}

foreach top $tops {
    puts "=== RTL schematic: $top ==="
    close_project -quiet
    create_project -in_memory -part $part
    read_verilog -sv $sources
    set generics {}
    if {$top ne "winograd_stream_top"} { set generics [list -generic MAX_CHANNELS=$max_channels] }
    synth_design -rtl -top $top -part $part -name rtl_$top {*}$generics

    current_instance -quiet
    set blocks [get_cells -filter {IS_PRIMITIVE==0}]
    export_view "${top}_blocks" [concat $blocks [get_ports]] [file join $out_dir ${top}_rtl_blocks]
    export_view "${top}_top"  [get_nets]       [file join $out_dir ${top}_rtl]
    export_view "${top}_full" [get_nets -hier] [file join $out_dir ${top}_rtl_full]
    close_design
}

exit

# Program the Nexys A7 over its USB-JTAG port with build/board/nexys_a7_top.bit.
#   vivado -mode batch -source board/program_board.tcl [-tclargs <bitfile>]
set repo_dir [file dirname [file dirname [file normalize [info script]]]]
set bit [file join $repo_dir build board nexys_a7_top.bit]
if {[llength $argv] >= 1} { set bit [lindex $argv 0] }

open_hw_manager
connect_hw_server
open_hw_target
set dev [lindex [get_hw_devices xc7a*] 0]
current_hw_device $dev
set_property PROGRAM.FILE $bit $dev
program_hw_devices $dev
puts "=== programmed [get_property PART $dev] with $bit ==="
close_hw_target
disconnect_hw_server
close_hw_manager

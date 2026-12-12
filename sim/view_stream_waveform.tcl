# Open stream_top_tb (7x7 image, 3 channels, 3 filters) in the Vivado simulator
# GUI to show out_mask on the odd-size border of the first frame:
#   cd sim/out; xsim stream_top -gui -tclbatch ../view_stream_waveform.tcl
# (run sim/run_waveform.ps1 once first to compile the snapshot).
# The 5x5 output is covered by 3x3 tiles of 2x2; column 4 and row 4 are half
# tiles, so out_mask drops the second column, the second row, or both.
# The interesting window is about 2440-3040 ns: drag over it to zoom in.

set tb /stream_top_tb
create_wave_config stream_top

add_wave $tb/clk
add_wave $tb/pixel_valid
add_wave $tb/pixel_ready
add_wave $tb/out_valid
add_wave -radix dec $tb/out_filter
add_wave -radix dec $tb/out_row
add_wave -radix dec $tb/out_col
set mask [add_wave_virtual_bus out_mask]
foreach rc {{0 0} {0 1} {1 0} {1 1}} {
    lassign $rc r c
    add_wave -into $mask -name "out_mask\[$r\]\[$c\]" "$tb/out_mask\[$r\]\[$c\]"
}
foreach rc {{0 0} {0 1} {1 0} {1 1}} {
    lassign $rc r c
    add_wave -radix dec -name "y_tile\[$r\]\[$c\]" "$tb/y_tile\[$r\]\[$c\]"
}
add_wave $tb/frame_done

# First frame: tile (row 2, col 4) is a half column, row 4 a half row,
# tile (4, 4) the corner with one real pixel.
add_wave_marker -name "col 4" 2455ns
add_wave_marker -name "row 4" 2675ns
add_wave_marker -name "corner" 2925ns

run 3040ns
save_wave_config [file join [pwd] stream_top.wcfg]

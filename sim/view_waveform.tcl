# Open winograd_core_tb in the Vivado simulator GUI with the slide signals:
#   cd sim/out; xsim winograd_core -gui -tclbatch ../view_waveform.tcl
# (run sim/run_waveform.ps1 once first to compile the snapshot).
# Saves the layout as sim/out/winograd_core.wcfg.

set tb /winograd_core_tb
set dut $tb/dut
create_wave_config winograd_core

add_wave $tb/clk
add_wave $tb/in_valid
add_wave $tb/in_ready
add_wave -radix dec -name {d_tile[0][0]} "$tb/d_tile\[0\]\[0\]"
add_wave -radix dec -name {u_tile[0][0]} "$tb/u_tile\[0\]\[0\]"
add_wave $dut/v_trans_valid
add_wave -radix dec -name {v_matrix[0][0]} "$dut/v_matrix\[0\]\[0\]"
add_wave $dut/mult_valid
add_wave -radix dec -name {m_matrix[0][0]} "$dut/m_matrix\[0\]\[0\]"
add_wave $dut/accum_valid
add_wave -radix dec -name {m_accum[0][0]} "$dut/m_accum\[0\]\[0\]"
add_wave $tb/out_valid
add_wave -radix dec -name {y_tile[0][0]} "$tb/y_tile\[0\]\[0\]"
add_wave -radix dec -name {y_tile[1][1]} "$tb/y_tile\[1\]\[1\]"

# Tile 0 is accepted on the 45 ns edge; its 2x2 result is valid after the 85 ns edge.
add_wave_marker -name "in" 45ns
add_wave_marker -name "out" 85ns

run 155ns
save_wave_config [file join [pwd] winograd_core.wcfg]

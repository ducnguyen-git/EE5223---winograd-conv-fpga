# xsim batch script: log every signal to the .wdb (open it in the Vivado GUI)
# and print one CSV row per clock cycle with the signals used for the slide.
# Called by sim/run_waveform.ps1; the CSV goes to $::env(WAVE_CSV).

set tb /winograd_core_tb
set dut $tb/dut
set cycles [expr {[info exists ::env(WAVE_CYCLES)] ? $::env(WAVE_CYCLES) : 16}]

log_wave -recursive *

set cols {
    rst_n        rst_n
    in_valid     in_valid
    in_ready     in_ready
    d00          {d_tile[0][0]}
    u00          {u_tile[0][0]}
    v_valid      dut/v_trans_valid
    v00          {dut/v_matrix[0][0]}
    m_valid      dut/mult_valid
    m00          {dut/m_matrix[0][0]}
    acc_valid    dut/accum_valid
    acc00        {dut/m_accum[0][0]}
    out_valid    out_valid
    y00          {y_tile[0][0]}
    y01          {y_tile[0][1]}
    y10          {y_tile[1][0]}
    y11          {y_tile[1][1]}
}

set fh [open $::env(WAVE_CSV) w]
set header {cycle}
foreach {name path} $cols { lappend header $name }
puts $fh [join $header ,]

# Clock: 0 at t=0, rising edges at 5, 15, 25 ... ns. Sample 1 ns before each
# rising edge, so each row holds the value the register drove during that cycle.
run 4ns
for {set c 0} {$c < $cycles} {incr c} {
    set row [list $c]
    foreach {name path} $cols {
        lappend row [get_value -radix dec $tb/$path]
    }
    puts $fh [join $row ,]
    run 10ns
}
close $fh

run all
quit

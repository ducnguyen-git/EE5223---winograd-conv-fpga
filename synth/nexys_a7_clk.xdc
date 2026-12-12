# Clock-only constraints for out-of-context synthesis on the Nexys A7.
# The board oscillator is 100 MHz (10 ns). No pin locations: the cores are
# evaluated out-of-context, so their wide tile ports never reach package pins.
create_clock -period 10.000 -name clk [get_ports clk]

# Zero-delay I/O constraints tie the ports to clk so that port-to-register and
# register-to-port logic is timed too (the direct-conv multiply-add tree starts
# at its input ports). In a real system these ports are driven by registers.
set_input_delay  -clock clk 0.000 [get_ports -filter {DIRECTION == IN && NAME != clk}]
set_output_delay -clock clk 0.000 [get_ports -filter {DIRECTION == OUT}]

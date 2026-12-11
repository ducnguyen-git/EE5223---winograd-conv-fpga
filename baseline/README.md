# Baseline Direct Convolution Accelerator
- `direct_conv_top.sv`: Direct 2D 3x3 convolution baseline core (INT16, same FPGA target)

Set `MAX_CHANNELS` to the largest channel group sent to the core. It defaults to
4. The accumulator defaults to `PROD_WIDTH + $clog2(9 * MAX_CHANNELS)`, which is
38 bits for 4 channels and 42 bits for 64 channels with 16-bit inputs and weights.

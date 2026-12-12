# Design and FPGA Implementation of a Winograd Convolution Accelerator for CNN Inference

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![FPGA Flow: Vivado/Quartus](https://img.shields.io/badge/FPGA-Vivado%20%7C%20Quartus-blue.svg)](#fpga-synthesis--implementation)
[![Algorithm: Winograd F(2x2, 3x3)](https://img.shields.io/badge/Algorithm-Winograd%20F(2x2%2C%203x3)-green.svg)](#mathematical-background)

A proof-of-concept FPGA accelerator implementing **Winograd minimal filtering algorithm $F(2 \times 2, 3 \times 3)$** for 2D $3 \times 3$ stride-1 CNN convolution in fixed-point arithmetic (INT16). The design is rigorously evaluated against a fair direct-convolution baseline on the same FPGA target and precision.

---

## 1. Project Overview & Scope

### 1.1 Goal
Design, verify, synthesize, and benchmark a fixed-point FPGA accelerator core implementing Winograd $F(2 \times 2, 3 \times 3)$ for CNN inference. The accelerator is benchmarked directly against a conventional direct-convolution hardware baseline to quantify algorithmic speedup vs. hardware transform overhead.

### 1.2 Fixed Project Scope
| Item | Choice / Specification |
| :--- | :--- |
| **Algorithm** | Winograd $F(2 \times 2, 3 \times 3)$ minimal filtering algorithm |
| **CNN Operation** | 2D $3 \times 3$ Convolution, Stride 1, Valid padding / Tile-based |
| **Operational Mode** | Inference only |
| **Arithmetic Format** | Fixed-point, INT16 (Q1.15 or custom signed INT16) |
| **Weight Transform** | Offline pre-computed in Python ($U = G g G^T$), stored in 4x4 format |
| **RTL Language** | SystemVerilog (IEEE 1800-2012/2017) |
| **FPGA Flow** | AMD Xilinx Vivado / Intel Quartus Prime |
| **Reference Model** | Python 3 (NumPy / PyTorch) |
| **Baseline Architecture** | Direct $3 \times 3$ convolution accelerator (same precision & target) |
| **Primary Outputs** | Correctness, LUT / FF / DSP / BRAM utilization, $F_{\max}$, cycles/tile, GOPS |

---

## 2. Core Technical Target & Mathematics

### 2.1 The Winograd Minimal Filtering Equation
For a $2 \times 2$ output tile and a $3 \times 3$ filter kernel, Winograd's algorithm requires a $4 \times 4$ input feature map tile:

$$Y = A^T \left[ \left( G g G^T \right) \odot \left( B^T d B \right) \right] A$$

Where:
- $d$: $4 \times 4$ input feature tile
- $g$: $3 \times 3$ convolution kernel
- $U = G g G^T$: $4 \times 4$ transformed weights (pre-computed offline)
- $V = B^T d B$: $4 \times 4$ transformed input tile
- $M = U \odot V$: $4 \times 4$ element-wise multiplication
- $Y$: $2 \times 2$ final output convolution tile

### 2.2 Standard Transformation Matrices
$$
B^T = \begin{bmatrix}
 1 &  0 & -1 &  0 \\
 0 &  1 &  1 &  0 \\
 0 & -1 &  1 &  0 \\
 0 &  1 &  0 & -1
\end{bmatrix}, \quad
G = \begin{bmatrix}
 1 &  0 &  0 \\
 1/2 & 1/2 & 1/2 \\
 1/2 & -1/2 & 1/2 \\
 0 &  0 &  1
\end{bmatrix}, \quad
A^T = \begin{bmatrix}
 1 &  1 &  1 &  0 \\
 0 &  1 & -1 & -1
\end{bmatrix}
$$

### 2.3 Arithmetic Motivation
- **Direct 3x3 Convolution**: Producing a $2 \times 2$ output requires $2 \times 2 \times 3 \times 3 = \mathbf{36}$ multiplications.
- **Winograd $F(2 \times 2, 3 \times 3)$**: Produces a $2 \times 2$ output using only $4 \times 4 = \mathbf{16}$ multiplications.
- **Algorithmic Reduction**: **2.25x reduction** in multiplications.
- **Hardware Trade-off**: The multiplication reduction comes at the cost of structural addition stages ($B^T d B$ and $A^T M A$), multiplexing, register buffering, and fixed-point bit-growth management.

---

## 3. Hardware Architecture & Datapath

The accelerator datapath consists of these stages:
1. **Streaming Line Buffer**: Accepts raster-order INT16 pixels and keeps three rows per input channel, emitting overlapping $4 \times 4$ tiles. Each pixel is read once per frame.
2. **Input Transform Unit ($V = B^T d B$)**: 2D transform realized as separable 1D transforms using addition/subtraction trees with shift operations (no multipliers). Each $V$ tile is cached so later output filters can reuse it.
3. **16-point Winograd-domain Multiply Engine**: Multiplies transformed inputs $V$ with pre-transformed weights $U$ using 16 parallel multipliers.
4. **Channel / Partial-Sum Accumulator**: Accumulates 16-point tiles across input channels ($C_{\text{in}}$).
5. **Output Transform Unit ($Y = A^T M A$)**: Separable transform producing the final $2 \times 2$ tile using pure add/sub trees, followed by rounding, shift and saturation.

There is no central controller FSM. Stages are linked by valid/ready handshakes, and `first_ch`/`last_ch` markers travel with the data to delimit each channel group. The streaming wrapper schedules filters and channels and stores the transformed weights. See [rtl/README.md](rtl/README.md) for the interface details.

---

## 4. Repository Structure

```text
EE5223---winograd-conv-fpga/
├── python/
│   ├── direct_conv.py          # Software golden reference for direct 3x3 conv
│   ├── winograd.py             # Winograd F(2x2, 3x3) floating-point reference
│   ├── fixed_point.py          # Fixed-point simulation & quantization models
│   ├── generate_vectors.py     # Random stimulus & .hex test vector exporter
│   ├── cifar10_verify.py       # CIFAR-10 check: RTL vs golden model vs float conv
│   └── benchmark_evaluation.py # Benchmark comparison script
├── rtl/
│   ├── winograd_stream_top.sv  # Streaming wrapper: line buffer, weight store, filter scheduler
│   ├── line_buffer_2d.sv       # Raster pixel stream -> overlapping 4x4 tiles
│   ├── winograd_top.sv         # Tile core: handshakes + transformed-input cache
│   ├── input_transform_2d.sv   # B^T * d * B (built from input_transform_1d.sv)
│   ├── multiplier_array.sv     # Element-wise U .* V multiply engine
│   ├── channel_accumulator.sv  # Accumulator across input channels
│   └── output_transform_2d.sv  # A^T * M * A + round/saturate (built from output_transform_1d.sv)
├── baseline/
│   └── direct_conv_top.sv      # Direct 3x3 convolution baseline core
├── tb/
│   ├── run_regression.py       # Builds and runs all testbenches with Verilator
│   ├── winograd_core_tb.sv     # Top-level self-checking Winograd testbench
│   ├── stream_top_tb.sv        # Streaming wrapper testbench
│   ├── cifar_stream_tb.sv      # File-driven image harness for cifar10_verify.py
│   ├── input_reuse_tb.sv       # Transformed-input cache / reuse testbench
│   ├── line_buffer_tb.sv       # Line buffer testbench
│   ├── input_transform_tb.sv   # Unit testbench for input transform
│   ├── output_transform_tb.sv  # Unit testbench for output transform
│   ├── parameter_widths_tb.sv  # Width/parameter configuration checks
│   ├── direct_conv_tb.sv       # Self-checking baseline testbench
│   └── *.hex                   # Test vectors and expected outputs
├── results/
│   └── benchmark_summary.txt   # Benchmark comparison summary
├── report/                     # Final report (LaTeX)
├── 50%_report/                 # Progress report (LaTeX)
└── generate_diagrams.py        # Builds the report figures
```

---

## 5. Verification Strategy

The project employs a hierarchical, automated verification flow:

```mermaid
flowchart LR
    M1["Python Floating-Point Model"] --> M2["Python Fixed-Point (INT16)"]
    M2 --> M3["Automated Hex Vector Exporter"]
    M3 --> M4["RTL Unit Testbenches"]
    M4 --> M5["Top-Level Winograd Core TB"]
    M5 --> M6["FPGA Synthesis & Baseline Comparison"]
```

- **Golden Model Verification**: Winograd output is verified against direct convolution across $\ge 1,000$ randomized test cases in Python.
- **Fixed-Point Analysis**: Verification of overflow thresholds and numerical error (MSE / SNR / Max Absolute Error).
- **Automated Self-Checking RTL Testbenches**: Testbenches load `input.hex`, `weight.hex`, and `expected_output.hex`, automatically checking outputs and reporting `PASS` or `FAIL`. No reliance on manual waveform inspection.

---

## 6. Evaluation Metrics & Comparison Matrix

The final evaluation compares the Winograd core directly with the Direct 3x3 Convolution baseline:

| Metric | Direct 3x3 Convolution | Winograd $F(2 \times 2, 3 \times 3)$ | Architectural Interpretation |
| :--- | :--- | :--- | :--- |
| **Multiplications per $2 \times 2$ Output** | 36 | 16 | 2.25x theoretical reduction |
| **DSP Blocks** | Measured | Measured | Arithmetic hardware cost |
| **LUTs / FFs** | Measured | Measured | Transform logic and control overhead |
| **BRAM Blocks** | Measured | Measured | Buffering and weight memory cost |
| **Max Frequency ($F_{\max}$)** | Measured (MHz) | Measured (MHz) | Critical path impact of transform stages |
| **Cycles per Tile** | Measured | Measured | Execution latency |
| **Throughput (Tiles/s or GOPS)** | Calculated | Calculated | Realized effective performance |
| **Numerical Error (vs. FP32)** | Reference | Measured | Fixed-point precision impact |

---

## 7. Four-Week Schedule & Task Allocation

The project is structured over 4 weeks for a **2-person engineering team**:
- **Minh Đức (RTL & Datapath Lead)**: Focuses on datapath architecture, transform logic, multiplier arrays, integration, and baseline RTL.
- **Thế Anh (Verification & Toolflow Lead)**: Focuses on Python golden models, fixed-point quantization, test vector generation, self-checking testbenches, and FPGA synthesis scripts.

```mermaid
flowchart TD
    subgraph W1["Week 1: Mathematics & Golden Model"]
        direction TB
        W1_A["[W1-T1] Minh Đức: Winograd Math, Bit-Growth & Interface Specs"]
        W1_B["[W1-T2] Thế Anh: Python Golden Models & Hex Vector Exporter"]
    end

    subgraph W2["Week 2: Core RTL Datapath Modules"]
        direction TB
        W2_A["[W2-T1] Minh Đức: Input/Output Transforms & Multiplier Array"]
        W2_B["[W2-T2] Thế Anh: Channel Accumulator, FSM Controller & Unit TBs"]
    end

    subgraph W3["Week 3: Integration & FPGA Synthesis"]
        direction TB
        W3_A["[W3-T1] Minh Đức: Top-Level Accelerator Core & Timing Closure"]
        W3_B["[W3-T2] Thế Anh: Full Regression Testbench & FPGA Implementation"]
    end

    subgraph W4["Week 4: Baseline & Evaluation"]
        direction TB
        W4_A["[W4-T1] Minh Đức: Direct 3x3 Convolution Baseline Core"]
        W4_B["[W4-T2] Thế Anh: Comparative Benchmarking, Error Analysis & Demo"]
    end

    W1 --> W2
    W2 --> W3
    W3 --> W4
```

### GitHub Issues Tracker (Chronological: Week 1 to 4 · Minh Đức First, Thế Anh Second)

| # | Task Tag | Milestone | Assignee | Task Title | Status |
| :-: | :-: | :-: | :-: | :--- | :-: |
| [#1](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/1) | `W1-T1` | Week 1 | **Minh Đức** | Winograd Mathematical Formulation, Bit-Growth Analysis & Interface Specs | Open |
| [#2](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/2) | `W1-T2` | Week 1 | **Thế Anh** | Python Golden Reference Models, Fixed-Point Verification & Test Vector Generation | Open |
| [#3](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/3) | `W2-T1` | Week 2 | **Minh Đức** | RTL Implementation of Winograd Transforms & Parameterizable Multiplier Engine | Open |
| [#4](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/4) | `W2-T2` | Week 2 | **Thế Anh** | Channel Accumulator, Controller FSM & Automated Unit Testbenches | Open |
| [#5](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/5) | `W3-T1` | Week 3 | **Minh Đức** | Top-Level Core Integration, Pipeline Balancing & Timing Closure | Open |
| [#6](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/6) | `W3-T2` | Week 3 | **Thế Anh** | End-to-End Regression Testbench & FPGA Synthesis/Implementation Flow | Open |
| [#7](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/7) | `W4-T1` | Week 4 | **Minh Đức** | Direct Convolution Baseline RTL & Baseline Implementation | Open |
| [#8](https://github.com/ducnguyen-git/winograd-conv-fpga/issues/8) | `W4-T2` | Week 4 | **Thế Anh** | Architectural Benchmarking, Numerical Error Analysis & Final Report/Demo | Open |

---

## 8. Scope Boundaries

### Minimum Success Criteria (End of 4 Weeks)
- [x] Mathematically verified Python reference model for direct and Winograd convolution.
- [x] Fixed-point INT16 RTL implementation of Winograd $F(2 \times 2, 3 \times 3)$.
- [x] Automated RTL self-checking testbenches validating against Python vectors.
- [x] FPGA synthesis and implementation results on target FPGA (LUT, FF, DSP, BRAM, $F_{\max}$).
- [x] Direct $3 \times 3$ convolution baseline implemented and synthesized under identical settings.
- [x] Quantitative comparison table: multiplications, resources, $F_{\max}$, latency, throughput, and numerical error.
- [x] Technical report explaining Winograd benefits and where transform/memory overhead impacts theoretical gains.

### Items Explicitly Deferred (Out of Scope for 1 Month)
- Full end-to-end CNN network deployment.
- AXI DMA engine and host software integration.
- External DDR memory bandwidth optimizations.
- Arbitrary kernel sizes, strides, or 3D convolutions.
- Multiple Winograd variants (e.g. $F(4 \times 4, 3 \times 3)$).
- Broad quantization exploration (INT8, INT12).
- Advanced double-buffering line reuse schemes.

### Stretch Goals (Only If Ahead of Schedule)
- Multi-channel streaming line buffers (implemented in `rtl/line_buffer_2d.sv`).
- INT8 quantization experiment.
- Fused Bias + ReLU + Requantization activation block.
- Multiplier parallelism sweep ($N = 1, 2, 4, 8, 16$).

---

## 9. Getting Started

### Prerequisites
- Python 3.8+ with `numpy`, `pytest`
- Icarus Verilog / Verilator / ModelSim / QuestaSim for RTL simulation
- AMD Vivado or Intel Quartus Prime for FPGA synthesis

### Running the Python Golden Model
```bash
cd python
python -m venv venv
# On Windows:
.\venv\Scripts\activate
# On Linux/macOS:
source venv/bin/activate

pip install -r requirements.txt
python winograd.py
python generate_vectors.py --num_cases 1000 --output_dir ../tb/vectors
```

### Running RTL Simulation
```bash
# Requires Verilator; the script runs on Linux/macOS
python tb/run_regression.py
```

### Verifying on CIFAR-10 images (RTL vs Python golden model)
`python/cifar10_verify.py` runs real CIFAR-10 images through the streaming RTL
(`winograd_stream_top`, via `tb/cifar_stream_tb.sv` and Verilator), through the
Python fixed-point golden model, and through a float64 direct convolution, then
prints and plots the comparison.

**What it does**
1. Downloads CIFAR-10 once into `data/cifar10/` (official Toronto URL, Keras mirror as
   fallback; checked by MD5). No PyTorch/torchvision needed.
2. Quantizes like the repo vectors: pixels `uint8 - 128` (INT16, -128..127),
   `U = round(G g G^T * 64)` (INT16), output `(Y + 32) >> 6` with INT16 saturation.
3. Applies a bank of 3x3x3 filters (Sobel x/y, Laplacian, Gaussian blur, sharpen,
   emboss, plus seeded random kernels) to every 32x32x3 image -> 30x30 outputs.
4. Reports, per image and overall: **RTL vs Python bit-exact match rate** (must be
   100%), mismatch count and max |diff|, and **fixed-point vs float** MSE, max |error|
   and SNR (per image and per filter).
5. Writes `results/cifar10/summary.txt`, `per_image.csv`, `summary.png` (error
   histogram, SNR per image/filter) and `feature_maps_img*.png` (input, float
   feature map, RTL feature map, RTL - float, RTL - Python side by side).
   Exit code is 0 only if the RTL is bit-exact.

**Requirements:** Linux, macOS, or WSL2 on Windows; Python 3.8+ with `numpy` and
`matplotlib`; **Verilator >= 5.050** with a C++ toolchain (Ubuntu's apt package is
5.020, which fails on this design, so build from source).

```bash
# Windows: install WSL2 once from an admin PowerShell, reboot, open "Ubuntu"
#   wsl --install -d Ubuntu
# Inside Ubuntu/WSL (or any Linux):
sudo apt update && sudo apt install -y git make autoconf g++ flex bison help2man python3-pip python3-venv
git clone -b v5.054 https://github.com/verilator/verilator && cd verilator
autoconf && ./configure && make -j"$(nproc)" && sudo make install && cd ..
verilator --version            # should print 5.054

git clone https://github.com/ducnguyen-git/EE5223---winograd-conv-fpga && cd EE5223---winograd-conv-fpga
python3 -m venv venv && source venv/bin/activate && pip install numpy matplotlib

python3 python/cifar10_verify.py                    # 10 test images, 8 filters (~1 min)
python3 python/cifar10_verify.py --num-images 100 --gaps --random
```

Useful options: `--num-images N`, `--start I` or `--random`, `--split train|test`,
`--filters F`, `--frac-bits B` (U fractional bits and RTL `SHIFT_BITS`, default 6),
`--gaps` (random idle cycles in the pixel stream), `--plot-images K`, `--show`
(open the figures), `--out-dir DIR`, `--verilator PATH`.

Without Verilator (e.g. plain Windows Python), `--no-rtl` still runs the Python
fixed-point model against the float convolution, so the accuracy part works
anywhere: `py python\cifar10_verify.py --no-rtl`.

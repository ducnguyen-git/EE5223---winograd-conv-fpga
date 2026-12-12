# Python Reference Models and Vector Generation
- `direct_conv.py`: Reference direct 3x3 convolution
- `winograd.py`: Winograd F(2x2, 3x3) reference algorithm
- `fixed_point.py`: INT16 quantization and bit-accurate modeling
- `generate_vectors.py`: Test stimulus and hex vector generation
- `cifar10_verify.py`: CIFAR-10 end-to-end check, RTL (Verilator) vs fixed-point golden model vs float convolution, with plots (see the main README)

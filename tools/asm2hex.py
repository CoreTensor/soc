#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
"""
Convert binary file to 128-bit hex format for VHDL ROM/DRAM initialization.

Usage:
    asm2hex.py <input.bin> [output.hex]

If output.hex is not specified, output goes to stdout.

Format: One 128-bit (32 hex digit) word per line.
Padding: Binary is padded to 16-byte boundary with 0x90 (NOP for x86).
Endianness: Little-endian (first byte of file is lowest bits of first word).
"""

import sys
import os

def bin_to_hex(input_file, output_file=None, pad_byte=0x90):
    """Convert binary file to 128-bit hex format."""

    # Read binary file
    with open(input_file, 'rb') as f:
        data = f.read()

    # Pad to 16-byte boundary
    pad_len = (16 - len(data) % 16) % 16
    data = data + bytes([pad_byte] * pad_len)

    # Convert to hex lines
    lines = []
    for i in range(0, len(data), 16):
        chunk = data[i:i+16]
        # Reverse bytes for little-endian (first byte = bits 7:0)
        # VHDL hex format is MSB first, so we need: byte[15], byte[14], ..., byte[0]
        word = int.from_bytes(chunk, byteorder='little')
        lines.append(f'{word:032X}')

    # Output
    output = '\n'.join(lines) + '\n'

    if output_file:
        with open(output_file, 'w') as f:
            f.write(output)
    else:
        print(output, end='')

def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)

    input_file = sys.argv[1]
    output_file = sys.argv[2] if len(sys.argv) > 2 else None

    if not os.path.exists(input_file):
        print(f"Error: Input file '{input_file}' not found", file=sys.stderr)
        sys.exit(1)

    bin_to_hex(input_file, output_file)

if __name__ == '__main__':
    main()

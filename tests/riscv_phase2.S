# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# RISC-V Phase 2 Test Code
# Loaded at DRAM offset 0x2000
# Writes signature "spirit" (0x34367672) to DRAM[0x3000] and halts
#
# Assemble with:
#   riscv64-unknown-elf-as -march=rv64i -o riscv_phase2.o riscv_phase2.S
#   riscv64-unknown-elf-objcopy -O binary riscv_phase2.o riscv_phase2.bin

.section .text
.global _start

_start:
    # Write signature "spirit" to DRAM[0x3000]
    # 0x34367672 = "spirit" in ASCII little-endian
    li      a0, 0x3000          # Address to write signature
    li      a1, 0x34367672      # "spirit" signature
    sw      a1, 0(a0)           # Store signature

    # Halt (WFI = Wait For Interrupt)
    wfi

    # Loop forever if WFI returns
1:  j       1b

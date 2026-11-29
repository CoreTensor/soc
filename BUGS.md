<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Known bugs

Open bugs only. The commit that fixes a bug deletes its entry; git history
records the fix. None of these is exercised by the current integration test
(the boot code only writes DRAM and halts).

## SoC-control writes from i686 cores use the wrong byte lane

- **Symptom (by inspection):** writes to SoC-control registers at offsets
  with `addr[3:2] /= 0` (CORE_CTRL 0x08, UART_TX 0x18, SCRATCH1-3, ...) see
  zero data: a CORE_CTRL write releases every core regardless of value, and
  UART_TX sends 0x00.
- **Cause:** `soc_ctrl_ncore` always takes `wdata(31 downto 0)`
  (`rtl/soc_ctrl_ncore.vhd`), but jg86's 32-to-128 width converter places
  write data in lane `addr[3:2]`. Reads work because read data is replicated.

## PCI devices on bus 1 are unreachable through ECAM and CF8/CFC

- **Symptom (by inspection):** config accesses to the xHCI, GPU, ISA bridge
  and Ethernet functions (bus 1) get a decode error.
- **Cause:** the crossbar decodes only 0x9000_0000-0x900F_FFFF (1 MB, bus 0)
  to the PCIe slave (`decode_slave_ext` in `rtl/axi4_xbar.vhd`); bus 1
  starts at 0x9010_0000. `ecam_decoder` itself has a 2 MB window, and
  `tb_pci_cf8cfc` expects bus 1 at 0x9010_0000.

## Unmapped addresses hang the requesting master

- **Cause:** `decode_slave_ext` returns `G_NUM_SLAVES` for an unmapped
  address; no slave arbitrates for that index, so the request is never
  accepted and the response mux's DECERR default never fires.

## CLINT window punches a hole in DRAM; PLIC window unreachable

- **Cause:** in `decode_slave_ext` the CLINT check (0x0200_0000-0x0200_FFFF)
  precedes the DRAM check, so that 64 KB of the default 64 MB DRAM goes to
  the IRQ slave; the PLIC check (0x0C00_0000) comes after DRAM
  (0x0000_0000-0x7FFF_FFFF) and can never match.

## Suspected (found by code reading, not yet confirmed)

- **LAPIC MMIO from any core reaches LAPIC 0:** `irq_mmio_mux` selects the
  LAPIC from AXI ID bits 1:0, but jg86 does not drive per-core IDs and
  `i686_soc_top` adds no core tag.
- **Snoop invalidates can be lost:** `snoop_ctrl` drops a second AW
  capture from a core while the first is pending (simulation warning only,
  no backpressure); `snoop_drain_complete` ignores pending-but-unqueued
  captures, so a bus-lock hold may release a cycle early. DMA writes are not
  snooped.
- **DRAM model accepts single-beat writes only:** it responds after one W
  beat, so a multi-beat write burst (e.g. DMA) would break; its index uses
  address bits 27:4, so contents alias every 256 MB.

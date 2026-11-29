<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# soc

SoC integration in VHDL-2008: the shared multi-core infrastructure (AXI4
crossbar, boot ROM, SoC control, coherency snoop broadcast, interrupt
controllers, PCIe root complex and device subsystem) and the **i686 SoC**:
1–4 jg86 cores with the legacy PC platform, GPU, xHCI USB and Ethernet as
PCIe devices. `soc_infra` can boot from QSPI XIP flash instead of the boot
ROM (`G_ENABLE_FLASH_XIP`); the i686 SoC uses the boot ROM.

This repository consumes the cores as pinned submodules: `jg86`, `pc`,
`gpu`, `usb`, `eth`, `flash`, plus `common` and `rtl-build`. Each core's
own tests run in its own repository; here run the SoC component tests and
the i686 SoC integration test.

Architecture, memory map and block descriptions: [DESIGN.md](DESIGN.md).
Planned work: [ROADMAP.md](ROADMAP.md). Known bugs: [BUGS.md](BUGS.md).

## Blocks (`rtl/`)

| File | Entity / package | Purpose |
|---|---|---|
| `i686_soc_top.vhd` | `i686_soc_top` | i686 SoC top: N x jg86 `cpu_core` + width converters, snoop controller, `soc_infra`, LAPIC, MSI router, legacy bridge (pc), IRQ MMIO sub-decoder, PCI CF8/CFC |
| `soc_infra.vhd`, `soc_infra_pkg.vhd` | `soc_infra` | Shared infrastructure: AXI4 crossbar, boot ROM, SoC control, QSPI XIP flash (flash repo), optional PCI subsystem |
| `axi4_xbar.vhd`, `axi4_xbar_pkg.vhd` | `axi4_xbar` | Parameterized N-master x M-slave AXI4 crossbar |
| `snoop_ctrl.vhd` | `snoop_ctrl` | Write-through snoop-invalidate broadcast for cache coherency |
| `soc_ctrl_ncore.vhd` | `soc_ctrl_ncore` | SoC control registers at 0xA000_0000 (per-core control, doorbells, UART/SPI glue) |
| `boot_rom.vhd`, `boot_code.asm` | `boot_rom` | 64 KB boot ROM (i686 reset vector) loading a hex image; real-mode boot code source |
| `pci_subsystem.vhd` | `pci_subsystem` | PCI device subsystem: AXI4-to-AXI4-Lite, root complex, `gpu_top`, `usb_top`, `eth_top` |
| `pcie_root_complex.vhd`, `ecam_decoder.vhd`, `ecam_pkg.vhd` | root complex | Transaction-level PCIe model (no TLP/PHY): ECAM config decoding, BAR routing, MSI delivery |
| `pci_cf8cfc.vhd` | `pci_cf8cfc` | PCI configuration mechanism 1 (I/O ports 0xCF8/0xCFC) |
| `pci_isa_bridge_pkg.vhd` | `pci_isa_bridge_pkg` | PCI IDs for the ISA bridge (PIIX4-style southbridge) function |
| `lapic.vhd` | `lapic` | Intel local APIC |
| `msi_router.vhd` | `msi_router` | Routes device MSI writes to the target core's LAPIC |
| `irq_mmio_mux.vhd` | `irq_mmio_mux` | Crossbar-port sub-decoder to LAPIC/IOAPIC/HPET MMIO (AXI4 to AXI4-Lite) |
| `plic.vhd`, `clint.vhd` | `plic`, `clint` | RISC-V platform interrupt controller and core-local timer (component tests) |
| `axi4_bram.vhd` | `axi4_bram` | AXI4 BRAM slave (memory model) |
| `axi4_to_axilite.vhd` | `axi4_to_axilite` | AXI4 (128-bit, bursts) to AXI4-Lite (32-bit) converter |
| `axil_addr_demux.vhd`, `axil_arbiter_2to1.vhd` | AXI4-Lite | 1:2 address demux; 2:1 priority arbiter |

Other files: `tests/vunit/` (11 component testbenches),
`tests/i686_soc/` (integration testbench and rules), `tests/riscv_phase2.S`
(RISC-V test program), `tools/asm2hex.py` (binary to 128-bit-per-line hex
for the boot ROM), `fpga/ecp5/sim_pci_stub.vhd` (entity stub for builds
without the PCI subsystem; currently unused).

`sources.mk` exports `SOC_RTL`, `SOC_INFRA_PKG`, `SOC_INFRA_RTL`,
`SOC_PCI_PKGS`, `I686_SOC_PERIPH` and `I686_SOC_RTL` (prefixed with
`$(SOC_DIR)`).

## Quick start

```sh
git clone https://github.com/CoreTensor/soc.git
cd soc
make setup              # pinned submodules (non-recursive)
make check-soc          # 11 component testbenches
make i686-soc-tests     # i686 SoC integration (builds work/boot/boot_code.hex with nasm)
make check-pins         # report submodules pinning different shared-dependency versions
```

Live checkouts of any dependency, e.g.
`make check RTL_BUILD=../rtl-build COMMON=../common GPU=../gpu`.
The i686 build generates jg86's ROM VHDL inside the jg86 checkout (files
that jg86 itself gitignores).

## Validation status

- Simulation: 11/11 component testbenches pass, and the i686 SoC
  integration test (`tb_i686_soc`: the full jg86 + soc + pc + gpu + usb +
  eth + flash source set; core 0 boots from the ROM image and halts) passes
  in ~7 s at ~4.3 GB. Both run in CI.
- Not FPGA- or silicon-validated as an integrated SoC.

## License

Copyright 2026 CoreTensor Inc.

This source describes Open Hardware and is licensed under the CERN-OHL-S v2
(CERN Open Hardware Licence Version 2 - Strongly Reciprocal). You may
redistribute and modify this source and make products using it under the
terms of the CERN-OHL-S v2 (https://cern.ch/cern-ohl). This source is
distributed WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF
MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A PARTICULAR PURPOSE.
Please see the CERN-OHL-S v2 for applicable conditions.

Source location: https://github.com/CoreTensor/soc

CoreTensor Inc. also offers alternative commercial licensing for
proprietary integration.

See [LICENSE](LICENSE).

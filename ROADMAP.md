<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# soc roadmap

Planned work recorded in the RTL and testbenches (`TODO` / "for now" /
"Future" notes).

- **xHCI MSI-X and bus mastering** (`pci_subsystem.vhd`): wire
  `usb_top`'s `msix_enable`, `msix_func_mask` and MSI-X table/PBA MMIO from
  the xHCI config space, and gate `cmd_bus_master` with the config-space
  Bus Master Enable bit instead of tying it to `'1'`.
- **AP I/O ports** (`i686_soc_top.vhd`): give cores 1..N-1 an I/O port
  path; today only the BSP's I/O bus is connected and the others read
  `0xFF`.
- **USB FIFO and PIPE interfaces** (`pci_subsystem.vhd`): connect
  `usb_top`'s FIFO and PIPE ports, which are stubbed "for now".
- **LAPIC timer clock** (`i686_soc_top.vhd`): drive `timer_tick` from a
  real timer reference instead of the system clock.
- **AP release test** (`tests/i686_soc/vunit/tb_i686_soc.vhd`, "Future"
  note): have core 0 release core 1 through SoC control and check that
  core 1 boots.

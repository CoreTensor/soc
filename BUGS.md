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
  with `addr[3:2] /= 0` (CORE_CTRL 0x08, UART_TX 0x18, SCRATCH1-3) see
  zero data: a CORE_CTRL write releases every core regardless of value, and
  UART_TX sends 0x00.
- **Cause:** `soc_ctrl_ncore` always takes `wdata(31 downto 0)`
  (`rtl/soc_ctrl_ncore.vhd:289`), but jg86's width converter places the
  32-bit write data in lane `awaddr(3:2)` and zeroes the other lanes
  (`jg86/rtl/axi4_width_32to128.vhd:71-96`). Reads work because read data
  is replicated in all four lanes.

## PCI devices on bus 1 are unreachable through ECAM and CF8/CFC

- **Symptom (by inspection):** config accesses to the xHCI, GPU, ISA bridge
  and Ethernet functions (bus 1, from `0x9010_0000`) never reach them: an
  MMIO access matches no crossbar slave and hangs the core (see "Unmapped
  addresses hang the requesting master"); a CF8/CFC access gets DECERR, so
  reads return 0xFFFFFFFF and writes are dropped.
- **Cause:** both windows cover only 1 MB (bus 0): the crossbar ECAM decode
  `addr(39 downto 20) = x"00900"` (`rtl/axi4_xbar.vhd:95`, `decode_slave_ext`)
  and `pcie_root_complex`'s own ECAM match `ECAM_BASE + x"100000"`
  (`rtl/pcie_root_complex.vhd:278-279`), which the CF8/CFC path reaches
  directly. `ecam_decoder` itself has a 2 MB window, and
  `tb_pci_cf8cfc`/`tb_ecam_decoder` expect bus 1 at 0x9010_0000.

## ECAM accesses return DECERR until a BAR access succeeds

- **Symptom (by inspection):** after reset, every ECAM read returns
  0xFFFFFFFF with DECERR and every ECAM write (still performed) returns
  DECERR; this recurs after any access that hits no BAR.
- **Cause:** `RESPOND` in `rtl/pcie_root_complex.vhd:382` and `:391`
  overrides the response when `target = G_NUM_BARS`, but the ECAM paths
  (`ST_ECAM_READ`/`ST_ECAM_WRITE`) never assign `target`, which resets to
  `G_NUM_BARS` (`:265`) and is set to it by unmatched accesses (`:305`,
  `:324`).

## Unmapped addresses hang the requesting master

- **Cause:** `decode_slave_ext` returns `G_NUM_SLAVES` for an unmapped
  address (`rtl/axi4_xbar.vhd:120`); no slave arbitrates for that index
  (`m_ar_slave_sel(m) = s` / `m_aw_slave_sel(m) = s`, `:155-158`,
  `:219-222`), so `arready`/`awready` stay 0 and the response mux's DECERR
  default (`:334-344`) is never presented with `rvalid`/`bvalid`.

## CLINT window punches a hole in DRAM; PLIC window unreachable

- **Cause:** in `decode_slave_ext` (`rtl/axi4_xbar.vhd`) the CLINT check
  (0x0200_0000-0x0200_FFFF, line 70) precedes the DRAM check (line 75), so
  that 64 KB of the default 64 MB DRAM goes to the IRQ slave, where
  `irq_mmio_mux` returns DECERR; the PLIC check (0x0C00_0000, line 115)
  comes after DRAM (0x0000_0000-0x7FFF_FFFF) and can never match.

## LAPIC MMIO from any core reaches LAPIC 0

- **Symptom (by inspection):** each core's LAPIC register accesses go to
  LAPIC 0; LAPICs 1..N-1 are reachable only by MSI and IPI.
- **Cause:** `irq_mmio_mux` picks the LAPIC from the crossbar-side
  `arid`/`awid` (`rtl/irq_mmio_mux.vhd:156`, `:190`), sampled when the
  `axi4_to_axilite` request appears, after the crossbar has released its
  grant and drives the ID as zero (`rtl/axi4_xbar.vhd:293`, `:306`). jg86
  also drives ID 0 on all requests (no `arid`/`awid` assignment in
  `jg86/rtl/cache_arbiter.vhd`), and `i686_soc_top` adds no core tag.

## LAPIC port mux forwards responses to the path it is not serving

- **Symptom (by inspection):** an MSI write and a CPU LAPIC write that
  collide on the same LAPIC can complete without being delivered (lost MSI
  or lost register write, e.g. EOI).
- **Cause:** the per-core mux in `i686_soc_top` serves one of the MMIO and
  MSI paths at a time (`lapic_mux_proc`), but feeds that LAPIC's raw
  `awready`/`wready`/`bvalid` to both (`rtl/i686_soc_top.vhd:700-701`).
  The path that is waiting (`msi_router` `ROUTE`, `irq_mmio_mux`
  `SERVE_WR`) takes the other path's handshake as its own and drops its
  request.

## DRAM model accepts single-beat writes only; index wraps at 256 MB

- **Symptom (by inspection):** a multi-beat write burst to DRAM breaks:
  only the first beat is written and B is returned before the remaining W
  beats. The Ethernet DMA issues 2-beat writes (`awlen = AXI_LEN_2`,
  `eth/rtl/eth_rx_ring.vhd:257`). DRAM contents alias every 256 MB.
- **Cause:** the DRAM write FSM in `rtl/soc_infra.vhd` goes from
  `DRAM_WR_DATA` to `DRAM_WR_RESP` after one W beat, ignoring `awlen` and
  `wlast` (lines 509-527); read and write indices use address bits 27:4
  (lines 427, 511).

## Suspected (found by code reading, not yet confirmed)

- **Snoop invalidates can be lost:** `snoop_ctrl` drops a second AW
  capture from a core while the first is still pending (simulation warning
  only, no backpressure; `rtl/snoop_ctrl.vhd:209-221`), which can happen
  when another core's snoop FIFO is full; `snoop_drain_complete` ignores
  pending-but-unqueued captures (`:320-333`), so a bus-lock hold may
  release a cycle early.

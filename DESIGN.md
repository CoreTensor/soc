<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# soc design

This repository holds the shared SoC infrastructure (`soc_infra` and the
blocks it is built from) and one SoC built on it, `i686_soc_top`: 1-4 jg86
cores plus the PC platform and PCI devices from the sibling core
repositories. All RTL is VHDL-2008. The RISC-V multi-core wrapper lives in
the spirit repository and does not use `soc_infra`.

## System overview

```
i686_soc_top
├── N x { axi4_width_32to128 (jg86) → cpu_core (jg86) }       N = 1..4
├── snoop_ctrl                 write-through snoop-invalidate broadcast
├── bus-lock gate              LOCK holds off the other cores' AR/AW
├── soc_infra
│   ├── axi4_xbar              (N + 4) masters x 5 slaves
│   ├── S0  DRAM               inline BRAM model
│   ├── S1  boot_rom           (or flash qspi_xip when G_ENABLE_FLASH_XIP)
│   ├── S2  soc_ctrl_ncore
│   ├── S3  pci_subsystem
│   │       ├── axi4_to_axilite + CF8/CFC arbiter
│   │       ├── pcie_root_complex (ecam_decoder, xHCI + ISA config spaces)
│   │       ├── gpu_top (gpu)   usb_top (usb)   eth_top (eth)
│   │       └── 4 DMA masters back into the crossbar
│   └── S4  exported as irq_ctrl_axi to the top
├── irq_mmio_mux               S4 → per-core LAPIC / IOAPIC / HPET
├── N x lapic + IPI router + per-core LAPIC port mux
├── msi_router                 GPU, USB, Ethernet, IOAPIC MSI → LAPIC
├── legacy_bridge (pc)         PIT, PIC, RTC, 16550, PS/2, PM timer, IOAPIC, HPET
└── pci_cf8cfc                 I/O ports 0xCF8/0xCFC → ECAM
```

Bus parameters (from `common/rtl/axi4_pkg.vhd`): AXI4 with 64-bit address
records, 128-bit data, 4-bit ID. The crossbar decodes bits 39:0 and requires
bits 63:40 to be zero. MMIO peripherals use 32-bit AXI4-Lite
(`axi4lite_pkg`).

## Memory map

Slave decode in `axi4_xbar.vhd` (`decode_slave_ext`), checked in this order:

| Range | Slave | Target |
|---|---|---|
| `0x0200_0000`-`0x0200_FFFF` | S4 | CLINT window (no CLINT in the i686 SoC; `irq_mmio_mux` returns DECERR) |
| `0x0000_0000`-`0x7FFF_FFFF` | S0 | DRAM (size from `G_DRAM_SIZE_MB`, default 64 MB; beyond that, reads return 0 and writes are dropped, and the index wraps every 256 MB) |
| `0xFFFF_0000`-`0xFFFF_FFFF` | S1 | Boot ROM, 64 KB (i686 reset vector `0xFFFF_FFF0`) |
| `0xA000_0000`-`0xA000_FFFF` | S2 | SoC control |
| `0x8000_0000`-`0x81FF_FFFF` | S3 | PCI BAR window |
| `0x9000_0000`-`0x900F_FFFF` | S3 | ECAM (1 MB) |
| `0xFEE0_0000`-`0xFEE0_0FFF` | S4 | LAPIC (per-core, selected by AXI ID) |
| `0xFEC0_0000`-`0xFEC0_0FFF` | S4 | IOAPIC (in pc `legacy_bridge`) |
| `0xFED0_0000`-`0xFED0_03FF` | S4 | HPET (in pc `legacy_bridge`) |
| `0x0C00_0000`-`0x0FFF_FFFF` | S4 | PLIC window (shadowed: DRAM matches first) |

Any other address matches no slave (the master then hangs; see BUGS.md). BAR bases inside the BAR window are
programmed through config space; the conventional layout (header of
`pci_subsystem.vhd`) is GPU BAR0 `0x8000_0000` (64 KB), Ethernet BAR0
`0x8020_0000` and BAR2 `0x8021_0000` (64 KB each), xHCI BAR0 `0x8100_0000`
(1 MB).

`soc_infra_pkg` also carries memory-map constants (`DRAM_BASE`,
`BOOTROM_BASE`, `SOC_CTRL_BASE`, `ECAM_BASE`, `LAPIC_BASE`, ...). The
crossbar does not use them; its decode is hard-coded.

## Interconnect

`axi4_xbar` is an N-master x M-slave AXI4 crossbar (VHDL-2008 unconstrained
array ports; at most 8 masters, the size of `G_PRIORITIES`; the hard-coded
decode only produces slave indices 0-4):

- Per-slave arbitration, separate AR and AW grants. The highest
  `G_PRIORITIES` value wins; ties are broken round-robin by a counter shared
  by AR and AW arbitration and advanced on AR grants only.
- One outstanding read and one outstanding write per master. A read
  completes on the R beat with `rlast`, a write on the B handshake.
- W is routed during the AW grant, so slaves that wait for AW and W together
  see both.
- Responses are routed by the per-master slave tracking, not by AXI ID.

`soc_infra` connects masters in this order: cores 0..N-1, then (with
`G_ENABLE_PCI`) GPU DMA, USB UPP DMA (TRB/event), USB shovel DMA (bulk
data), Ethernet DMA. Priorities are assigned by index from
`(6, 5, 4, 3, 2, 1, 0, 0)`, so core 0 always has the highest priority and
the DMA masters' priorities depend on N.

Protocol converters:

- `axi4_to_axilite`: AXI4 (128-bit, INCR bursts) to AXI4-Lite (32-bit).
  Each read beat becomes four 32-bit reads assembled into 128 bits; writes
  are single-beat (AW and W accepted together), one 32-bit word taken from
  the highest lane with any strobe set, the address rebuilt from that lane.
  Used by
  `pci_subsystem` and `irq_mmio_mux`.
- `axi4_width_32to128` (from jg86): 32-bit core AXI to the 128-bit fabric,
  placing write data in lane `addr[3:2]` and extracting the read lane.

## Memory and boot

**DRAM** is an inline BRAM model inside `soc_infra` (128-bit words, one
process for BRAM inference). Size: `G_DRAM_SIZE_KB` if non-zero, else
`G_DRAM_SIZE_MB`. Optional preload from `G_DRAM_HEX`. Reads support INCR
bursts; writes are single-beat with byte strobes. A simulation-only debug
read port (`dbg_dram_addr`/`dbg_dram_data`) exists between
`synthesis translate_off/on`.

**Boot ROM** (`boot_rom`): 64 KB at `0xFFFF_0000`, 128-bit AXI4 slave,
writes return SLVERR. Without a hex file it is filled with NOPs and
`JMP $` at offset `0xFFF0`. With `G_ENABLE_FLASH_XIP` set, `soc_infra`
replaces it with the flash repository's `qspi_xip` (SPI x1, read command
0x03, 64 KB window at flash offset 2 MB; `soc_infra` uses `qspi_pkg` in
either configuration); otherwise the SPI pins are driven
by the SoC control bit-bang register. `i686_soc_top` uses the boot ROM.

**Boot image**: `rtl/boot_code.asm` is real-mode code. The reset vector at
ROM offset `0xFFF0` jumps to `0xFF00`, which sets DS=0, writes the
signature `"i686"` to linear `0x1000` and halts. `make i686-soc-tests`
builds `work/boot/boot_code.hex` from it (`nasm -f bin`, then
`tools/asm2hex.py`: one 128-bit word per line, little-endian, a partial
last word padded with 0x90). `tb_i686_soc` (2 cores, 1 MB DRAM) loads that
file through `G_BOOT_HEX` and checks only that core 0 halts with its PC in
the boot ROM range; the other cores' PC and halted state are only reported.

**Core release**: `soc_ctrl_ncore` releases core 0 (BSP) at reset and holds
cores 1..N-1 until software clears their `CORE_CTRL` bits. The jg86 cores
reset with CS.base `0xFFFF0000`, CS `0xF000`, EIP `0xFFF0`.

## SoC control (`0xA000_0000`)

`soc_ctrl_ncore`, 128-bit AXI4 slave, single-beat. Only address bits 6:0
are decoded, so the block repeats every 128 bytes in its 64 KB window.
Reads return the 32-bit register replicated in all four lanes; writes take
`wdata(31:0)`.

| Offset | Name | Access | Description |
|---|---|---|---|
| 0x00 | SOC_ID | RO | `G_SOC_ID`; the i686 SoC uses `0x47363836` ("G686") |
| 0x04 | SOC_VERSION | RO | `0x00030000` as instantiated by `soc_infra` |
| 0x08 | CORE_CTRL | RW | Bit N = 1 holds core N in reset |
| 0x0C | CORE_STATUS | RO | Per-core halted |
| 0x10 | DOORBELL | W | Bit N pulses core N's doorbell for one cycle (self-clearing, reads 0) |
| 0x18 | UART_TX | WO | Byte to transmit (ignored while busy) |
| 0x1C | UART_STATUS | RO | Bit 0: TX busy |
| 0x20-0x2C | SCRATCH0-3 | RW | Scratch |
| 0x30 | GPIO_OUT | RW | Bits 7:0 drive `gpio_out` |
| 0x40 | SPI_OUT | RW | Bit-bang: bit 0 MOSI, bit 1 SCLK, bit 2 CS_N (reset 1) |
| 0x44 | SPI_IN | RO | Bit 0: MISO |

The UART is TX-only, 8N1 at `G_CLK_FREQ_HZ / 115200` clocks per bit
(115200 baud). The SPI bit-bang pins are active only when
`G_ENABLE_SPI` (i.e. without flash XIP).

## Cache coherency

The jg86 caches are write-through, so coherency only needs invalidation
(WT-SI). `snoop_ctrl`:

- Watches each core's AW handshake on the 32-bit side (before the width
  converter) and broadcasts an invalidate for that address to every other
  core. A core never snoops itself. The write itself is not delayed; the
  invalidate is posted.
- Per-target 4-entry FIFOs feed per-target output FSMs that hold
  `snoop_req`/`snoop_inv` until the core returns `snoop_ack`. A source is
  enqueued only when every other target's FIFO has room.
- CLFLUSH: a core's `clflush_req` is broadcast the same way (and has
  priority over AW captures); `clflush_ack` returns to the source after all
  other cores acknowledge. One CLFLUSH is in flight at a time.
- `snoop_drain_complete` is high when all FIFOs are empty and all output
  FSMs idle. With one core the block is a bypass.

Bus lock: while any core asserts `bus_lock_hold`, `i686_soc_top` masks
AWVALID/ARVALID of all other cores. After the lock drops, AWVALID/ARVALID of
every core (including the former holder) stay masked until
`snoop_drain_complete`, so other cores see the locked stores' invalidations
before they resume.

DMA writes from the PCI devices are not snooped.

## Interrupts

**LAPIC** (`lapic`, one per core, APIC ID = core index): ID, version,
TPR/APR/PPR, EOI, LDR/DFR, SVR, 256-bit ISR/TMR/IRR, ESR, ICR, the six LVT
entries and the timer (one-shot and periodic, `timer_tick` tied to `'1'`,
i.e. the system clock). A write to any offset without a write handler
(including offset 0 and the read-only registers such as ID, version, PPR,
ISR/TMR/IRR) is MSI delivery: when SVR enable is set, `wdata(7:0)` is set
in IRR.

**CPU MMIO path**: crossbar S4 → `irq_mmio_mux` (AXI4 to AXI4-Lite via
`axi4_to_axilite`, then sub-decode) → LAPIC (core chosen from AXI ID bits
1:0; in practice always LAPIC 0, see BUGS.md), IOAPIC or HPET; anything else returns DECERR. IOAPIC and HPET live in
the pc repository's `legacy_bridge`.

**MSI path**: `msi_router` takes four AXI4-Lite MSI sources with fixed
priority GPU > USB > Ethernet > IOAPIC, picks the target LAPIC from MSI
address bits 19:12 (physical destination only; out-of-range IDs go to
core 0), and forwards the write. A per-core mux in `i686_soc_top` merges
the MMIO and MSI paths into each LAPIC's single AXI4-Lite port; MMIO has
priority.

**IPIs**: an ICR write pulses `ipi_send`; the IPI router in `i686_soc_top`
delivers the vector to the LAPIC whose APIC ID matches the destination
(physical mode only).

**Per-core interrupt input**: core 0 receives LAPIC, 8259 PIC (from
`legacy_bridge`, also wired to LAPIC LINT0) and doorbell; other cores
receive LAPIC and doorbell. Vector priority is LAPIC, then PIC, then
`0xF0` for the doorbell. NMI is tied low.

The PCI devices' legacy INTx outputs (`gpu_irq`, `usb_irq`, `eth_irq`)
are exported by `soc_infra` but not connected in `i686_soc_top`.

**PLIC and CLINT** (`plic`, `clint`) are RISC-V interrupt controllers kept
here as standalone components (only `clint` has a testbench); no SoC in
this repository instantiates them. `plic` (generic defaults): 32 sources, one hart context,
priorities 0-7, claim/complete, MSI by write to `0x1000 + 4*source`.
`clint`: SiFive layout (MSIP at `0x0000 + 4*i`, MTIMECMP at
`0x4000 + 8*i`, MTIME at `0xBFF8`), MTIME increments every cycle.

## PCI subsystem and root complex

There is no real PCIe: no TLPs, LTSSM or PHY. `pci_subsystem` sits on
crossbar S3:

1. `axi4_to_axilite` converts the crossbar port to AXI4-Lite.
2. An arbiter merges that path with the CF8/CFC path from `pci_cf8cfc`
   (crossbar MMIO has priority) into `pcie_root_complex`.
3. `pcie_root_complex` sends ECAM addresses (its own window is 1 MB from
   `0x9000_0000`) to `ecam_decoder` and other
   addresses to the first enabled BAR that contains them (4 BARs: GPU BAR0,
   xHCI BAR0, Ethernet BAR0, Ethernet BAR2). An address that hits neither
   returns DECERR (reads return all ones).

**ECAM topology** (`ecam_decoder`, standard encoding: bus 27:20, device
19:15, function 14:12, register 11:0): bus 0 is the root complex and reads
as all ones; bus 1, function 0, devices 0-3 are:

| Device | Function | Config space | IDs |
|---|---|---|---|
| 0 | xHCI | `pci_cfg_msix` inside the root complex, BAR0 1 MB | 1234:0C03, class 0C0330 |
| 1 | GPU | inside `gpu_top` (gpu repo), BAR0 64 KB | from gpu |
| 2 | ISA bridge (PIIX4-style) | `pci_cfg_msix` inside the root complex, no BARs | 8086:7110, class 060100 |
| 3 | Ethernet | inside `eth_top` (eth repo), BAR0 + BAR2 64 KB each | from eth |

Unpopulated device numbers read as all ones. `pci_isa_bridge_pkg` holds
the ISA bridge's config constants for `tb_pci_isa_bridge_cfg`.

**CF8/CFC** (`pci_cf8cfc`): mechanism 1 on the BSP's I/O bus.
CONFIG_ADDRESS at 0xCF8; CONFIG_DATA at 0xCFC-0xCFF is translated to an
AXI4-Lite access at `ECAM_BASE + bus<<20 + dev<<15 + fn<<12 + reg` (writes
always use all four byte strobes), with `pio_ready` stalling the core until it completes. Accesses with the enable
bit clear do not reach ECAM.

**Devices**: `gpu_top` (one DMA master, MSI-X), `usb_top` (xHCI; UPP and
shovel DMA masters; USB FIFO and PIPE interfaces stubbed; MSI-X disabled
and bus mastering forced on), `eth_top` (`G_PHY_TYPE => "RGMII"`, PHY
inputs stubbed; BARs adapted to its register buses with `axil_to_regbus`
from common; one DMA master, MSI-X). All DMA masters reach DRAM through the
crossbar; all MSI writers go to `msi_router`.

## i686 SoC top (`i686_soc_top`)

Generics: `G_NUM_CORES` (1-4, default 2), `G_DRAM_SIZE_MB` (default 64),
`G_BOOT_HEX`, `G_DRAM_HEX`. Ports: clock, reset, `uart_tx` (SoC-control
UART), `uart_rx` (passed to `soc_infra`, which does not use it), per-core `dbg_pc`/`dbg_halted`, and `sim_done` (all
cores halted; `sim_pass` is tied low).

Integrated cores, all pinned submodules:

| Repository | What the SoC uses |
|---|---|
| jg86 | `cpu_core`, `axi4_width_32to128`, `pkg_types`, `jg86_axi4_pkg` |
| pc | `legacy_bridge` (PIT 8254, PIC 8259, RTC/CMOS, 16550 UART, PS/2, PM timer, IOAPIC, HPET), `io_port_pkg` |
| gpu | `gpu_top` |
| usb | `usb_top` (xHCI) |
| eth | `eth_top` |
| flash | `qspi_pkg` (always used by `soc_infra`), `qspi_xip` (instantiated only with `G_ENABLE_FLASH_XIP`) |
| common | AXI4/AXI4-Lite packages (incl. BAR decode helpers), `safe_numeric_pkg`, `pci_pkg`, `pci_cfg_msix`, `axil_to_regbus` |

I/O ports: only core 0 has an I/O bus. Ports 0xCF8 and 0xCFC-0xCFF go to
`pci_cf8cfc`; all others go to `legacy_bridge`. I/O reads on other cores
return `0xFF` immediately. The 16550's serial pins are left unconnected; the
SoC's `uart_tx` comes from the SoC-control UART.

`sources.mk` exports `SOC_RTL`, `SOC_PCI_PKGS`, `SOC_INFRA_PKG`,
`SOC_INFRA_RTL`, `SOC_INFRA_ALL`, `I686_SOC_PERIPH` and `I686_SOC_RTL` (which
includes jg86's `JG86_SOC_RTL`, the width converter); `soc_infra_pkg`
must be compiled before `SOC_RTL` because `irq_mmio_mux` uses it.

## Block briefs

| File | Brief |
|---|---|
| `soc_infra_pkg.vhd` | `MAX_CORES` = 4, memory-map and SoC-control constants, SoC IDs, AXI4-Lite array types, `addr_in_range`, `get_core_from_id` (AXI ID bits 1:0) |
| `soc_infra.vhd` | Crossbar, DRAM model, boot ROM or flash XIP, SoC control, optional PCI subsystem (`G_ENABLE_PCI`); exports S4, MSI masters, INTx and the CF8/CFC slave port |
| `axi4_xbar_pkg.vhd`, `axi4_xbar.vhd` | Crossbar types, priority arbitration function, crossbar entity (see Interconnect) |
| `snoop_ctrl.vhd` | Snoop-invalidate and CLFLUSH broadcast (see Cache coherency) |
| `soc_ctrl_ncore.vhd` | SoC control registers, TX UART, GPIO, SPI bit-bang |
| `boot_rom.vhd` | 64 KB ROM from a 128-bit-per-line hex file; read FSM IDLE → READ → DATA → WAIT |
| `boot_code.asm` | Real-mode boot test program (see Memory and boot) |
| `axi4_bram.vhd` | Generic AXI4 BRAM slave: single-beat, byte strobes, AW/W in any order, 1-cycle latency; component-tested, not instantiated by the SoC |
| `axi4_to_axilite.vhd` | AXI4 128-bit to AXI4-Lite 32-bit converter |
| `axil_addr_demux.vhd` | AXI4-Lite 1:2 demux on one address bit; component-tested, not instantiated |
| `axil_arbiter_2to1.vhd` | AXI4-Lite 2:1 arbiter, port A priority; component-tested, not instantiated |
| `pci_subsystem.vhd` | Converter, CF8/CFC arbiter, root complex, GPU/xHCI/Ethernet |
| `pcie_root_complex.vhd` | ECAM vs BAR routing, xHCI and ISA bridge config spaces, GPU/Ethernet config passthrough |
| `ecam_decoder.vhd`, `ecam_pkg.vhd` | ECAM field decode to per-device config buses (bus 1, devices 0..N-1) |
| `pci_cf8cfc.vhd` | PCI configuration mechanism 1 |
| `pci_isa_bridge_pkg.vhd` | ISA bridge config-space constants |
| `lapic.vhd` | Local APIC (see Interrupts) |
| `msi_router.vhd` | Fixed-priority MSI source arbiter, target by destination APIC ID |
| `irq_mmio_mux.vhd` | S4 sub-decoder to LAPIC/IOAPIC/HPET |
| `plic.vhd`, `clint.vhd` | RISC-V interrupt controllers, not instantiated; `clint` is component-tested, `plic` has no testbench |
| `i686_soc_top.vhd` | The i686 SoC (see above) |

Tests: `tests/vunit/` has component testbenches (`make check-soc`) for
`axi4_bram`, `axi4_to_axilite`, `axil_addr_demux`, `axil_arbiter_2to1`,
`clint`, `ecam_decoder`, `irq_mmio_mux`, `lapic`, `msi_router`,
`pci_cf8cfc` and the ISA bridge config space; the crossbar, `snoop_ctrl`,
`soc_ctrl_ncore`, `boot_rom`, `pcie_root_complex`, `plic` and `soc_infra`
have none. `tests/i686_soc/` has the integration testbench
(`make i686-soc-tests`; `make check` runs both).

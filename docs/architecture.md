<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# RTL Group: soc

> Note: written against the g6 monorepo. `spirit_soc_top` now lives in the
> spirit repository, `soc_top` no longer exists, and the 32-to-128-bit width
> converter is in jg86. See `sources.mk` for the current file list.

Shared SoC infrastructure supporting both CPU architectures (jg86 and spirit) in heterogeneous or homogeneous multi-core configurations. The centerpiece is an N-master AXI4 crossbar with priority-based arbitration and per-core transaction ID tracking. Cache coherency uses a write-through snoop-invalidate (WT-SI) protocol where the snoop controller broadcasts invalidations on cacheable writes. Includes CLINT timer for RISC-V mtime/mtimecmp, doorbell registers for inter-core IPI, boot ROM with i686 reset vector support, and width converters (32-bit jg86 → 128-bit fabric). PCIe root complex provides ECAM config space decoding, BAR-based MMIO routing, and MSI interrupt delivery via LAPIC (i686) or PLIC (RISC-V).

## Overview

| Property | Value |
|----------|-------|
| Group Root | `rtl/` |
| Language | VHDL-2008 |
| Top-Levels | `soc_top`, `i686_soc_top`, `spirit_soc_top` |
| Bus Protocol | AXI4 (128-bit data, 40-bit address) |
| Address Space | 40-bit physical |

### Memory Map

| Region | Start | End | Size | Purpose |
|--------|-------|-----|------|---------|
| DRAM | 0x00_0000_0000 | 0x00_7FFF_FFFF | 2GB | Main memory (BRAM model for sim) |
| PLIC | 0x00_0C00_0000 | 0x00_0FFF_FFFF | 64MB | RISC-V Platform-Level Interrupt Controller |
| GPU BAR0 | 0x00_8000_0000 | 0x00_80FF_FFFF | 16MB | GPU MMIO registers |
| xHCI BAR0 | 0x00_8100_0000 | 0x00_810F_FFFF | 1MB | USB 3.0 xHCI MMIO registers |
| ECAM | 0x00_9000_0000 | 0x00_901F_FFFF | 2MB | PCIe config space (Bus 0-1) |
| SoC Ctrl | 0x00_A000_0000 | 0x00_A000_FFFF | 64KB | Control registers, UART, CLINT |
| LAPIC | 0x00_FEE0_0000 | 0x00_FEE0_0FFF | 4KB | i686 Local APIC |
| Boot ROM | 0x00_FFFF_0000 | 0x00_FFFF_FFFF | 64KB | i686 reset vector (0xFFFFFFF0) |

### Shared RTL Dependencies

| Package | Location | Purpose |
|---------|----------|---------|
| `pkg_axi4` | common/rtl/ | AXI4-Full types (32-bit data) |
| `axi4_40addr_pkg` | common/rtl/ | AXI4 types (128-bit data, 40-bit addr) |
| `axi4lite_pkg` | common/rtl/ | AXI4-Lite types |
| `pkg_types` | jg86/rtl/ | i686 CPU types |
| `spirit_pkg_types` | spirit/rtl/ | RISC-V 64 CPU types |

## Major Blocks

| Block | Entity | Location | Domain | Interfaces | Notes |
|-------|--------|----------|--------|------------|-------|
| soc_infra_pkg | (package) | soc_infra_pkg.vhd | - | - | Memory map, core config constants |
| coherency_pkg | (package) | coherency_pkg.vhd | - | - | Cache coherency types (WT-SI protocol) |
| axi4_xbar_pkg | (package) | axi4_xbar_pkg.vhd | - | - | Crossbar types for 5M×5S |
| soc_top | `soc_top` | soc_top.vhd | clk | cpu_axi_*, uart, dbg_* | Heterogeneous i686+RISC-V SoC |
| i686_soc_top | `i686_soc_top` | i686_soc_top.vhd | clk | cpu_axi_*, uart, dbg_* | Homogeneous 1-4 core i686 SoC |
| spirit_soc_top | `spirit_soc_top` | spirit_soc_top.vhd | clk | cpu_axi_*, uart, dbg_* | Homogeneous 1-4 core RISC-V SoC |
| soc_infra | `soc_infra` | soc_infra.vhd | clk | cpu_axi_*, core_rst_n, doorbell, mtip | Shared N-core infrastructure |
| soc_ctrl | `soc_ctrl` | soc_ctrl.vhd | clk | axi_*, riscv_rst_n, doorbell_*, uart_tx | Heterogeneous SoC control |
| soc_ctrl_ncore | `soc_ctrl_ncore` | soc_ctrl_ncore.vhd | clk | axi_*, core_rst_n, doorbell, mtip | N-core control with CLINT |
| axi4_xbar_5m5s | `axi4_xbar_5m5s` | axi4_xbar_5m5s.vhd | clk | m0-m4_*, s0-s4_* | 5M×5S crossbar (heterogeneous) |
| axi4_xbar_2m3s | `axi4_xbar_2m3s` | axi4_xbar_2m3s.vhd | clk | m0/m1_*, s0/s1/s2_* | 2M×3S crossbar (legacy) |
| axi4_xbar_nmslave | `axi4_xbar_nmslave` | axi4_xbar_nmslave.vhd | clk | m_out/in[], s0/s1/s2_* | NM×3S crossbar (homogeneous) |
| axi4_width_32to128 | `axi4_width_32to128` | axi4_width_32to128.vhd | clk | m32_*, m128_* | i686 width upsizer (32→128-bit) |
| axi4_width_32to40 | `axi4_width_32to40` | axi4_width_32to40.vhd | clk | m32_*, m40_* | DMA address width extender (32→40-bit) |
| axi4_to_axilite | `axi4_to_axilite` | axi4_to_axilite.vhd | clk | axi4_*, axil_* | AXI4 (128-bit) → AXI4-Lite (32-bit) |
| boot_rom | `boot_rom` | boot_rom.vhd | clk | axi_* | 64KB ROM with hex init |
| axi4_bram | `axi4_bram` | axi4_bram.vhd | clk | axi_* | Generic AXI4 BRAM slave |
| snoop_ctrl | `snoop_ctrl` | snoop_ctrl.vhd | clk | wr_req_*, snoop_* | Cache coherency snoop controller |
| pcie_root_complex | `pcie_root_complex` | pcie_root_complex.vhd | clk | s_axi_*, gpu/xhci_axi_* | PCIe RC with ECAM and BAR routing |
| ecam_decoder | `ecam_decoder` | ecam_decoder.vhd | clk | cpu_*, gpu/xhci_cfg_* | PCIe ECAM config space decoder |
| io_pci_decoder | `io_pci_decoder` | io_pci_decoder.vhd | clk | io_*, ecam_* | i686 CF8/CFC I/O port decoder |
| lapic | `lapic` | lapic.vhd | clk | s_axi_*, cpu_intr, msi_* | Intel LAPIC interrupt controller |
| plic | `plic` | plic.vhd | clk | s_axi_*, irq_sources, hart_irq | RISC-V PLIC interrupt controller |
| irq_ctrl_router | `irq_ctrl_router` | irq_ctrl_router.vhd | clk | s_axi_*, lapic_*, plic_* | LAPIC/PLIC address demux |
| msi_router | `msi_router` | msi_router.vhd | clk | msi_in, lapic_out, plic_out | MSI write routing |
| msi_aggregator | `msi_aggregator` | msi_aggregator.vhd | clk | *_msi_*, cpu_irq | MSI interrupt aggregator |
| axi4lite_stub | `axi4lite_stub` | axi4lite_stub.vhd | clk | axi_* | 64KB AXI4-Lite scratchpad |

## Per-Block Briefs

### soc_infra_pkg (package)

Shared constants and types for homogeneous multi-core SoC configurations. Defines
memory map constants (DRAM_BASE, BOOTROM_BASE, SOC_CTRL_BASE), SoC control register
offsets (SOC_ID, CORE_CTRL, DOORBELL, UART_TX, SCRATCH), SoC ID values (G686, GRV4),
and helper functions for address range checking and core ID extraction from AXI IDs.
Maximum 4 cores supported.

### coherency_pkg (package)

Cache coherency infrastructure types for write-through with snoop invalidate (WT-SI)
protocol. Defines cache line states (INVALID, VALID, EXCLUSIVE, MODIFIED - latter two
reserved for future MESI), snoop commands (INV, RD_SHARED, RD_EXCL, WR_BACK), snoop
request/response records, and coherent memory request types. 32-byte cache line,
40-bit address, up to 8 coherent agents.

### axi4_xbar_pkg (package)

Types and constants for parameterized AXI4 crossbar. Defines master/slave port array
types, arbitration priority type, and address decode function signatures. Used by
`axi4_xbar_5m5s` for the 5-master 5-slave heterogeneous crossbar.

### soc_top (entity)

Heterogeneous dual-processor SoC integrating i686 (32-bit, via width converter) and
RISC-V (native 128-bit). Instantiates both CPUs, 5M×5S crossbar, boot ROM, SoC control,
inline DRAM (BRAM model), PCIe root complex, LAPIC, and PLIC. RISC-V held in reset
until released by i686 via SoC control. Generics for DRAM size, hex files, RISC-V
reset PC. Debug outputs for both CPUs' PC and halted status.

### i686_soc_top (entity)

Homogeneous 1-4 core i686 SoC. Generates N `cpu_core` instances with per-core width
converters (32→128-bit). Core 0 (BSP) boots first; others held in reset until released
via CORE_CTRL register. Uses `soc_infra` for shared infrastructure. Generics for core
count (1-4), DRAM size, hex files. Debug outputs for per-core PC and halted status.

### spirit_soc_top (entity)

Homogeneous 1-4 core RISC-V 64-bit SoC. Native 128-bit AXI interface (no width
conversion needed). Core 0 (BSP) boots first; others held in reset. Flat AXI signals
converted to records for crossbar. MSIP from doorbell, MTIP from CLINT timer. Generics
for core count, DRAM size, hex files, reset PC. Default reset PC: 0x2000 (DRAM).

### soc_infra (entity)

Shared infrastructure block for homogeneous multi-core SoCs. Instantiates N-master
crossbar (`axi4_xbar_nmslave`), boot ROM, N-core SoC control (`soc_ctrl_ncore`), and
inline DRAM (BRAM model). Provides: per-core reset outputs, doorbell inter-core IPI,
MTIP timer interrupts, UART, debug DRAM access. Used by both `i686_soc_top` and
`spirit_soc_top`.

### soc_ctrl (entity)

Heterogeneous SoC control module for i686 + RISC-V configuration. Memory-mapped at
0xA0000000. Registers: SOC_ID/VERSION (RO), RISCV_CTRL (reset control), RISCV_ENTRY
(40-bit entry point), DOORBELL (bidirectional IPI), UART_TX (8-bit), UART_STATUS,
SCRATCH0-3. UART FSM: 57600 baud @ 50MHz. AXI4 slave (128-bit data, single-beat).

### soc_ctrl_ncore (entity)

N-core SoC control with CLINT (Core-Local Interrupt Timer). CLINT at 0xA0004000:
MTIME (64-bit counter, increments every cycle), MTIMECMP per core (8 bytes each).
MTIP asserted when mtime >= mtimecmp. Additional registers: SOC_ID, SOC_VERSION,
CORE_CTRL (per-core reset bits), CORE_STATUS (halted), DOORBELL (per-core IPI),
UART_TX/STATUS, SCRATCH0-3. Core 0 released on system reset, others held.

### axi4_xbar_5m5s (entity)

Fixed 5-master × 5-slave AXI4 crossbar for heterogeneous SoC with PCIe peripherals.
Masters: M0 = i686, M1 = RISC-V, M2 = GPU DMA, M3 = xHCI UPP, M4 = xHCI Shovel.
Slaves: S0 = DRAM, S1 = Boot ROM, S2 = SoC Control, S3 = PCIe MMIO, S4 = IRQ Controllers.
Priority-based arbitration with configurable per-master priorities. Transaction ID
routing for responses. Single outstanding transaction per master.

### axi4_xbar_2m3s (entity)

Fixed 2-master × 3-slave AXI4 crossbar (legacy, for backwards compatibility). Masters:
M0 = i686 (priority 3), M1 = RISC-V (priority 2). Slaves: S0 = DRAM, S1 = Boot ROM,
S2 = SoC Control. Priority-based arbitration with round-robin tie-breaking.

### axi4_xbar_nmslave (entity)

Parameterized N-master × 3-slave AXI4 crossbar for homogeneous SoCs. Generics:
G_NUM_MASTERS (1-4), G_NUM_SLAVES (3). Uses `DEFAULT_CORE_PRIORITIES` from
`soc_infra_pkg` (Core 0 = highest). Arbitration function finds highest priority
requesting master with round-robin tie-breaking. Separate AR/AW grant tracking.
Transaction completion detected via rlast/bvalid handshakes.

### axi4_width_32to128 (entity)

Width converter for i686's 32-bit AXI4 interface to 128-bit crossbar. Also extends
32-bit addresses to 40-bit (zero-extension). Writes: place data in correct 32-bit
lane based on addr[3:2], generate appropriate 4-bit wstrb in 16-bit field. Reads:
latch lane selector on AR handshake, extract correct 32-bit lane from 128-bit rdata.
Pass-through for control signals (ID, burst, cache, etc.).

### axi4_width_32to40 (entity)

Address width extender for DMA masters (GPU, USB). Converts 32-bit master addresses
to 40-bit crossbar addresses via zero-extension. Data path unchanged (128-bit).
Used by peripheral DMA engines that have 32-bit address capabilities.

### axi4_to_axilite (entity)

Protocol converter from AXI4-Full (128-bit, burst capable) to AXI4-Lite (32-bit,
single-beat). Extracts 32-bit word from 128-bit data based on address[3:2]. Ignores
burst length. Used for LAPIC, PLIC, and PCIe RC which expect AXI4-Lite interfaces.

### boot_rom (entity)

64KB BRAM-based read-only memory. Memory-mapped at 0xFFFF0000 (i686 reset vector
0xFFFFFFF0 maps to offset 0xFFF0). Initialized with x86 NOPs (0x90) and default
reset vector (JMP $, FEEB at 0xFFF0). Optional hex file initialization via generic.
AXI4 slave: read returns 128-bit data in 1 cycle, writes return SLVERR. FSM states:
IDLE → READ → DATA → WAIT (hold until rready).

### axi4_bram (entity)

Generic AXI4-Full BRAM slave with byte enables. Single-port, 64KB default size.
Single-beat transactions only (asserts on burst length). Read priority over write.
Handles AW+W arriving in any order via wait states. Echo transaction IDs on responses.
1-cycle read/write latency. PSL assertions for AXI4 protocol compliance.

### snoop_ctrl (entity)

Cache coherency snoop controller for write-through invalidate protocol. On cacheable
write: broadcast SNOOP_INV to all caches except source, wait for ACKs, then complete
memory write. For LOCK: invalidate ALL caches including source. States: IDLE →
SNOOP_ISSUE → SNOOP_WAIT → DONE. Configurable number of agents (default 2). PSL
assertions verify no pending snoops in idle.

### pcie_root_complex (entity)

PCIe root complex providing ECAM config space access and BAR-based MMIO routing.
AXI4-Lite slave from crossbar S3. Address decode: 0x90000000 = ECAM → ecam_decoder,
0x80000000 = GPU BAR0, 0x81000000 = xHCI BAR0. Checks cmd_mem_en before routing BAR
access. Returns SLVERR if memory access disabled.

### ecam_decoder (entity)

PCIe Enhanced Configuration Access Mechanism decoder. ECAM region at 0x90000000
(2MB). Standard address format: [27:20] bus, [19:15] device, [14:12] function,
[11:0] register offset (4KB per function). Bus 0 = Root Complex (returns 0xFFFFFFFF).
Bus 1, Device 0 = xHCI. Bus 1, Device 1 = GPU. All others return 0xFFFFFFFF.

### io_pci_decoder (entity)

i686 I/O port to ECAM translation for legacy PCI config access. Decodes CF8h (Config
Address) and CFCh-CFFh (Config Data) ports. CF8h format: bit 31 = enable,
[23:16] = bus, [15:11] = device, [10:8] = function, [7:2] = register. Converts to
ECAM address and forwards to ecam_decoder.

### lapic (entity)

Intel Local APIC implementation for i686 interrupt delivery. Memory-mapped at
0xFEE00000 (4KB). Implements: LAPIC ID, Version, TPR/APR/PPR, EOI, LDR/DFR, SVR,
ISR/TMR/IRR (256-bit each), ESR, ICR, all 6 LVT entries, Timer with Initial/Current/
Divide registers. Supports one-shot and periodic timer modes. MSI delivery writes
to set IRR bits. EOI clears highest ISR bit.

### plic (entity)

RISC-V Platform-Level Interrupt Controller. Memory-mapped at 0x0C000000 (64MB
standard PLIC size). 32 interrupt sources, 1 hart context. Registers: Priority[0..31]
at 0x000000, Pending at 0x001000, Enable at 0x002000, Threshold at 0x200000,
Claim/Complete at 0x200004. MSI delivery via writes to 0x0C001000 + (source × 4)
sets pending[source].

### irq_ctrl_router (entity)

Address demultiplexer for IRQ controller access from crossbar S4. Routes AXI4-Lite
transactions based on address: 0xFEE0_xxxx → LAPIC, 0x0C00_xxxx → PLIC. Returns
DECERR for addresses outside both ranges.

### msi_router (entity)

Routes MSI AXI4-Lite write transactions to appropriate interrupt controller.
Address decode: 0xFEE0_xxxx → LAPIC (x86 MSI format), 0x0C00_xxxx → PLIC (sets
pending bit). Used by GPU and xHCI MSI engines.

### msi_aggregator (entity)

Message Signaled Interrupt aggregator. Collects MSI requests from GPU and xHCI.
Priority: GPU > xHCI. Pending bits latched on msi_request edge when msi_enable high.
FSM: IDLE → SEND_MSI → WAIT_ACK. Outputs: cpu_irq (OR of all pending), msi_valid/
msi_data (device ID + vector) for interrupt controller.

### axi4lite_stub (entity)

64KB AXI4-Lite scratchpad for MMIO port testing. Always responds OKAY (no DECERR).
Uses low address bits for array indexing. Handles AW+W in any order via wait states.
Byte enables supported. PSL assertions for protocol compliance.

## Navigation

| Purpose | File |
|---------|------|
| Top-level (heterogeneous) | soc_top.vhd |
| Top-level (i686 multi-core) | i686_soc_top.vhd |
| Top-level (RISC-V multi-core) | spirit_soc_top.vhd |
| Shared infrastructure | soc_infra.vhd |
| Memory map constants | soc_infra_pkg.vhd |
| Bus fabric (5M×5S) | axi4_xbar_5m5s.vhd, axi4_xbar_pkg.vhd |
| Bus fabric (NM×3S) | axi4_xbar_nmslave.vhd |
| Width converter | axi4_width_32to128.vhd, axi4_width_32to40.vhd |
| Protocol converter | axi4_to_axilite.vhd |
| SoC control (N-core) | soc_ctrl_ncore.vhd |
| Boot ROM | boot_rom.vhd |
| Cache coherency | coherency_pkg.vhd, snoop_ctrl.vhd |
| PCIe root complex | pcie_root_complex.vhd, ecam_decoder.vhd |
| i686 PCI I/O | io_pci_decoder.vhd |
| Interrupt controllers | lapic.vhd, plic.vhd, irq_ctrl_router.vhd |
| MSI routing | msi_router.vhd, msi_aggregator.vhd |

<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# CoreTensor SoC Architecture

> Note: written in the g6 monorepo. In the CoreTensor repositories this
> repository holds the i686 SoC; the RISC-V multi-core wrapper
> (`spirit_soc_top.vhd`) lives in the spirit repository and does not use
> `soc_infra`, and the heterogeneous `soc_top.vhd` described below no longer
> exists.

## Overview

The g6 monorepo provided two separate SoC designs:

1. **i686 SoC** - 32-bit multi-core i686 (`i686_soc_top.vhd`)
2. **RISC-V 64 SoC** - 64-bit multi-core RISC-V (`spirit_soc_top.vhd`)

Both SoCs reuse the same shared infrastructure code (`soc_infra.vhd`) for memory subsystem, interconnect, and control registers. This maximizes RTL reuse across the two independent designs.

Additionally, a **heterogeneous SoC** (`soc_top.vhd`) integrates both i686 and RISC-V cores with full PCIe peripheral infrastructure including LAPIC, PLIC, and MSI support.

---

## Shared Infrastructure (`soc_infra`)

Both homogeneous SoCs instantiate `soc_infra.vhd` with ISA-specific parameters.

### Components

**AXI4 Crossbar** (`axi4_xbar_nmslave.vhd`)
- N masters (1-4 cores) × 3 slaves
- Priority-based arbitration: Core 0 (BSP) highest
- Round-robin tie-breaking
- Address decode: DRAM, Boot ROM, SoC Control

**DRAM**
- BRAM model for simulation
- Configurable size via `G_DRAM_SIZE_MB`
- Hex file preload via `G_DRAM_HEX`
- 128-bit AXI4 interface

**Boot ROM** (`boot_rom.vhd`)
- 64KB, read-only
- Hex file load via `G_BOOT_HEX`

**SoC Control** (`soc_ctrl_ncore.vhd`)
- Per-core reset control
- Per-core halted status
- Inter-core doorbell
- Scratch registers (4 × 32-bit)
- UART TX (57600 baud @ 50MHz)
- CLINT registers (RISC-V timer)

---

## Memory Map

40-bit physical address space:

| Range | Size | Region |
|-------|------|--------|
| `0x00_0000_0000` - `0x00_7FFF_FFFF` | 2GB | DRAM |
| `0x00_0C00_0000` - `0x00_0FFF_FFFF` | 64MB | PLIC (RISC-V interrupt controller) |
| `0x00_8000_0000` - `0x00_80FF_FFFF` | 16MB | GPU BAR0 (MMIO registers) |
| `0x00_8100_0000` - `0x00_810F_FFFF` | 1MB | xHCI BAR0 (USB 3.0 MMIO) |
| `0x00_9000_0000` - `0x00_901F_FFFF` | 2MB | ECAM (PCIe config space) |
| `0x00_A000_0000` - `0x00_A000_FFFF` | 64KB | SoC Control |
| `0x00_A000_4000` - `0x00_A000_4FFF` | 4KB | CLINT (RISC-V timer) |
| `0x00_FEE0_0000` - `0x00_FEE0_0FFF` | 4KB | LAPIC (i686 interrupt controller) |
| `0x00_FFFF_0000` - `0x00_FFFF_FFFF` | 64KB | Boot ROM |

### SoC Control Registers

| Offset | Name | Access | Description |
|--------|------|--------|-------------|
| 0x00 | SOC_ID | RO | SoC identifier ("G686" or "GRV4") |
| 0x04 | SOC_VERSION | RO | Version (major.minor.patch) |
| 0x08 | CORE_CTRL | RW | Per-core reset (bit N=1 holds core N) |
| 0x0C | CORE_STATUS | RO | Per-core halted status |
| 0x10 | DOORBELL | RW | Inter-core interrupt (write triggers) |
| 0x18 | UART_TX | WO | UART transmit data |
| 0x1C | UART_STATUS | RO | Bit 0: TX busy |
| 0x20-0x2C | SCRATCH0-3 | RW | General-purpose scratch |

### CLINT Registers (base 0x4000)

| Offset | Name | Access | Description |
|--------|------|--------|-------------|
| 0x4000 | MTIME_LO | RW | Machine timer low 32 bits |
| 0x4004 | MTIME_HI | RW | Machine timer high 32 bits |
| 0x4008 | MTIMECMP0_LO | RW | Core 0 compare low |
| 0x400C | MTIMECMP0_HI | RW | Core 0 compare high |
| 0x4010+ | MTIMECMPn | RW | Core N compare (8 bytes/core) |

MTIME increments every clock cycle. MTIP asserts when `mtime >= mtimecmp[N]`.

---

## Multi-Core Architecture

### Core Configuration

- 1-4 cores (configurable via `G_NUM_CORES` generic)
- Core 0 is BSP (Bootstrap Processor)
- Maximum 4 cores per `MAX_CORES` constant

### BSP Release Model

On system reset:
1. Core 0 (BSP) released immediately
2. Cores 1..N-1 held in reset (`CORE_CTRL` bits set)
3. BSP initializes system, then clears `CORE_CTRL` bits to release secondaries

### Priority-Based Arbitration

Default priorities (BSP highest):
- Core 0: priority 4
- Core 1: priority 3
- Core 2: priority 2
- Core 3: priority 1

Crossbar grants higher-priority cores first, with round-robin tie-breaking.

---

## Cache Coherency

Protocol: **Write-through with snoop invalidation (WT-SI)**

### Design

- All stores write through to memory (no dirty lines)
- Snoop bus broadcasts writes to all caches
- Caches invalidate matching lines on foreign writes
- LOCK operations use AXI4 exclusive access + snoop invalidation

### Snoop Controller (`snoop_ctrl.vhd`)

On cacheable write:
1. Broadcast `SNOOP_INV` to all caches except source
2. Wait for all acknowledgments
3. Complete write to memory
4. Return response to source

On LOCK operation:
1. Broadcast `SNOOP_INV` to ALL caches (including source)
2. Perform exclusive access to memory
3. Return `exclusive_ok` on success

### Coherency Package (`coherency_pkg.vhd`)

- 32-byte cache line size
- Up to 8 coherent agents
- 40-bit physical address support
- States: INVALID, VALID (EXCLUSIVE/MODIFIED reserved for future MESI)

---

## Interrupt Controllers

### LAPIC (i686)

Intel Local APIC implementation for i686 interrupt delivery. Memory-mapped at `0xFEE00000` (4KB).

**Implemented Registers:**
| Offset | Register | Description |
|--------|----------|-------------|
| 0x020 | LAPIC ID | APIC ID (bits 27:24) |
| 0x030 | Version | Version, max LVT entry |
| 0x080 | TPR | Task Priority Register |
| 0x090 | APR | Arbitration Priority |
| 0x0A0 | PPR | Processor Priority |
| 0x0B0 | EOI | End of Interrupt (write clears highest ISR) |
| 0x0D0 | LDR | Logical Destination |
| 0x0E0 | DFR | Destination Format |
| 0x0F0 | SVR | Spurious Vector (bit 8 = enable) |
| 0x100-0x170 | ISR | In-Service Register (256 bits) |
| 0x180-0x1F0 | TMR | Trigger Mode Register (256 bits) |
| 0x200-0x270 | IRR | Interrupt Request Register (256 bits) |
| 0x280 | ESR | Error Status Register |
| 0x300 | ICR_LO | Interrupt Command (vector, mode) |
| 0x310 | ICR_HI | IPI destination APIC ID |
| 0x320-0x370 | LVT | 6 Local Vector Table entries |
| 0x380 | Timer Initial | Timer countdown value |
| 0x390 | Timer Current | Current timer count |
| 0x3E0 | Timer Divide | Timer clock divisor |

**Interrupt Delivery:**
1. External/MSI interrupt → set IRR bit
2. Priority check: vector[7:4] > PPR[7:4]
3. If accepted: clear IRR, set ISR, deliver to CPU
4. EOI write: clear highest ISR bit

**MSI Support:**
Write to `0xFEE00000` sets `IRR[data[7:0]]` with edge trigger mode.

### PLIC (RISC-V)

RISC-V Platform-Level Interrupt Controller. Memory-mapped at `0x0C000000` (64MB standard).

**Configuration:**
- 32 interrupt sources
- 1 hart context

**Register Map:**
| Offset | Register | Description |
|--------|----------|-------------|
| 0x000000-0x00007C | Priority[0..31] | Source priorities (0 = disabled) |
| 0x001000 | Pending | 32-bit pending bitmap |
| 0x002000 | Enable | Per-context enable mask |
| 0x200000 | Threshold | Context 0 priority threshold |
| 0x200004 | Claim/Complete | Read = claim, write = complete |

**Interrupt Flow:**
1. Source asserts → pending bit set
2. If priority > threshold and enabled → hart_irq asserted
3. Hart reads Claim → returns highest pending source, clears pending
4. Hart writes Complete → acknowledges interrupt

**MSI Support:**
Write to `0x0C001000 + (source × 4)` sets `pending[source]`.

---

## i686 SoC (`i686_soc_top.vhd`)

32-bit multi-core i686 SoC. Targets Pentium II as the base ISA with select modern extensions beyond strict Pentium II compatibility.

| Property | Value |
|----------|-------|
| Core count | 1-4 |
| Core data width | 32-bit (widened to 128-bit) |
| Reset vector | 0xFFFFFFF0 |
| SoC ID | "G686" (0x47363836) |

### Width Conversion

i686 cores use 32-bit AXI4. Width converter (`axi4_width_32to128`) adapts each core to the 128-bit infrastructure crossbar.

### Reset Vector

Intel-specification reset: `0xFFFFFFF0` = CS.base 0xFFFF0000 + EIP 0xFFF0

Boot ROM at `0x00_FFFF_0000` maps to this address.

### Interrupt Model

- **LAPIC**: Full Local APIC at 0xFEE00000 for vectored interrupts
- **Doorbell**: Legacy IPI via doorbell register (vector 0xF0)
- **MSI**: Peripherals write to LAPIC address to trigger interrupts

---

## RISC-V 64 SoC (`spirit_soc_top.vhd`)

64-bit multi-core RISC-V SoC.

| Property | Value |
|----------|-------|
| Core count | 1-4 |
| Core data width | Native 128-bit |
| Reset vector | Configurable (default 0x2000) |
| SoC ID | "GRV4" (0x47525634) |

### Native 128-bit AXI

RISC-V cores connect directly to infrastructure (no width conversion). AXI signals converted from flat ports to records for crossbar.

### Reset Vector

Configurable via `G_RESET_PC` generic. Default: 0x0000_0000_0000_2000 (DRAM).

### Virtual Memory

Sv39 paging support in core. 40-bit physical addresses.

### Interrupt Model

- **MSIP**: Software interrupt via doorbell register
- **MTIP**: Timer interrupt from CLINT (`mtime >= mtimecmp`)
- **MEIP**: External interrupt from PLIC (`hart_irq[0]`)
- **SEIP**: Supervisor external interrupt (directly wired or via PLIC)

---

## Heterogeneous SoC (`soc_top.vhd`)

Dual-processor SoC integrating both i686 and RISC-V with full peripheral infrastructure.

### Crossbar Configuration

5-master × 5-slave AXI4 crossbar (`axi4_xbar_5m5s`):

**Masters:**
| Port | Device | Priority |
|------|--------|----------|
| M0 | i686 CPU | 5 (highest) |
| M1 | RISC-V CPU | 4 |
| M2 | GPU DMA | 3 |
| M3 | xHCI UPP | 2 |
| M4 | xHCI Shovel | 1 |

**Slaves:**
| Port | Region | Address Range |
|------|--------|---------------|
| S0 | DRAM | 0x00000000 - 0x7FFFFFFF |
| S1 | Boot ROM | 0xFFFF0000 - 0xFFFFFFFF |
| S2 | SoC Control | 0xA0000000 - 0xA000FFFF |
| S3 | PCIe MMIO | 0x80000000 - 0x91FFFFFF |
| S4 | IRQ Controllers | LAPIC + PLIC |

### PCIe Infrastructure

PCI-compatible peripheral access (NOT real PCIe - no TLPs or physical layer):

- **ECAM** at 0x90000000: Standard config space encoding
- **BAR routing**: GPU @ 0x80000000, xHCI @ 0x81000000
- **MSI delivery**: Peripherals write to LAPIC/PLIC addresses

---

## Future Work

### Peripheral Integration

Additional peripheral RTL exists in `rtl/` but is not yet connected:
- `uart_16550.vhd` - Full 16550 UART
- `pic_8259.vhd` - Legacy 8259 PIC
- `pit_8254.vhd` - Programmable interval timer

These may be integrated as additional crossbar slaves or through a peripheral bridge in future phases.

---

*Last updated: 2026-02-05*

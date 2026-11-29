-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor SoC Infrastructure Package
-- VHDL-2008
--
-- Shared types and constants for homogeneous multi-core SoC configurations.
-- Used by both i686_soc_top and spirit_soc_top.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi4lite_pkg.all;
use work.safe_numeric_pkg.all;

package soc_infra_pkg is

    ---------------------------------------------------------------------------
    -- Core Configuration Constants
    ---------------------------------------------------------------------------
    constant MAX_CORES : natural := 4;  -- Maximum supported cores per SoC

    ---------------------------------------------------------------------------
    -- Memory Map Constants (64-bit physical address space)
    ---------------------------------------------------------------------------
    -- DRAM: 0x00_0000_0000 - 0x00_7FFF_FFFF (2GB, but smaller for simulation)
    constant DRAM_BASE      : std_logic_vector(63 downto 0) := x"0000000000000000";
    -- DRAM_SIZE defined as std_logic_vector to avoid natural overflow
    constant DRAM_SIZE_BYTES : positive := 1024 * 1024 * 1024;  -- 1GB for natural range

    -- Boot ROM: 0x00_FFFF_0000 - 0x00_FFFF_FFFF (64KB)
    constant BOOTROM_BASE   : std_logic_vector(63 downto 0) := x"00000000FFFF0000";
    constant BOOTROM_SIZE   : natural := 65536;  -- 64KB

    -- SoC Control: 0x00_A000_0000 - 0x00_A000_FFFF (64KB)
    constant SOC_CTRL_BASE  : std_logic_vector(63 downto 0) := x"00000000A0000000";
    constant SOC_CTRL_SIZE  : natural := 65536;  -- 64KB

    ---------------------------------------------------------------------------
    -- PCIe Memory Regions
    ---------------------------------------------------------------------------
    -- PCIe MMIO: 0x00_8000_0000 - 0x00_91FF_FFFF (~290MB total)
    -- Sub-regions handled by pcie_root_complex:
    --   0x8000_0000 - 0x80FF_FFFF : GPU BAR0 (16MB)
    --   0x8100_0000 - 0x810F_FFFF : xHCI BAR0 (1MB)
    --   0x9000_0000 - 0x900F_FFFF : ECAM config space (1MB)
    constant PCIE_BASE      : std_logic_vector(63 downto 0) := x"0000000080000000";
    constant PCIE_SIZE_LOG2 : natural := 29;  -- 512MB covers 0x80-0x9F

    constant GPU_BAR0_BASE  : std_logic_vector(63 downto 0) := x"0000000080000000";
    constant GPU_BAR0_SIZE  : natural := 16#1000000#;  -- 16MB

    constant XHCI_BAR0_BASE : std_logic_vector(63 downto 0) := x"0000000081000000";
    constant XHCI_BAR0_SIZE : natural := 16#100000#;   -- 1MB

    constant ECAM_BASE      : std_logic_vector(63 downto 0) := x"0000000090000000";
    constant ECAM_SIZE      : natural := 16#100000#;   -- 1MB

    ---------------------------------------------------------------------------
    -- Interrupt Controller Memory Regions
    ---------------------------------------------------------------------------
    -- LAPIC: 0x00_FEE0_0000 - 0x00_FEE0_0FFF (4KB, i686 only)
    constant LAPIC_BASE     : std_logic_vector(63 downto 0) := x"00000000FEE00000";
    constant LAPIC_SIZE     : natural := 4096;  -- 4KB

    -- IOAPIC: 0x00_FEC0_0000 - 0x00_FEC0_0FFF (4KB, i686 only)
    constant IOAPIC_BASE    : std_logic_vector(63 downto 0) := x"00000000FEC00000";
    constant IOAPIC_SIZE    : natural := 4096;  -- 4KB

    -- HPET: 0x00_FED0_0000 - 0x00_FED0_03FF (1KB, i686 only)
    constant HPET_BASE      : std_logic_vector(63 downto 0) := x"00000000FED00000";
    constant HPET_SIZE      : natural := 1024;  -- 1KB

    -- PLIC: 0x00_0C00_0000 - 0x00_0FFF_FFFF (64MB, RISC-V only)
    constant PLIC_BASE      : std_logic_vector(63 downto 0) := x"000000000C000000";
    constant PLIC_SIZE_LOG2 : natural := 26;  -- 64MB

    -- CLINT: 0x00_0200_0000 - 0x00_0200_FFFF (64KB, RISC-V SiFive standard)
    constant CLINT_BASE     : std_logic_vector(63 downto 0) := x"0000000002000000";
    constant CLINT_SIZE     : natural := 65536;  -- 64KB

    ---------------------------------------------------------------------------
    -- SOC Control Register Map (offsets from SOC_CTRL_BASE)
    ---------------------------------------------------------------------------
    constant REG_SOC_ID       : natural := 16#00#;  -- RO: SoC ID ("G6xx")
    constant REG_SOC_VERSION  : natural := 16#04#;  -- RO: Version
    constant REG_CORE_CTRL    : natural := 16#08#;  -- RW: Core reset control
    constant REG_CORE_STATUS  : natural := 16#0C#;  -- RO: Core halted status
    constant REG_DOORBELL     : natural := 16#10#;  -- RW: Inter-core doorbell
    constant REG_UART_TX      : natural := 16#18#;  -- WO: UART transmit
    constant REG_UART_STATUS  : natural := 16#1C#;  -- RO: UART busy
    constant REG_SCRATCH0     : natural := 16#20#;  -- RW: Scratch registers
    constant REG_SCRATCH1     : natural := 16#24#;
    constant REG_SCRATCH2     : natural := 16#28#;
    constant REG_SCRATCH3     : natural := 16#2C#;

    ---------------------------------------------------------------------------
    -- SoC ID Constants
    ---------------------------------------------------------------------------
    constant SOC_ID_I686   : std_logic_vector(31 downto 0) := x"47363836";  -- "G686"
    constant SOC_ID_RISCV  : std_logic_vector(31 downto 0) := x"47525634";  -- "GRV4" (64-bit RV)

    ---------------------------------------------------------------------------
    -- Shared Array Types
    ---------------------------------------------------------------------------
    type word32_array_t is array (natural range <>) of std_logic_vector(31 downto 0);
    type core_priority_array_t is array (natural range <>) of natural range 0 to 7;

    ---------------------------------------------------------------------------
    -- AXI4-Lite Array Types (for multi-target muxes)
    ---------------------------------------------------------------------------
    type axil_slave_in_array_t  is array (natural range <>) of axi4lite_slave_in_t;
    type axil_slave_out_array_t is array (natural range <>) of axi4lite_slave_out_t;
    type axil_master_out_array_t is array (natural range <>) of axi4lite_master_out_t;

    ---------------------------------------------------------------------------
    -- Default Core Priorities (Core 0 = BSP, highest priority)
    ---------------------------------------------------------------------------
    constant DEFAULT_CORE_PRIORITIES : core_priority_array_t(0 to MAX_CORES-1) :=
        (0 => 4, 1 => 3, 2 => 2, 3 => 1);  -- BSP highest, descending

    ---------------------------------------------------------------------------
    -- Helper Functions
    ---------------------------------------------------------------------------

    -- Check if an address falls within a memory region
    function addr_in_range(
        addr      : std_logic_vector(63 downto 0);
        base      : std_logic_vector(63 downto 0);
        size_log2 : natural  -- log2 of size (e.g., 16 for 64KB)
    ) return boolean;

    -- Get core index from AXI ID (for response routing)
    function get_core_from_id(
        axi_id    : std_logic_vector(3 downto 0);
        num_cores : natural
    ) return natural;

end package soc_infra_pkg;

package body soc_infra_pkg is

    function addr_in_range(
        addr      : std_logic_vector(63 downto 0);
        base      : std_logic_vector(63 downto 0);
        size_log2 : natural
    ) return boolean is
        variable mask : std_logic_vector(63 downto 0);
    begin
        -- Create mask for upper address bits
        mask := (others => '0');
        for i in size_log2 to 63 loop
            mask(i) := '1';
        end loop;

        return (addr and mask) = (base and mask);
    end function;

    function get_core_from_id(
        axi_id    : std_logic_vector(3 downto 0);
        num_cores : natural
    ) return natural is
        variable core_idx : natural;
    begin
        core_idx := safe_to_nat(unsigned(axi_id(1 downto 0)));
        if core_idx >= num_cores then
            core_idx := 0;
        end if;
        return core_idx;
    end function;

end package body soc_infra_pkg;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: pci_isa_bridge_pkg.vhd
-- Standard: VHDL-2008
-- PCI configuration constants for ISA bridge (PIIX4-style southbridge)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package pci_isa_bridge_pkg is
    -- Vendor/Device IDs (Intel PIIX4 ISA bridge for Linux compatibility)
    constant ISA_VENDOR_ID      : std_logic_vector(15 downto 0) := x"8086";
    constant ISA_DEVICE_ID      : std_logic_vector(15 downto 0) := x"7110";

    -- Subsystem IDs
    constant ISA_SUBSYS_VENDOR  : std_logic_vector(15 downto 0) := x"8086";
    constant ISA_SUBSYS_ID      : std_logic_vector(15 downto 0) := x"7110";

    -- PCI class code for ISA bridge: 0x060100
    -- Class 0x06 = Bridge Device
    -- Subclass 0x01 = ISA Bridge
    -- Prog IF 0x00
    constant ISA_CLASS_CODE     : std_logic_vector(23 downto 0) := x"060100";
    constant ISA_REV_ID         : std_logic_vector(7 downto 0)  := x"01";

    -- Header type (Type 0 endpoint)
    constant ISA_HEADER_TYPE    : std_logic_vector(7 downto 0)  := x"00";

    -- No BARs (fixed I/O decode + fixed MMIO at FEC00000/FED00000)
    -- No MSI (legacy device)
    -- No capability pointer

    -- Config space offsets (byte addresses)
    constant ISA_CFG_VENDOR_DEVICE   : natural := 16#00#;
    constant ISA_CFG_COMMAND_STATUS  : natural := 16#04#;
    constant ISA_CFG_REV_CLASS       : natural := 16#08#;
    constant ISA_CFG_CACHE_LAT_HDR   : natural := 16#0C#;
    constant ISA_CFG_BAR0            : natural := 16#10#;
    constant ISA_CFG_BAR1            : natural := 16#14#;
    constant ISA_CFG_BAR2            : natural := 16#18#;
    constant ISA_CFG_BAR3            : natural := 16#1C#;
    constant ISA_CFG_BAR4            : natural := 16#20#;
    constant ISA_CFG_BAR5            : natural := 16#24#;
    constant ISA_CFG_SUBSYS_IDS      : natural := 16#2C#;
    constant ISA_CFG_CAP_PTR         : natural := 16#34#;
    constant ISA_CFG_INT_LINE_PIN    : natural := 16#3C#;

    -- Command register bits
    constant ISA_CMD_IO_EN           : natural := 0;
    constant ISA_CMD_MEM_EN          : natural := 1;
    constant ISA_CMD_BUS_MASTER      : natural := 2;
    constant ISA_CMD_INTX_DISABLE    : natural := 10;

    -- Status register bits
    constant ISA_STATUS_CAP_LIST     : natural := 4;

end package pci_isa_bridge_pkg;

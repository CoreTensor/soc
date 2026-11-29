-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: tb_pci_isa_bridge_cfg.vhd
-- Standard: VHDL-2008
-- Testbench for ISA bridge PCI configuration space

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.pci_isa_bridge_pkg.all;

entity tb_pci_isa_bridge_cfg is
end entity tb_pci_isa_bridge_cfg;

architecture sim of tb_pci_isa_bridge_cfg is
    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal cfg_addr  : std_logic_vector(7 downto 0) := (others => '0');
    signal cfg_wen   : std_logic := '0';
    signal cfg_wdata : std_logic_vector(31 downto 0) := (others => '0');
    signal cfg_be    : std_logic_vector(3 downto 0) := "0000";
    signal cfg_rdata : std_logic_vector(31 downto 0);

    signal cmd_mem_en    : std_logic;
    signal cmd_bus_master: std_logic;
    signal intx_disable  : std_logic;

    constant CLK_PERIOD : time := 10 ns;

    constant VENDOR_DEVICE_EXPECTED : std_logic_vector(31 downto 0) := ISA_DEVICE_ID & ISA_VENDOR_ID;
    constant CLASS_REV_EXPECTED     : std_logic_vector(31 downto 0) := ISA_CLASS_CODE & ISA_REV_ID;

    signal read_result : std_logic_vector(31 downto 0);

    procedure wait_cycles(n : integer) is
    begin
        for i in 1 to n loop
            wait until rising_edge(clk);
        end loop;
    end procedure;

    procedure cfg_write_op(
        signal addr  : out std_logic_vector(7 downto 0);
        signal wdata : out std_logic_vector(31 downto 0);
        signal be    : out std_logic_vector(3 downto 0);
        signal wen   : out std_logic;
        offset : natural;
        data   : std_logic_vector(31 downto 0);
        strobe : std_logic_vector(3 downto 0)
    ) is
    begin
        addr <= std_logic_vector(to_unsigned(offset, 8));
        wdata <= data;
        be <= strobe;
        wen <= '1';
        wait until rising_edge(clk);
        wen <= '0';
        wait until rising_edge(clk);
    end procedure;

    procedure cfg_read_op(
        signal addr  : out std_logic_vector(7 downto 0);
        signal rdata : in  std_logic_vector(31 downto 0);
        offset : natural;
        signal result : out std_logic_vector(31 downto 0)
    ) is
    begin
        addr <= std_logic_vector(to_unsigned(offset, 8));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        result <= rdata;
    end procedure;

begin
    clk <= not clk after CLK_PERIOD / 2;

    dut : entity work.pci_cfg_msix
        generic map (
            G_VENDOR_ID     => x"8086",
            G_DEVICE_ID     => x"7110",
            G_REVISION      => x"01",
            G_CLASS_CODE    => x"060100",
            G_SUBSYS_VENDOR => x"8086",
            G_SUBSYS_ID     => x"7110"
        )
        port map (
            clk            => clk,
            rst            => rst,
            cfg_addr       => cfg_addr,
            cfg_wdata      => cfg_wdata,
            cfg_wen        => cfg_wen,
            cfg_ren        => '1',
            cfg_be         => cfg_be,
            cfg_rdata      => cfg_rdata,
            bar0_base      => open,
            bar0_enabled   => open,
            bar2_base      => open,
            bar2_enabled   => open,
            cmd_mem_en     => cmd_mem_en,
            bus_master_en  => cmd_bus_master,
            intx_disable   => intx_disable,
            msix_enable    => open,
            msix_func_mask => open,
            irq_pending    => '0'
        );

    stim : process
    begin
        rst <= '1';
        wait_cycles(2);
        rst <= '0';
        wait_cycles(2);

        -- Test 1: Vendor/Device ID
        report "Test 1: Read Vendor/Device ID";
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_VENDOR_DEVICE, read_result);
        wait_cycles(1);
        assert read_result = VENDOR_DEVICE_EXPECTED
            report "FAIL: Expected " & to_hstring(VENDOR_DEVICE_EXPECTED) &
                   " got " & to_hstring(read_result) severity failure;

        -- Test 2: Class Code / Revision
        report "Test 2: Read Class/Revision";
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_REV_CLASS, read_result);
        wait_cycles(1);
        assert read_result = CLASS_REV_EXPECTED
            report "FAIL: Expected " & to_hstring(CLASS_REV_EXPECTED) &
                   " got " & to_hstring(read_result) severity failure;

        -- Test 3: Header Type
        report "Test 3: Read Header Type";
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_CACHE_LAT_HDR, read_result);
        wait_cycles(1);
        assert read_result(23 downto 16) = ISA_HEADER_TYPE
            report "FAIL: Header type should be 0x00" severity failure;

        -- Test 4: Command register write/read
        report "Test 4: Write/read Command register";
        cfg_write_op(cfg_addr, cfg_wdata, cfg_be, cfg_wen,
                     ISA_CFG_COMMAND_STATUS, x"00000007", "0011");
        wait_cycles(1);
        -- cmd_io_en checked via command register readback (bit 0)
        assert cmd_mem_en = '1'
            report "FAIL: Memory enable should be set" severity failure;
        assert cmd_bus_master = '1'
            report "FAIL: Bus master should be set" severity failure;

        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_COMMAND_STATUS, read_result);
        wait_cycles(1);
        assert read_result(15 downto 0) = x"0007"
            report "FAIL: Command should be 0x0007, got " &
                   to_hstring(read_result(15 downto 0)) severity failure;

        -- Test 5: BARs all return 0
        report "Test 5: BARs return 0";
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_BAR0, read_result);
        wait_cycles(1);
        assert read_result = x"00000000"
            report "FAIL: BAR0 should be 0" severity failure;

        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_BAR1, read_result);
        wait_cycles(1);
        assert read_result = x"00000000"
            report "FAIL: BAR1 should be 0" severity failure;

        -- Test 6: Capability pointer = 0 (no capabilities)
        report "Test 6: Capability pointer";
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_CAP_PTR, read_result);
        wait_cycles(1);
        assert read_result = x"00000000"
            report "FAIL: Cap ptr should be 0" severity failure;

        -- Test 7: Interrupt Line/Pin
        report "Test 7: Interrupt Line/Pin";
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_INT_LINE_PIN, read_result);
        wait_cycles(1);
        assert read_result(7 downto 0) = x"00"
            report "FAIL: Int line should be 0x00" severity failure;
        assert read_result(15 downto 8) = x"01"
            report "FAIL: Int pin should be INTA# (0x01)" severity failure;

        -- Write interrupt line
        cfg_write_op(cfg_addr, cfg_wdata, cfg_be, cfg_wen,
                     ISA_CFG_INT_LINE_PIN, x"0000000B", "0001");
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_INT_LINE_PIN, read_result);
        wait_cycles(1);
        assert read_result(7 downto 0) = x"0B"
            report "FAIL: Int line should be 0x0B" severity failure;

        -- Test 8: Subsystem IDs
        report "Test 8: Subsystem IDs";
        cfg_read_op(cfg_addr, cfg_rdata, ISA_CFG_SUBSYS_IDS, read_result);
        wait_cycles(1);
        assert read_result(15 downto 0) = ISA_SUBSYS_VENDOR
            report "FAIL: Subsystem vendor mismatch" severity failure;
        assert read_result(31 downto 16) = ISA_SUBSYS_ID
            report "FAIL: Subsystem ID mismatch" severity failure;

        -- Test 9: INTx Disable
        report "Test 9: INTx Disable";
        assert intx_disable = '0'
            report "FAIL: INTx disable should be clear initially" severity failure;
        cfg_write_op(cfg_addr, cfg_wdata, cfg_be, cfg_wen,
                     ISA_CFG_COMMAND_STATUS, x"00000407", "0011");
        wait_cycles(1);
        assert intx_disable = '1'
            report "FAIL: INTx disable should be set" severity failure;

        report "=== ALL PCI ISA BRIDGE CFG TESTS PASSED ===" severity note;
        wait for 1 ns;
        std.env.stop(0);
    end process;

end architecture sim;

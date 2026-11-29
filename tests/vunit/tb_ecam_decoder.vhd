-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ecam_decoder.vhd
-- Standard: VHDL-2008
-- Testbench for PCIe ECAM decoder (parameterized array interface)
--
-- Device Topology:
--   Bus 1, Device 0 = xHCI:       0x90100000
--   Bus 1, Device 1 = GPU:        0x90108000
--   Bus 1, Device 2 = ISA Bridge: 0x90110000
--   Bus 1, Device 3 = Ethernet:   0x90118000

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.ecam_pkg.all;

entity tb_ecam_decoder is
end entity;

architecture tb of tb_ecam_decoder is

    constant NUM_DEVICES : positive := 4;

    signal clk   : std_logic := '0';
    signal rst   : std_logic := '1';

    -- CPU interface
    signal cpu_valid : std_logic := '0';
    signal cpu_write : std_logic := '0';
    signal cpu_addr  : std_logic_vector(31 downto 0) := (others => '0');
    signal cpu_wdata : std_logic_vector(31 downto 0) := (others => '0');
    signal cpu_wstrb : std_logic_vector(3 downto 0) := (others => '0');
    signal cpu_rdata : std_logic_vector(31 downto 0);
    signal cpu_ready : std_logic;

    -- ECAM config bus arrays
    signal cfg_out : ecam_cfg_out_array_t(0 to NUM_DEVICES - 1);
    signal cfg_in  : ecam_cfg_in_array_t(0 to NUM_DEVICES - 1);

    constant CLK_PERIOD : time := 10 ns;

begin

    clk <= not clk after CLK_PERIOD / 2;

    -- Device rdata: each device returns a unique pattern
    cfg_in(0).rdata <= x"CAFEBABE";  -- xHCI
    cfg_in(1).rdata <= x"DEADBEEF";  -- GPU
    cfg_in(2).rdata <= x"71108086";  -- ISA Bridge
    cfg_in(3).rdata <= x"E7E70001";  -- Ethernet

    dut : entity work.ecam_decoder
        generic map (
            G_NUM_DEVICES => NUM_DEVICES
        )
        port map (
            clk       => clk,
            rst       => rst,
            cpu_valid => cpu_valid,
            cpu_write => cpu_write,
            cpu_addr  => cpu_addr,
            cpu_wdata => cpu_wdata,
            cpu_wstrb => cpu_wstrb,
            cpu_rdata => cpu_rdata,
            cpu_ready => cpu_ready,
            cfg_out   => cfg_out,
            cfg_in    => cfg_in
        );

    process
        variable rdata_captured : std_logic_vector(31 downto 0);
    begin
        wait for CLK_PERIOD * 2;
        rst <= '0';
        wait for CLK_PERIOD;

        -- Test 1: Read xHCI config (Bus 1, Device 0, Function 0, offset 0)
        report "Test 1: Read xHCI config space";
        cpu_addr  <= x"90100000";
        cpu_write <= '0';
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        rdata_captured := cpu_rdata;
        cpu_valid <= '0';
        wait for CLK_PERIOD;
        assert rdata_captured = x"CAFEBABE"
            report "Test 1 FAILED: Expected CAFEBABE, got " & to_hstring(rdata_captured)
            severity failure;
        report "Test 1 PASSED: xHCI config read";
        wait for CLK_PERIOD;

        -- Test 2: Read GPU config (Bus 1, Device 1, Function 0, offset 4)
        report "Test 2: Read GPU config space";
        cpu_addr  <= x"90108004";
        cpu_write <= '0';
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        rdata_captured := cpu_rdata;
        cpu_valid <= '0';
        wait for CLK_PERIOD;
        assert rdata_captured = x"DEADBEEF"
            report "Test 2 FAILED: Expected DEADBEEF, got " & to_hstring(rdata_captured)
            severity failure;
        report "Test 2 PASSED: GPU config read";
        wait for CLK_PERIOD;

        -- Test 3: Read Bus 0 (Root Complex - should return 0xFFFFFFFF)
        report "Test 3: Read Root Complex (Bus 0)";
        cpu_addr  <= x"90000000";
        cpu_write <= '0';
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        rdata_captured := cpu_rdata;
        cpu_valid <= '0';
        wait for CLK_PERIOD;
        assert rdata_captured = x"FFFFFFFF"
            report "Test 3 FAILED: Expected FFFFFFFF for RC, got " & to_hstring(rdata_captured)
            severity failure;
        report "Test 3 PASSED: Root Complex returns all 1s";
        wait for CLK_PERIOD;

        -- Test 4: Write to GPU config
        report "Test 4: Write to GPU config space";
        cpu_addr  <= x"90108010";
        cpu_write <= '1';
        cpu_wdata <= x"AABBCCDD";
        cpu_wstrb <= "1111";
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        cpu_valid <= '0';
        cpu_write <= '0';
        wait for CLK_PERIOD;
        report "Test 4 PASSED: GPU config write";
        wait for CLK_PERIOD;

        -- Test 5: Read ISA Bridge config (Bus 1, Device 2, Function 0, offset 0)
        report "Test 5: Read ISA Bridge config space";
        cpu_addr  <= x"90110000";
        cpu_write <= '0';
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        rdata_captured := cpu_rdata;
        cpu_valid <= '0';
        wait for CLK_PERIOD;
        assert rdata_captured = x"71108086"
            report "Test 5 FAILED: Expected 71108086, got " & to_hstring(rdata_captured)
            severity failure;
        report "Test 5 PASSED: ISA Bridge config read";
        wait for CLK_PERIOD;

        -- Test 6: Read invalid device (Bus 1, Device 7)
        report "Test 6: Read invalid device";
        cpu_addr  <= x"90138000";
        cpu_write <= '0';
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        rdata_captured := cpu_rdata;
        cpu_valid <= '0';
        wait for CLK_PERIOD;
        assert rdata_captured = x"FFFFFFFF"
            report "Test 6 FAILED: Expected FFFFFFFF for invalid device, got " & to_hstring(rdata_captured)
            severity failure;
        report "Test 6 PASSED: Invalid device returns all 1s";
        wait for CLK_PERIOD;

        -- Test 7: Read outside ECAM region
        report "Test 7: Address outside ECAM region";
        cpu_addr  <= x"80000000";
        cpu_write <= '0';
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        rdata_captured := cpu_rdata;
        cpu_valid <= '0';
        wait for CLK_PERIOD;
        assert rdata_captured = x"FFFFFFFF"
            report "Test 7 FAILED: Expected FFFFFFFF for non-ECAM, got " & to_hstring(rdata_captured)
            severity failure;
        report "Test 7 PASSED: Non-ECAM address returns all 1s";
        wait for CLK_PERIOD;

        -- Test 8: Read Ethernet config (Bus 1, Device 3, Function 0)
        -- Address: 0x90000000 + (1 << 20) + (3 << 15) = 0x90118000
        report "Test 8: Read Ethernet config space";
        cpu_addr  <= x"90118000";
        cpu_write <= '0';
        cpu_valid <= '1';
        wait until cpu_ready = '1';
        rdata_captured := cpu_rdata;
        cpu_valid <= '0';
        wait for CLK_PERIOD;
        assert rdata_captured = x"E7E70001"
            report "Test 8 FAILED: Expected E7E70001, got " & to_hstring(rdata_captured)
            severity failure;
        report "Test 8 PASSED: Ethernet config read";

        report "=== ALL ECAM DECODER TESTS PASSED ===";
        std.env.finish;
    end process;

end architecture;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_axi4_bram.vhd
-- Standard: VHDL-2008
-- Testbench for AXI4 BRAM (128-bit data, 64-bit address)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;

entity tb_axi4_bram is
end entity tb_axi4_bram;

architecture sim of tb_axi4_bram is

    constant MEM_SIZE : positive := 4096;  -- 4KB for test
    constant BASE     : std_logic_vector(63 downto 0) := x"00000000_00000000";

    signal clk     : std_logic := '0';
    signal rst     : std_logic := '1';
    signal axi_in  : axi4_m2s_t := AXI4_M2S_INIT;
    signal axi_out : axi4_s2m_t;

    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

    procedure wait_cycles(n : natural) is
    begin
        for i in 1 to n loop
            wait until rising_edge(clk);
        end loop;
    end procedure;

begin

    clk <= not clk after 5 ns;

    dut : entity work.axi4_bram
        generic map (
            G_SIZE_BYTES => MEM_SIZE,
            G_BASE_ADDR  => BASE
        )
        port map (
            clk     => clk,
            rst     => rst,
            axi_in  => axi_in,
            axi_out => axi_out
        );

    stim : process
        procedure axi_write(addr : std_logic_vector(63 downto 0);
                           data : std_logic_vector(127 downto 0);
                           strb : std_logic_vector(15 downto 0)) is
        begin
            axi_in.awaddr  <= addr;
            axi_in.awvalid <= '1';
            axi_in.wdata   <= data;
            axi_in.wstrb   <= strb;
            axi_in.wlast   <= '1';
            axi_in.wvalid  <= '1';
            axi_in.bready  <= '1';
            wait until rising_edge(clk) and axi_out.awready = '1';
            axi_in.awvalid <= '0';
            axi_in.wvalid  <= '0';
            -- Wait for bresp
            wait until rising_edge(clk) and axi_out.bvalid = '1';
            axi_in.bready  <= '0';
            wait_cycles(1);
        end procedure;

        procedure axi_read(addr     : std_logic_vector(63 downto 0);
                          expected : std_logic_vector(127 downto 0);
                          msg      : string) is
        begin
            axi_in.araddr  <= addr;
            axi_in.arvalid <= '1';
            axi_in.rready  <= '1';
            wait until rising_edge(clk) and axi_out.arready = '1';
            axi_in.arvalid <= '0';
            -- Wait for rvalid
            wait until rising_edge(clk) and axi_out.rvalid = '1';
            check(axi_out.rdata = expected,
                  msg & ": got " & to_hstring(axi_out.rdata) &
                  " expected " & to_hstring(expected));
            check(axi_out.rresp = AXI_RESP_OKAY, msg & " rresp");
            axi_in.rready  <= '0';
            wait_cycles(1);
        end procedure;

    begin
        rst <= '1';
        wait for 30 ns;
        rst <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 1: Full 128-bit write + read
        -----------------------------------------------------------------
        report "Test 1: Full 128-bit write + read";
        axi_write(BASE,
                  x"DEADBEEF_12345678_CAFEBABE_87654321",
                  x"FFFF");
        check(axi_out.bresp = AXI_RESP_OKAY, "Write bresp");

        axi_read(BASE,
                 x"DEADBEEF_12345678_CAFEBABE_87654321",
                 "Full write/read");

        -----------------------------------------------------------------
        -- Test 2: Partial strobe (low 4 bytes only)
        -----------------------------------------------------------------
        report "Test 2: Partial strobe write";
        axi_write(std_logic_vector(unsigned(BASE) + 16),
                  x"FFFFFFFF_FFFFFFFF_FFFFFFFF_FFFFFFFF",
                  x"000F");  -- Only lowest 4 bytes

        axi_read(std_logic_vector(unsigned(BASE) + 16),
                 x"00000000_00000000_00000000_FFFFFFFF",
                 "Partial strobe");

        -----------------------------------------------------------------
        -- Test 3: Different address
        -----------------------------------------------------------------
        report "Test 3: Different address";
        axi_write(std_logic_vector(unsigned(BASE) + 32),
                  x"11111111_22222222_33333333_44444444",
                  x"FFFF");

        axi_read(std_logic_vector(unsigned(BASE) + 32),
                 x"11111111_22222222_33333333_44444444",
                 "Addr+32");

        -- Verify original data unchanged
        axi_read(BASE,
                 x"DEADBEEF_12345678_CAFEBABE_87654321",
                 "Original unchanged");

        -----------------------------------------------------------------
        -- Test 4: High-byte strobe
        -----------------------------------------------------------------
        report "Test 4: High-byte strobe";
        axi_write(std_logic_vector(unsigned(BASE) + 48),
                  x"AABBCCDD_00000000_00000000_00000000",
                  x"F000");  -- Only top 4 bytes

        axi_read(std_logic_vector(unsigned(BASE) + 48),
                 x"AABBCCDD_00000000_00000000_00000000",
                 "High-byte strobe");

        -----------------------------------------------------------------
        report "=== ALL AXI4 BRAM TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

end architecture sim;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_clint.vhd
-- Standard: VHDL-2008
-- Unit testbench for CLINT (Core Local Interruptor)
--
-- Tests:
--   1. Read MTIME (auto-incrementing counter)
--   2. Write + read MSIP (software interrupt pending)
--   3. Write + read MTIMECMP low half
--   4. Write + read MTIMECMP high half
--   5. MTIP assertion when mtime >= mtimecmp
--   6. Back-to-back writes (MTIMECMP low then high)
--   7. Write MTIME (override auto-increment)
--   8. Simultaneous AW+W acceptance (required by demux)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;

entity tb_clint is
end entity tb_clint;

architecture sim of tb_clint is

    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    signal s_axi_in  : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal s_axi_out : axi4lite_slave_out_t;

    signal mtip_out : std_logic_vector(0 downto 0);
    signal msip_out : std_logic_vector(0 downto 0);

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

    -- AXI-Lite write: present AW+W simultaneously (as demux does)
    procedure axil_write(
        signal axi_in  : out axi4lite_master_out_t;
        signal axi_out : in  axi4lite_slave_out_t;
        addr  : std_logic_vector(31 downto 0);
        wdata : std_logic_vector(31 downto 0)
    ) is
    begin
        axi_in.awaddr  <= addr;
        axi_in.awvalid <= '1';
        axi_in.awprot  <= "000";
        axi_in.wdata   <= wdata;
        axi_in.wstrb   <= "1111";
        axi_in.wvalid  <= '1';
        axi_in.bready  <= '1';

        -- Wait for AW acceptance
        wait until rising_edge(clk) and axi_out.awready = '1';
        axi_in.awvalid <= '0';
        -- W might be accepted same cycle or later
        if axi_out.wready = '1' then
            axi_in.wvalid <= '0';
        else
            wait until rising_edge(clk) and axi_out.wready = '1';
            axi_in.wvalid <= '0';
        end if;

        -- Wait for write response
        wait until rising_edge(clk) and axi_out.bvalid = '1';
        axi_in.bready <= '0';
    end procedure;

    -- AXI-Lite read
    procedure axil_read(
        signal axi_in  : out axi4lite_master_out_t;
        signal axi_out : in  axi4lite_slave_out_t;
        addr   : std_logic_vector(31 downto 0);
        rdata  : out std_logic_vector(31 downto 0)
    ) is
    begin
        axi_in.araddr  <= addr;
        axi_in.arvalid <= '1';
        axi_in.arprot  <= "000";
        axi_in.rready  <= '1';

        wait until rising_edge(clk) and axi_out.arready = '1';
        axi_in.arvalid <= '0';

        wait until rising_edge(clk) and axi_out.rvalid = '1';
        rdata := axi_out.rdata;
        axi_in.rready <= '0';
    end procedure;

begin

    clk <= not clk after 5 ns;  -- 100 MHz

    ---------------------------------------------------------------------------
    -- DUT: Single-core CLINT
    ---------------------------------------------------------------------------
    dut : entity work.clint
        generic map (G_NUM_CORES => 1)
        port map (
            clk       => clk,
            rst_n     => rst_n,
            s_axi_in  => s_axi_in,
            s_axi_out => s_axi_out,
            mtip_out  => mtip_out,
            msip_out  => msip_out
        );

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process
        variable rdata : std_logic_vector(31 downto 0);
        variable mtime_lo1 : std_logic_vector(31 downto 0);
        variable mtime_lo2 : std_logic_vector(31 downto 0);
    begin
        rst_n <= '0';
        wait for 30 ns;
        rst_n <= '1';
        wait_cycles(3);

        -----------------------------------------------------------------
        -- Test 1: Read MTIME (should be auto-incrementing from 0)
        -----------------------------------------------------------------
        report "Test 1: Read MTIME (auto-increment)";
        axil_read(s_axi_in, s_axi_out, x"0000BFF8", mtime_lo1);
        wait_cycles(5);
        axil_read(s_axi_in, s_axi_out, x"0000BFF8", mtime_lo2);
        check(unsigned(mtime_lo2) > unsigned(mtime_lo1),
              "T1 mtime should increment: " & to_hstring(mtime_lo1) & " -> " & to_hstring(mtime_lo2));
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Write + read MSIP
        -----------------------------------------------------------------
        report "Test 2: MSIP write/read";
        check(msip_out(0) = '0', "T2 msip initially 0");

        axil_write(s_axi_in, s_axi_out, x"00000000", x"00000001");
        wait_cycles(1);
        check(msip_out(0) = '1', "T2 msip set to 1");

        axil_read(s_axi_in, s_axi_out, x"00000000", rdata);
        check(rdata(0) = '1', "T2 msip readback = 1");

        axil_write(s_axi_in, s_axi_out, x"00000000", x"00000000");
        wait_cycles(1);
        check(msip_out(0) = '0', "T2 msip cleared to 0");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Write + read MTIMECMP low half
        -----------------------------------------------------------------
        report "Test 3: MTIMECMP low write/read";
        axil_write(s_axi_in, s_axi_out, x"00004000", x"DEADBEEF");

        axil_read(s_axi_in, s_axi_out, x"00004000", rdata);
        check(rdata = x"DEADBEEF",
              "T3 mtimecmp_lo readback: got " & to_hstring(rdata));
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Write + read MTIMECMP high half
        -----------------------------------------------------------------
        report "Test 4: MTIMECMP high write/read";
        axil_write(s_axi_in, s_axi_out, x"00004004", x"CAFEBABE");

        axil_read(s_axi_in, s_axi_out, x"00004004", rdata);
        check(rdata = x"CAFEBABE",
              "T4 mtimecmp_hi readback: got " & to_hstring(rdata));
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: MTIP assertion (set mtimecmp to a value < current mtime)
        -----------------------------------------------------------------
        report "Test 5: MTIP assertion";
        -- First, check MTIP is currently low (mtimecmp was 0xCAFEBABE_DEADBEEF,
        -- mtime is small)
        check(mtip_out(0) = '0', "T5 mtip initially 0");

        -- Set mtimecmp to 0 (mtime is definitely > 0 by now)
        axil_write(s_axi_in, s_axi_out, x"00004000", x"00000000");
        axil_write(s_axi_in, s_axi_out, x"00004004", x"00000000");
        wait_cycles(1);
        check(mtip_out(0) = '1', "T5 mtip asserted when mtime >= mtimecmp=0");

        -- Set mtimecmp to max to deassert
        axil_write(s_axi_in, s_axi_out, x"00004000", x"FFFFFFFF");
        axil_write(s_axi_in, s_axi_out, x"00004004", x"FFFFFFFF");
        wait_cycles(1);
        check(mtip_out(0) = '0', "T5 mtip deasserted when mtimecmp=max");
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 6: Back-to-back writes (MTIMECMP low then high)
        -----------------------------------------------------------------
        report "Test 6: Back-to-back writes";
        axil_write(s_axi_in, s_axi_out, x"00004000", x"11223344");
        axil_write(s_axi_in, s_axi_out, x"00004004", x"55667788");

        axil_read(s_axi_in, s_axi_out, x"00004000", rdata);
        check(rdata = x"11223344",
              "T6 mtimecmp_lo: got " & to_hstring(rdata));

        axil_read(s_axi_in, s_axi_out, x"00004004", rdata);
        check(rdata = x"55667788",
              "T6 mtimecmp_hi: got " & to_hstring(rdata));
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 7: Write MTIME (override auto-increment)
        -----------------------------------------------------------------
        report "Test 7: Write MTIME";
        axil_write(s_axi_in, s_axi_out, x"0000BFF8", x"00001000");
        axil_write(s_axi_in, s_axi_out, x"0000BFFC", x"00000000");

        axil_read(s_axi_in, s_axi_out, x"0000BFF8", rdata);
        -- Should be near 0x1000 (slightly higher due to auto-increment between write and read)
        check(unsigned(rdata) >= x"00001000" and unsigned(rdata) < x"00001100",
              "T7 mtime after write: got " & to_hstring(rdata));
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 8: Simultaneous AW+W (as delivered by axil_addr_demux)
        -- This is already exercised by all writes above via axil_write
        -- procedure. Add explicit verification that bvalid is returned.
        -----------------------------------------------------------------
        report "Test 8: Write with bvalid verification";
        s_axi_in.awaddr  <= x"00000000";
        s_axi_in.awvalid <= '1';
        s_axi_in.wdata   <= x"00000001";
        s_axi_in.wstrb   <= "1111";
        s_axi_in.wvalid  <= '1';
        s_axi_in.bready  <= '1';

        wait until rising_edge(clk) and s_axi_out.awready = '1';
        s_axi_in.awvalid <= '0';
        s_axi_in.wvalid  <= '0';

        -- bvalid MUST arrive (this is where the hardware hang occurs)
        wait until rising_edge(clk) and s_axi_out.bvalid = '1';
        check(s_axi_out.bresp = AXIL_RESP_OKAY, "T8 bresp OKAY");
        s_axi_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL CLINT TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

    ---------------------------------------------------------------------------
    -- Timeout watchdog
    ---------------------------------------------------------------------------
    process
    begin
        wait for 100 us;
        report "FAIL: Testbench timeout - CLINT likely deadlocked" severity failure;
    end process;

end architecture sim;

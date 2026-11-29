-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_axi4_to_axilite.vhd
-- Standard: VHDL-2008
-- Testbench for AXI4-to-AXI4-Lite protocol converter
--
-- Tests:
--   1. Single-beat read (arlen=0): 4 AXI-Lite reads -> 1 AXI4 beat
--   2. Two-beat burst read (arlen=1): 8 AXI-Lite reads -> 2 AXI4 beats
--   3. Single-beat write: AXI4 -> AXI-Lite write
--   4. Read back written data
--   5. Two-beat burst with slow slave
--   6. Non-zero base address read

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi4lite_pkg.all;

entity tb_axi4_to_axilite is
end entity tb_axi4_to_axilite;

architecture sim of tb_axi4_to_axilite is

    signal clk     : std_logic := '0';
    signal rst_n   : std_logic := '0';

    -- AXI4 side (we drive as master)
    signal axi4_in  : axi4_m2s_t := AXI4_M2S_INIT;
    signal axi4_out : axi4_s2m_t;

    -- AXI-Lite side (we model a slave)
    signal axil_out : axi4lite_master_out_t;
    signal axil_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- Slave response delay control
    signal slave_ar_delay : natural := 0;
    signal slave_rd_delay : natural := 1;

    -- Signal to report write-back verification from slave to stim
    signal wr_verify_addr : natural := 0;
    signal wr_verify_req  : std_logic := '0';
    signal wr_verify_data : std_logic_vector(31 downto 0) := (others => '0');
    signal wr_verify_ack  : std_logic := '0';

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

    clk <= not clk after 5 ns;  -- 100 MHz

    ---------------------------------------------------------------------------
    -- DUT
    ---------------------------------------------------------------------------
    dut : entity work.axi4_to_axilite
        port map (
            clk      => clk,
            rst_n    => rst_n,
            axi4_in  => axi4_in,
            axi4_out => axi4_out,
            axil_out => axil_out,
            axil_in  => axil_in
        );

    ---------------------------------------------------------------------------
    -- AXI-Lite Slave Model (single process)
    -- Memory is pre-initialized with test data. Handles reads and writes.
    ---------------------------------------------------------------------------
    p_axil_slave : process
        type mem_t is array (0 to 255) of std_logic_vector(31 downto 0);
        variable mem : mem_t := (others => (others => '0'));
        variable addr_word : natural;
        variable wr_addr   : std_logic_vector(31 downto 0);
    begin
        -- Pre-load test data
        mem(0) := x"AAAA0000";  -- addr 0x00
        mem(1) := x"BBBB1111";  -- addr 0x04
        mem(2) := x"CCCC2222";  -- addr 0x08
        mem(3) := x"DDDD3333";  -- addr 0x0C
        mem(4) := x"EEEE4444";  -- addr 0x10
        mem(5) := x"FFFF5555";  -- addr 0x14
        mem(6) := x"11116666";  -- addr 0x18
        mem(7) := x"22227777";  -- addr 0x1C

        axil_in <= AXIL_SLAVE_OUT_INIT;
        wait until rst_n = '1';
        wait until rising_edge(clk);

        loop
            -- Idle: clear all handshakes
            axil_in.arready <= '0';
            axil_in.rvalid  <= '0';
            axil_in.awready <= '0';
            axil_in.wready  <= '0';
            axil_in.bvalid  <= '0';

            -- Check for verify request from stim process
            if wr_verify_req = '1' then
                wr_verify_data <= mem(wr_verify_addr);
                wr_verify_ack  <= '1';
                wait until rising_edge(clk) and wr_verify_req = '0';
                wr_verify_ack <= '0';
            end if;

            -- Wait for any request (or verify)
            wait until rising_edge(clk) and
                (axil_out.arvalid = '1' or axil_out.awvalid = '1'
                 or axil_out.wvalid = '1' or wr_verify_req = '1');

            -- Handle verify request mid-loop
            if wr_verify_req = '1' and axil_out.arvalid = '0'
               and axil_out.awvalid = '0' and axil_out.wvalid = '0' then
                wr_verify_data <= mem(wr_verify_addr);
                wr_verify_ack  <= '1';
                wait until rising_edge(clk) and wr_verify_req = '0';
                wr_verify_ack <= '0';
                next;
            end if;

            if axil_out.arvalid = '1' then
                -- ============== READ TRANSACTION ==============
                for d in 1 to slave_ar_delay loop
                    wait until rising_edge(clk);
                end loop;

                addr_word := to_integer(unsigned(axil_out.araddr(9 downto 2)));
                axil_in.arready <= '1';
                wait until rising_edge(clk);
                axil_in.arready <= '0';

                for d in 1 to slave_rd_delay loop
                    wait until rising_edge(clk);
                end loop;

                axil_in.rdata  <= mem(addr_word);
                axil_in.rresp  <= AXIL_RESP_OKAY;
                axil_in.rvalid <= '1';
                wait until rising_edge(clk) and axil_out.rready = '1';
                axil_in.rvalid <= '0';

            elsif axil_out.awvalid = '1' or axil_out.wvalid = '1' then
                -- ============== WRITE TRANSACTION ==============
                if axil_out.awvalid = '1' then
                    wr_addr := axil_out.awaddr;
                    axil_in.awready <= '1';
                end if;
                if axil_out.wvalid = '1' then
                    axil_in.wready <= '1';
                end if;
                wait until rising_edge(clk);
                axil_in.awready <= '0';
                axil_in.wready  <= '0';

                -- Write to memory
                addr_word := to_integer(unsigned(wr_addr(9 downto 2)));
                for b in 0 to 3 loop
                    if axil_out.wstrb(b) = '1' then
                        mem(addr_word)(b*8+7 downto b*8) :=
                            axil_out.wdata(b*8+7 downto b*8);
                    end if;
                end loop;

                -- Response
                wait until rising_edge(clk);
                axil_in.bresp  <= AXIL_RESP_OKAY;
                axil_in.bvalid <= '1';
                wait until rising_edge(clk) and axil_out.bready = '1';
                axil_in.bvalid <= '0';
            end if;
        end loop;
    end process;

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process
        variable rdata_128 : std_logic_vector(127 downto 0);
    begin
        rst_n <= '0';
        wait for 30 ns;
        rst_n <= '1';
        wait_cycles(3);

        -----------------------------------------------------------------
        -- Test 1: Single-beat read (arlen=0)
        -- Bridge does 4 AXI-Lite reads at 0x00,0x04,0x08,0x0C
        -----------------------------------------------------------------
        report "Test 1: Single-beat read (arlen=0)";
        axi4_in.araddr  <= x"00000000_00000000";
        axi4_in.arlen   <= x"00";
        axi4_in.arsize  <= AXI_SIZE_16;
        axi4_in.arburst <= AXI_BURST_INCR;
        axi4_in.arid    <= x"5";
        axi4_in.arvalid <= '1';
        axi4_in.rready  <= '1';

        wait until rising_edge(clk) and axi4_out.arready = '1';
        axi4_in.arvalid <= '0';

        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        rdata_128 := axi4_out.rdata;
        check(rdata_128(31 downto 0)   = x"AAAA0000", "T1 word0: got " & to_hstring(rdata_128(31 downto 0)));
        check(rdata_128(63 downto 32)  = x"BBBB1111", "T1 word1: got " & to_hstring(rdata_128(63 downto 32)));
        check(rdata_128(95 downto 64)  = x"CCCC2222", "T1 word2: got " & to_hstring(rdata_128(95 downto 64)));
        check(rdata_128(127 downto 96) = x"DDDD3333", "T1 word3: got " & to_hstring(rdata_128(127 downto 96)));
        check(axi4_out.rresp = AXI_RESP_OKAY, "T1 rresp");
        check(axi4_out.rlast = '1', "T1 rlast");
        check(axi4_out.rid = x"5", "T1 rid");
        axi4_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Two-beat burst read (arlen=1)
        -- D-cache line fill case: 32 bytes = 2 x 128-bit beats
        -----------------------------------------------------------------
        report "Test 2: Two-beat burst read (arlen=1)";
        axi4_in.araddr  <= x"00000000_00000000";
        axi4_in.arlen   <= x"01";
        axi4_in.arsize  <= AXI_SIZE_16;
        axi4_in.arburst <= AXI_BURST_INCR;
        axi4_in.arid    <= x"A";
        axi4_in.arvalid <= '1';
        axi4_in.rready  <= '1';

        wait until rising_edge(clk) and axi4_out.arready = '1';
        axi4_in.arvalid <= '0';

        -- Beat 0
        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        rdata_128 := axi4_out.rdata;
        check(rdata_128(31 downto 0)   = x"AAAA0000", "T2 beat0 word0");
        check(rdata_128(63 downto 32)  = x"BBBB1111", "T2 beat0 word1");
        check(rdata_128(95 downto 64)  = x"CCCC2222", "T2 beat0 word2");
        check(rdata_128(127 downto 96) = x"DDDD3333", "T2 beat0 word3");
        check(axi4_out.rlast = '0', "T2 beat0 rlast=0");
        check(axi4_out.rid = x"A", "T2 beat0 rid");

        -- Beat 1
        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        rdata_128 := axi4_out.rdata;
        check(rdata_128(31 downto 0)   = x"EEEE4444", "T2 beat1 word0");
        check(rdata_128(63 downto 32)  = x"FFFF5555", "T2 beat1 word1");
        check(rdata_128(95 downto 64)  = x"11116666", "T2 beat1 word2");
        check(rdata_128(127 downto 96) = x"22227777", "T2 beat1 word3");
        check(axi4_out.rlast = '1', "T2 beat1 rlast=1");
        check(axi4_out.rid = x"A", "T2 beat1 rid");
        axi4_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Single-beat write at address 0x20
        -- Bridge extracts word from byte lane addr[3:2]=0 -> word0
        -----------------------------------------------------------------
        report "Test 3: Single-beat write";
        axi4_in.awaddr  <= x"00000000_00000020";
        axi4_in.awlen   <= x"00";
        axi4_in.awsize  <= AXI_SIZE_16;
        axi4_in.awburst <= AXI_BURST_INCR;
        axi4_in.awid    <= x"3";
        axi4_in.awvalid <= '1';
        axi4_in.wdata   <= x"44443333_33332222_22221111_DEADBEEF";
        axi4_in.wstrb   <= x"000F";
        axi4_in.wlast   <= '1';
        axi4_in.wvalid  <= '1';
        axi4_in.bready  <= '1';

        wait until rising_edge(clk) and axi4_out.awready = '1';
        axi4_in.awvalid <= '0';
        axi4_in.wvalid  <= '0';

        wait until rising_edge(clk) and axi4_out.bvalid = '1';
        check(axi4_out.bresp = AXI_RESP_OKAY, "T3 bresp");
        check(axi4_out.bid = x"3", "T3 bid");
        axi4_in.bready <= '0';
        wait_cycles(1);

        -- Verify write via slave memory readback
        wr_verify_addr <= 8;  -- addr 0x20 / 4 = 8
        wr_verify_req  <= '1';
        wait until rising_edge(clk) and wr_verify_ack = '1';
        check(wr_verify_data = x"DEADBEEF", "T3 slave_mem[8]: got " & to_hstring(wr_verify_data));
        wr_verify_req <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Read back what we wrote (single-beat at 0x20)
        -----------------------------------------------------------------
        report "Test 4: Read back written data";
        axi4_in.araddr  <= x"00000000_00000020";
        axi4_in.arlen   <= x"00";
        axi4_in.arsize  <= AXI_SIZE_16;
        axi4_in.arburst <= AXI_BURST_INCR;
        axi4_in.arid    <= x"7";
        axi4_in.arvalid <= '1';
        axi4_in.rready  <= '1';

        wait until rising_edge(clk) and axi4_out.arready = '1';
        axi4_in.arvalid <= '0';

        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        check(axi4_out.rdata(31 downto 0) = x"DEADBEEF",
              "T4 readback word0: got " & to_hstring(axi4_out.rdata(31 downto 0)));
        check(axi4_out.rlast = '1', "T4 rlast");
        axi4_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: Two-beat burst with delayed AXI-Lite slave
        -----------------------------------------------------------------
        report "Test 5: Two-beat burst with slow slave";
        slave_ar_delay <= 3;
        slave_rd_delay <= 2;

        axi4_in.araddr  <= x"00000000_00000000";
        axi4_in.arlen   <= x"01";
        axi4_in.arsize  <= AXI_SIZE_16;
        axi4_in.arburst <= AXI_BURST_INCR;
        axi4_in.arid    <= x"B";
        axi4_in.arvalid <= '1';
        axi4_in.rready  <= '1';

        wait until rising_edge(clk) and axi4_out.arready = '1';
        axi4_in.arvalid <= '0';

        -- Beat 0
        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        check(axi4_out.rdata(31 downto 0)   = x"AAAA0000", "T5 beat0 word0");
        check(axi4_out.rdata(127 downto 96) = x"DDDD3333", "T5 beat0 word3");
        check(axi4_out.rlast = '0', "T5 beat0 rlast=0");

        -- Beat 1
        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        check(axi4_out.rdata(31 downto 0)   = x"EEEE4444", "T5 beat1 word0");
        check(axi4_out.rdata(127 downto 96) = x"22227777", "T5 beat1 word3");
        check(axi4_out.rlast = '1', "T5 beat1 rlast=1");
        axi4_in.rready <= '0';

        slave_ar_delay <= 0;
        slave_rd_delay <= 1;
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 6: Non-zero base address read at 0x10
        -- Should read slave_mem words 4,5,6,7
        -----------------------------------------------------------------
        report "Test 6: Non-zero base address single read";
        axi4_in.araddr  <= x"00000000_00000010";
        axi4_in.arlen   <= x"00";
        axi4_in.arsize  <= AXI_SIZE_16;
        axi4_in.arburst <= AXI_BURST_INCR;
        axi4_in.arid    <= x"C";
        axi4_in.arvalid <= '1';
        axi4_in.rready  <= '1';

        wait until rising_edge(clk) and axi4_out.arready = '1';
        axi4_in.arvalid <= '0';

        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        check(axi4_out.rdata(31 downto 0)   = x"EEEE4444", "T6 word0 (addr 0x10)");
        check(axi4_out.rdata(63 downto 32)  = x"FFFF5555", "T6 word1 (addr 0x14)");
        check(axi4_out.rdata(95 downto 64)  = x"11116666", "T6 word2 (addr 0x18)");
        check(axi4_out.rdata(127 downto 96) = x"22227777", "T6 word3 (addr 0x1C)");
        check(axi4_out.rlast = '1', "T6 rlast");
        axi4_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 7: Back-to-back writes (two consecutive writes)
        -- Tests that bridge returns to IDLE and accepts second write
        -----------------------------------------------------------------
        report "Test 7: Back-to-back writes";
        -- First write at 0x30
        axi4_in.awaddr  <= x"00000000_00000030";
        axi4_in.awlen   <= x"00";
        axi4_in.awsize  <= AXI_SIZE_16;
        axi4_in.awburst <= AXI_BURST_INCR;
        axi4_in.awid    <= x"D";
        axi4_in.awvalid <= '1';
        axi4_in.wdata   <= x"00000000_00000000_00000000_ABCD0001";
        axi4_in.wstrb   <= x"000F";
        axi4_in.wlast   <= '1';
        axi4_in.wvalid  <= '1';
        axi4_in.bready  <= '1';

        wait until rising_edge(clk) and axi4_out.awready = '1';
        axi4_in.awvalid <= '0';
        axi4_in.wvalid  <= '0';

        wait until rising_edge(clk) and axi4_out.bvalid = '1';
        check(axi4_out.bresp = AXI_RESP_OKAY, "T7a bresp");
        check(axi4_out.bid = x"D", "T7a bid");
        axi4_in.bready <= '0';

        -- Second write at 0x40 (immediately after first bvalid accepted)
        wait until rising_edge(clk);
        axi4_in.awaddr  <= x"00000000_00000040";
        axi4_in.awlen   <= x"00";
        axi4_in.awsize  <= AXI_SIZE_16;
        axi4_in.awburst <= AXI_BURST_INCR;
        axi4_in.awid    <= x"E";
        axi4_in.awvalid <= '1';
        axi4_in.wdata   <= x"00000000_00000000_00000000_ABCD0002";
        axi4_in.wstrb   <= x"000F";
        axi4_in.wlast   <= '1';
        axi4_in.wvalid  <= '1';
        axi4_in.bready  <= '1';

        wait until rising_edge(clk) and axi4_out.awready = '1';
        axi4_in.awvalid <= '0';
        axi4_in.wvalid  <= '0';

        wait until rising_edge(clk) and axi4_out.bvalid = '1';
        check(axi4_out.bresp = AXI_RESP_OKAY, "T7b bresp");
        check(axi4_out.bid = x"E", "T7b bid");
        axi4_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 8: Write then read to same address
        -- Tests bridge serialization (write must complete before read)
        -----------------------------------------------------------------
        report "Test 8: Write then read (serialization)";
        -- Write at 0x00
        axi4_in.awaddr  <= x"00000000_00000000";
        axi4_in.awlen   <= x"00";
        axi4_in.awsize  <= AXI_SIZE_16;
        axi4_in.awburst <= AXI_BURST_INCR;
        axi4_in.awid    <= x"F";
        axi4_in.awvalid <= '1';
        axi4_in.wdata   <= x"00000000_00000000_00000000_BEEF0000";
        axi4_in.wstrb   <= x"000F";
        axi4_in.wlast   <= '1';
        axi4_in.wvalid  <= '1';
        axi4_in.bready  <= '1';

        wait until rising_edge(clk) and axi4_out.awready = '1';
        axi4_in.awvalid <= '0';
        axi4_in.wvalid  <= '0';

        wait until rising_edge(clk) and axi4_out.bvalid = '1';
        check(axi4_out.bresp = AXI_RESP_OKAY, "T8 wr bresp");
        axi4_in.bready <= '0';

        -- Immediately read from same address
        wait until rising_edge(clk);
        axi4_in.araddr  <= x"00000000_00000000";
        axi4_in.arlen   <= x"00";
        axi4_in.arsize  <= AXI_SIZE_16;
        axi4_in.arburst <= AXI_BURST_INCR;
        axi4_in.arid    <= x"F";
        axi4_in.arvalid <= '1';
        axi4_in.rready  <= '1';

        wait until rising_edge(clk) and axi4_out.arready = '1';
        axi4_in.arvalid <= '0';

        wait until rising_edge(clk) and axi4_out.rvalid = '1';
        check(axi4_out.rdata(31 downto 0) = x"BEEF0000",
              "T8 readback word0: got " & to_hstring(axi4_out.rdata(31 downto 0)));
        check(axi4_out.rlast = '1', "T8 rlast");
        axi4_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 9: Write with delayed bready (master doesn't pre-assert bready)
        -- Tests that bvalid is held until bready arrives
        -----------------------------------------------------------------
        report "Test 9: Write with delayed bready";
        axi4_in.awaddr  <= x"00000000_00000050";
        axi4_in.awlen   <= x"00";
        axi4_in.awsize  <= AXI_SIZE_16;
        axi4_in.awburst <= AXI_BURST_INCR;
        axi4_in.awid    <= x"1";
        axi4_in.awvalid <= '1';
        axi4_in.wdata   <= x"00000000_00000000_00000000_FADE0000";
        axi4_in.wstrb   <= x"000F";
        axi4_in.wlast   <= '1';
        axi4_in.wvalid  <= '1';
        axi4_in.bready  <= '0';  -- NOT ready for response yet

        wait until rising_edge(clk) and axi4_out.awready = '1';
        axi4_in.awvalid <= '0';
        axi4_in.wvalid  <= '0';

        -- Wait a few cycles, then assert bready
        wait_cycles(5);
        axi4_in.bready <= '1';

        wait until rising_edge(clk) and axi4_out.bvalid = '1';
        check(axi4_out.bresp = AXI_RESP_OKAY, "T9 bresp");
        check(axi4_out.bid = x"1", "T9 bid");
        axi4_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL AXI4-TO-AXILITE TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

    ---------------------------------------------------------------------------
    -- Timeout watchdog
    ---------------------------------------------------------------------------
    process
    begin
        wait for 100 us;
        report "FAIL: Testbench timeout - bridge likely deadlocked" severity failure;
    end process;

end architecture sim;

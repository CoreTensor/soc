-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_axil_addr_demux.vhd
-- Standard: VHDL-2008
-- Unit testbench for AXI4-Lite 1:2 Address Demux
--
-- Tests:
--   1. Write to port B (addr[27]=0, e.g., CLINT)
--   2. Write to port A (addr[27]=1, e.g., PLIC)
--   3. Read from port B
--   4. Read from port A
--   5. Back-to-back writes (B then A)
--   6. Write then read to same port
--   7. Read then write to same port
--   8. AW arrives before W (split AW/W)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;

entity tb_axil_addr_demux is
end entity tb_axil_addr_demux;

architecture sim of tb_axil_addr_demux is

    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    -- Upstream (master side — we drive this)
    signal s_in  : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal s_out : axi4lite_slave_out_t;

    -- Downstream A: addr[27]=1 (PLIC)
    signal a_out : axi4lite_master_out_t;
    signal a_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- Downstream B: addr[27]=0 (CLINT)
    signal b_out : axi4lite_master_out_t;
    signal b_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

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
    -- DUT: demux on bit 27
    ---------------------------------------------------------------------------
    dut : entity work.axil_addr_demux
        generic map (G_ADDR_BIT => 27)
        port map (
            clk   => clk,
            rst_n => rst_n,
            s_in  => s_in,
            s_out => s_out,
            a_out => a_out,
            a_in  => a_in,
            b_out => b_out,
            b_in  => b_in
        );

    ---------------------------------------------------------------------------
    -- Slave B model (CLINT-like): accept AW+W, return bvalid after 1 cycle
    ---------------------------------------------------------------------------
    p_slave_b : process
    begin
        b_in <= AXIL_SLAVE_OUT_INIT;
        wait until rst_n = '1';
        wait until rising_edge(clk);

        loop
            b_in.arready <= '0';
            b_in.rvalid  <= '0';
            b_in.awready <= '0';
            b_in.wready  <= '0';
            b_in.bvalid  <= '0';

            wait until rising_edge(clk) and
                (b_out.arvalid = '1' or b_out.awvalid = '1');

            if b_out.arvalid = '1' then
                -- Read: accept AR, return data
                b_in.arready <= '1';
                wait until rising_edge(clk);
                b_in.arready <= '0';

                b_in.rdata  <= x"B0B0" & b_out.araddr(15 downto 0);
                b_in.rresp  <= AXIL_RESP_OKAY;
                b_in.rvalid <= '1';
                wait until rising_edge(clk) and b_out.rready = '1';
                b_in.rvalid <= '0';

            elsif b_out.awvalid = '1' then
                -- Write: accept AW+W simultaneously
                b_in.awready <= '1';
                b_in.wready  <= '1';
                wait until rising_edge(clk);
                b_in.awready <= '0';
                b_in.wready  <= '0';

                -- Return write response after 1 cycle
                wait until rising_edge(clk);
                b_in.bresp  <= AXIL_RESP_OKAY;
                b_in.bvalid <= '1';
                wait until rising_edge(clk) and b_out.bready = '1';
                b_in.bvalid <= '0';
            end if;
        end loop;
    end process;

    ---------------------------------------------------------------------------
    -- Slave A model (PLIC-like): same pattern but different response data
    ---------------------------------------------------------------------------
    p_slave_a : process
    begin
        a_in <= AXIL_SLAVE_OUT_INIT;
        wait until rst_n = '1';
        wait until rising_edge(clk);

        loop
            a_in.arready <= '0';
            a_in.rvalid  <= '0';
            a_in.awready <= '0';
            a_in.wready  <= '0';
            a_in.bvalid  <= '0';

            wait until rising_edge(clk) and
                (a_out.arvalid = '1' or a_out.awvalid = '1');

            if a_out.arvalid = '1' then
                -- Read: accept AR, return data
                a_in.arready <= '1';
                wait until rising_edge(clk);
                a_in.arready <= '0';

                a_in.rdata  <= x"A0A0" & a_out.araddr(15 downto 0);
                a_in.rresp  <= AXIL_RESP_OKAY;
                a_in.rvalid <= '1';
                wait until rising_edge(clk) and a_out.rready = '1';
                a_in.rvalid <= '0';

            elsif a_out.awvalid = '1' then
                -- Write: accept AW+W simultaneously
                a_in.awready <= '1';
                a_in.wready  <= '1';
                wait until rising_edge(clk);
                a_in.awready <= '0';
                a_in.wready  <= '0';

                -- Return write response after 1 cycle
                wait until rising_edge(clk);
                a_in.bresp  <= AXIL_RESP_OKAY;
                a_in.bvalid <= '1';
                wait until rising_edge(clk) and a_out.bready = '1';
                a_in.bvalid <= '0';
            end if;
        end loop;
    end process;

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    stim : process
        variable rdata : std_logic_vector(31 downto 0);
    begin
        rst_n <= '0';
        wait for 30 ns;
        rst_n <= '1';
        wait_cycles(3);

        -----------------------------------------------------------------
        -- Test 1: Write to port B (addr[27]=0, CLINT-like)
        -----------------------------------------------------------------
        report "Test 1: Write to port B (addr[27]=0)";
        s_in.awaddr  <= x"02000000";  -- CLINT range, bit 27 = 0
        s_in.awvalid <= '1';
        s_in.wdata   <= x"12345678";
        s_in.wstrb   <= "1111";
        s_in.wvalid  <= '1';
        s_in.bready  <= '1';

        -- Wait for upstream AW acceptance
        wait until rising_edge(clk) and s_out.awready = '1';
        s_in.awvalid <= '0';
        if s_out.wready = '1' then
            s_in.wvalid <= '0';
        else
            wait until rising_edge(clk) and s_out.wready = '1';
            s_in.wvalid <= '0';
        end if;

        -- Wait for write response from demux
        wait until rising_edge(clk) and s_out.bvalid = '1';
        check(s_out.bresp = AXIL_RESP_OKAY, "T1 bresp OKAY");
        s_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 2: Write to port A (addr[27]=1, PLIC-like)
        -----------------------------------------------------------------
        report "Test 2: Write to port A (addr[27]=1)";
        s_in.awaddr  <= x"0C000000";  -- PLIC range, bit 27 = 1
        s_in.awvalid <= '1';
        s_in.wdata   <= x"AABBCCDD";
        s_in.wstrb   <= "1111";
        s_in.wvalid  <= '1';
        s_in.bready  <= '1';

        wait until rising_edge(clk) and s_out.awready = '1';
        s_in.awvalid <= '0';
        if s_out.wready = '1' then
            s_in.wvalid <= '0';
        else
            wait until rising_edge(clk) and s_out.wready = '1';
            s_in.wvalid <= '0';
        end if;

        wait until rising_edge(clk) and s_out.bvalid = '1';
        check(s_out.bresp = AXIL_RESP_OKAY, "T2 bresp OKAY");
        s_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 3: Read from port B
        -----------------------------------------------------------------
        report "Test 3: Read from port B (addr[27]=0)";
        s_in.araddr  <= x"02001000";
        s_in.arvalid <= '1';
        s_in.rready  <= '1';

        wait until rising_edge(clk) and s_out.arready = '1';
        s_in.arvalid <= '0';

        wait until rising_edge(clk) and s_out.rvalid = '1';
        rdata := s_out.rdata;
        check(rdata = x"B0B01000",
              "T3 read port B: got " & to_hstring(rdata));
        check(s_out.rresp = AXIL_RESP_OKAY, "T3 rresp OKAY");
        s_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 4: Read from port A
        -----------------------------------------------------------------
        report "Test 4: Read from port A (addr[27]=1)";
        s_in.araddr  <= x"0C002000";
        s_in.arvalid <= '1';
        s_in.rready  <= '1';

        wait until rising_edge(clk) and s_out.arready = '1';
        s_in.arvalid <= '0';

        wait until rising_edge(clk) and s_out.rvalid = '1';
        rdata := s_out.rdata;
        check(rdata = x"A0A02000",
              "T4 read port A: got " & to_hstring(rdata));
        check(s_out.rresp = AXIL_RESP_OKAY, "T4 rresp OKAY");
        s_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 5: Back-to-back writes (B then A)
        -----------------------------------------------------------------
        report "Test 5: Back-to-back writes B then A";
        -- Write to B
        s_in.awaddr  <= x"02000004";
        s_in.awvalid <= '1';
        s_in.wdata   <= x"11111111";
        s_in.wstrb   <= "1111";
        s_in.wvalid  <= '1';
        s_in.bready  <= '1';

        wait until rising_edge(clk) and s_out.awready = '1';
        s_in.awvalid <= '0';
        if s_out.wready = '1' then
            s_in.wvalid <= '0';
        else
            wait until rising_edge(clk) and s_out.wready = '1';
            s_in.wvalid <= '0';
        end if;
        wait until rising_edge(clk) and s_out.bvalid = '1';
        check(s_out.bresp = AXIL_RESP_OKAY, "T5a bresp OKAY");
        s_in.bready <= '0';

        -- Immediately write to A (no idle gap)
        wait until rising_edge(clk);
        s_in.awaddr  <= x"0C000004";
        s_in.awvalid <= '1';
        s_in.wdata   <= x"22222222";
        s_in.wstrb   <= "1111";
        s_in.wvalid  <= '1';
        s_in.bready  <= '1';

        wait until rising_edge(clk) and s_out.awready = '1';
        s_in.awvalid <= '0';
        if s_out.wready = '1' then
            s_in.wvalid <= '0';
        else
            wait until rising_edge(clk) and s_out.wready = '1';
            s_in.wvalid <= '0';
        end if;
        wait until rising_edge(clk) and s_out.bvalid = '1';
        check(s_out.bresp = AXIL_RESP_OKAY, "T5b bresp OKAY");
        s_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 6: Write then read to same port (serialization)
        -----------------------------------------------------------------
        report "Test 6: Write then read to port B";
        -- Write
        s_in.awaddr  <= x"02000010";
        s_in.awvalid <= '1';
        s_in.wdata   <= x"FEEDFACE";
        s_in.wstrb   <= "1111";
        s_in.wvalid  <= '1';
        s_in.bready  <= '1';

        wait until rising_edge(clk) and s_out.awready = '1';
        s_in.awvalid <= '0';
        if s_out.wready = '1' then
            s_in.wvalid <= '0';
        else
            wait until rising_edge(clk) and s_out.wready = '1';
            s_in.wvalid <= '0';
        end if;
        wait until rising_edge(clk) and s_out.bvalid = '1';
        s_in.bready <= '0';

        -- Read immediately after
        wait until rising_edge(clk);
        s_in.araddr  <= x"02000010";
        s_in.arvalid <= '1';
        s_in.rready  <= '1';

        wait until rising_edge(clk) and s_out.arready = '1';
        s_in.arvalid <= '0';

        wait until rising_edge(clk) and s_out.rvalid = '1';
        rdata := s_out.rdata;
        check(s_out.rresp = AXIL_RESP_OKAY, "T6 rresp OKAY");
        s_in.rready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 7: Read then write to same port
        -----------------------------------------------------------------
        report "Test 7: Read then write to port A";
        -- Read
        s_in.araddr  <= x"0C000020";
        s_in.arvalid <= '1';
        s_in.rready  <= '1';

        wait until rising_edge(clk) and s_out.arready = '1';
        s_in.arvalid <= '0';

        wait until rising_edge(clk) and s_out.rvalid = '1';
        s_in.rready <= '0';

        -- Write immediately after
        wait until rising_edge(clk);
        s_in.awaddr  <= x"0C000020";
        s_in.awvalid <= '1';
        s_in.wdata   <= x"BAADF00D";
        s_in.wstrb   <= "1111";
        s_in.wvalid  <= '1';
        s_in.bready  <= '1';

        wait until rising_edge(clk) and s_out.awready = '1';
        s_in.awvalid <= '0';
        if s_out.wready = '1' then
            s_in.wvalid <= '0';
        else
            wait until rising_edge(clk) and s_out.wready = '1';
            s_in.wvalid <= '0';
        end if;
        wait until rising_edge(clk) and s_out.bvalid = '1';
        check(s_out.bresp = AXIL_RESP_OKAY, "T7 bresp OKAY");
        s_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        -- Test 8: AW arrives before W (split AW/W delivery)
        -----------------------------------------------------------------
        report "Test 8: Split AW/W to port B";
        -- Send AW only
        s_in.awaddr  <= x"02000030";
        s_in.awvalid <= '1';
        s_in.wvalid  <= '0';  -- W not yet available
        s_in.bready  <= '1';

        wait until rising_edge(clk) and s_out.awready = '1';
        s_in.awvalid <= '0';

        -- Wait 2 cycles, then send W
        wait_cycles(2);
        s_in.wdata  <= x"CAFECAFE";
        s_in.wstrb  <= "1111";
        s_in.wvalid <= '1';

        wait until rising_edge(clk) and s_out.wready = '1';
        s_in.wvalid <= '0';

        -- Wait for write response
        wait until rising_edge(clk) and s_out.bvalid = '1';
        check(s_out.bresp = AXIL_RESP_OKAY, "T8 bresp OKAY");
        s_in.bready <= '0';
        wait_cycles(2);

        -----------------------------------------------------------------
        report "=== ALL AXIL_ADDR_DEMUX TESTS PASSED ===" severity note;
        wait for 10 ns;
        std.env.stop(0);
    end process;

    ---------------------------------------------------------------------------
    -- Timeout watchdog
    ---------------------------------------------------------------------------
    process
    begin
        wait for 100 us;
        report "FAIL: Testbench timeout - demux likely deadlocked" severity failure;
    end process;

end architecture sim;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: tb_axil_arbiter_2to1.vhd
-- Standard: VHDL-2008
-- Testbench for 2-to-1 AXI4-Lite arbiter

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;

entity tb_axil_arbiter_2to1 is
end entity;

architecture tb of tb_axil_arbiter_2to1 is

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Port A
    signal a_in  : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal a_out : axi4lite_slave_out_t;

    -- Port B
    signal b_in  : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal b_out : axi4lite_slave_out_t;

    -- Downstream (arbiter master -> stub slave)
    signal arb_m_out : axi4lite_master_out_t;
    signal slave_in_r : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    constant CLK_PERIOD : time := 10 ns;

    ---------------------------------------------------------------------------
    -- Helper: AXI-Lite write on a given port
    ---------------------------------------------------------------------------
    procedure axil_write(
        signal port_in  : out axi4lite_master_out_t;
        signal port_out : in  axi4lite_slave_out_t;
        addr            : in  std_logic_vector(31 downto 0);
        data            : in  std_logic_vector(31 downto 0)
    ) is
    begin
        -- Present AW
        port_in.awaddr  <= addr;
        port_in.awvalid <= '1';
        port_in.awprot  <= "000";
        port_in.bready  <= '1';
        wait for CLK_PERIOD;

        -- Wait for awready
        while port_out.awready /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        port_in.awvalid <= '0';

        -- Present W
        port_in.wdata  <= data;
        port_in.wstrb  <= "1111";
        port_in.wvalid <= '1';
        wait for CLK_PERIOD;

        -- Wait for wready
        while port_out.wready /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        port_in.wvalid <= '0';

        -- Wait for bresp
        while port_out.bvalid /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        assert port_out.bresp = AXIL_RESP_OKAY
            report "axil_write: unexpected bresp " & to_hstring(port_out.bresp)
            severity failure;
        port_in.bready <= '0';
        wait for CLK_PERIOD;
    end procedure;

    ---------------------------------------------------------------------------
    -- Helper: AXI-Lite read on a given port, return rdata
    ---------------------------------------------------------------------------
    procedure axil_read(
        signal port_in  : out axi4lite_master_out_t;
        signal port_out : in  axi4lite_slave_out_t;
        addr            : in  std_logic_vector(31 downto 0);
        variable rdata  : out std_logic_vector(31 downto 0)
    ) is
    begin
        -- Present AR
        port_in.araddr  <= addr;
        port_in.arvalid <= '1';
        port_in.arprot  <= "000";
        port_in.rready  <= '1';
        wait for CLK_PERIOD;

        -- Wait for arready
        while port_out.arready /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        port_in.arvalid <= '0';

        -- Wait for rvalid
        while port_out.rvalid /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        rdata := port_out.rdata;
        assert port_out.rresp = AXIL_RESP_OKAY
            report "axil_read: unexpected rresp " & to_hstring(port_out.rresp)
            severity failure;
        port_in.rready <= '0';
        wait for CLK_PERIOD;
    end procedure;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2;

    -- DUT
    dut : entity work.axil_arbiter_2to1
        port map (
            clk   => clk,
            rst   => rst,
            a_in  => a_in,
            a_out => a_out,
            b_in  => b_in,
            b_out => b_out,
            m_out => arb_m_out,
            m_in  => slave_in_r
        );

    ---------------------------------------------------------------------------
    -- Stub slave: register-based, 1-cycle latency
    -- Accepts AR/AW/W immediately, returns rdata=captured_addr(7:0),
    -- bresp=OKAY for writes.
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            slave_in_r.arready <= '0';
            slave_in_r.awready <= '0';
            slave_in_r.wready  <= '0';
            slave_in_r.rvalid  <= '0';
            slave_in_r.bvalid  <= '0';

            if arb_m_out.arvalid = '1' then
                slave_in_r.arready <= '1';
                slave_in_r.rdata   <= x"000000" & arb_m_out.araddr(7 downto 0);
                slave_in_r.rresp   <= "00";
                slave_in_r.rvalid  <= '1';
            end if;

            if arb_m_out.awvalid = '1' then
                slave_in_r.awready <= '1';
            end if;

            if arb_m_out.wvalid = '1' then
                slave_in_r.wready  <= '1';
                slave_in_r.bresp   <= "00";
                slave_in_r.bvalid  <= '1';
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Test process
    ---------------------------------------------------------------------------
    process
        variable rd_data : std_logic_vector(31 downto 0);
    begin
        wait for CLK_PERIOD * 3;
        rst <= '0';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: Port A write addr=0x100
        -----------------------------------------------------------------------
        report "Test 1: Port A write addr=0x100";
        axil_write(a_in, a_out, x"00000100", x"DEADBEEF");
        report "Test 1 PASSED: Port A write completed";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 2: Port B write addr=0x200
        -----------------------------------------------------------------------
        report "Test 2: Port B write addr=0x200";
        axil_write(b_in, b_out, x"00000200", x"CAFEBABE");
        report "Test 2 PASSED: Port B write completed";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 3: Port A read addr=0x50 -> rdata=0x00000050
        -----------------------------------------------------------------------
        report "Test 3: Port A read addr=0x50";
        axil_read(a_in, a_out, x"00000050", rd_data);
        assert rd_data = x"00000050"
            report "Test 3 FAILED: expected 00000050, got " & to_hstring(rd_data)
            severity failure;
        report "Test 3 PASSED: Port A read returned 0x50";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 4: Port B read addr=0x60 -> rdata=0x00000060
        -----------------------------------------------------------------------
        report "Test 4: Port B read addr=0x60";
        axil_read(b_in, b_out, x"00000060", rd_data);
        assert rd_data = x"00000060"
            report "Test 4 FAILED: expected 00000060, got " & to_hstring(rd_data)
            severity failure;
        report "Test 4 PASSED: Port B read returned 0x60";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 5: Simultaneous A write + B write -> A wins first, then B
        -----------------------------------------------------------------------
        report "Test 5: Simultaneous A write + B write (A should win)";

        -- Present both AW at the same time
        a_in.awaddr  <= x"00000300";
        a_in.awvalid <= '1';
        a_in.awprot  <= "000";
        a_in.bready  <= '1';

        b_in.awaddr  <= x"00000400";
        b_in.awvalid <= '1';
        b_in.awprot  <= "000";
        b_in.bready  <= '1';

        wait for CLK_PERIOD;

        -- A should be accepted first (priority)
        while a_out.awready /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        a_in.awvalid <= '0';

        -- Present W for A
        a_in.wdata  <= x"AAAA0300";
        a_in.wstrb  <= "1111";
        a_in.wvalid <= '1';
        wait for CLK_PERIOD;

        while a_out.wready /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        a_in.wvalid <= '0';

        -- Wait for A's bresp
        while a_out.bvalid /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        assert a_out.bresp = AXIL_RESP_OKAY
            report "Test 5 FAILED: A bresp not OKAY"
            severity failure;
        a_in.bready <= '0';
        report "Test 5a: Port A write completed first (correct priority)";

        wait for CLK_PERIOD;

        -- B should now be served (B's awvalid is still asserted)
        -- B may need W data too
        while b_out.awready /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        b_in.awvalid <= '0';

        -- Present W for B
        b_in.wdata  <= x"BBBB0400";
        b_in.wstrb  <= "1111";
        b_in.wvalid <= '1';
        wait for CLK_PERIOD;

        while b_out.wready /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        b_in.wvalid <= '0';

        -- Wait for B's bresp
        while b_out.bvalid /= '1' loop
            wait for CLK_PERIOD;
        end loop;
        assert b_out.bresp = AXIL_RESP_OKAY
            report "Test 5 FAILED: B bresp not OKAY"
            severity failure;
        b_in.bready <= '0';
        report "Test 5b: Port B write completed second";

        report "Test 5 PASSED: Priority arbitration correct";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Done
        -----------------------------------------------------------------------
        report "=== ALL AXIL_ARBITER_2TO1 TESTS PASSED ===";
        std.env.finish;
    end process;

end architecture;

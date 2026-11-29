-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: tb_msi_router.vhd
-- Standard: VHDL-2008
-- Testbench for MSI Router (parameterized array interface)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;

entity tb_msi_router is
end entity;

architecture tb of tb_msi_router is

    constant CLK_PERIOD   : time := 10 ns;
    constant NUM_SOURCES  : positive := 4;
    constant NUM_TARGETS  : natural  := 2;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- MSI array ports
    signal msi_in     : axi4lite_master_out_array_t(0 to NUM_SOURCES - 1) :=
        (others => AXIL_MASTER_OUT_INIT);
    signal msi_in_rsp : axi4lite_slave_out_array_t(0 to NUM_SOURCES - 1);

    -- LAPIC side
    signal lapic_out : axi4lite_master_out_t;
    signal lapic_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- Target select
    signal target_sel : natural range 0 to NUM_TARGETS - 1;

    -- Stub LAPIC bvalid holding register
    signal stub_bvalid : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Helper: send an MSI write on a given input port
    ---------------------------------------------------------------------------
    procedure send_msi(
        signal m   : out axi4lite_master_out_t;
        signal r   : in  axi4lite_slave_out_t;
        dest_apic  : natural;
        vector     : natural
    ) is
    begin
        m.awaddr  <= x"FEE" & std_logic_vector(to_unsigned(dest_apic, 8)) & x"000";
        m.awvalid <= '1';
        m.wdata   <= x"000000" & std_logic_vector(to_unsigned(vector, 8));
        m.wstrb   <= "1111";
        m.wvalid  <= '1';
        m.bready  <= '1';
        wait until rising_edge(clk) and r.awready = '1';
        m.awvalid <= '0';
        m.wvalid  <= '0';
        if r.bvalid = '0' then
            wait until rising_edge(clk) and r.bvalid = '1';
        end if;
        m.bready <= '0';
        wait until rising_edge(clk);
    end procedure;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2;

    ---------------------------------------------------------------------------
    -- DUT
    ---------------------------------------------------------------------------
    dut : entity work.msi_router
        generic map (
            G_NUM_SOURCES => NUM_SOURCES,
            G_NUM_TARGETS => NUM_TARGETS
        )
        port map (
            clk        => clk,
            rst        => rst,
            msi_in     => msi_in,
            msi_in_rsp => msi_in_rsp,
            lapic_out  => lapic_out,
            lapic_in   => lapic_in,
            target_sel => target_sel
        );

    ---------------------------------------------------------------------------
    -- Stub LAPIC target: accepts writes instantly, holds bvalid until bready
    ---------------------------------------------------------------------------
    lapic_in.awready <= lapic_out.awvalid;
    lapic_in.wready  <= lapic_out.wvalid;

    process(clk)
    begin
        if rising_edge(clk) then
            if stub_bvalid = '1' and lapic_out.bready = '1' then
                -- Handshake complete
                stub_bvalid <= '0';
            elsif lapic_out.awvalid = '1' and lapic_out.wvalid = '1' then
                -- New write accepted: assert bvalid next cycle
                stub_bvalid <= '1';
            end if;
        end if;
    end process;

    lapic_in.bvalid <= stub_bvalid;
    lapic_in.bresp  <= "00";

    ---------------------------------------------------------------------------
    -- Test process
    ---------------------------------------------------------------------------
    process
    begin
        wait for CLK_PERIOD * 2;
        rst <= '0';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: MSI from source 0, dest=0, vector=0x30
        -----------------------------------------------------------------------
        report "Test 1: MSI from source 0, dest=0, vector=0x30";
        send_msi(msi_in(0), msi_in_rsp(0), 0, 16#30#);
        assert target_sel = 0
            report "Test 1 FAILED: expected target_sel=0, got " &
                   integer'image(target_sel)
            severity failure;
        report "Test 1 PASSED";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 2: MSI from source 1, dest=1, vector=0x40
        -----------------------------------------------------------------------
        report "Test 2: MSI from source 1, dest=1, vector=0x40";
        send_msi(msi_in(1), msi_in_rsp(1), 1, 16#40#);
        assert target_sel = 1
            report "Test 2 FAILED: expected target_sel=1, got " &
                   integer'image(target_sel)
            severity failure;
        report "Test 2 PASSED";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 3: MSI from source 2, dest=0, vector=0x50
        -----------------------------------------------------------------------
        report "Test 3: MSI from source 2, dest=0, vector=0x50";
        send_msi(msi_in(2), msi_in_rsp(2), 0, 16#50#);
        assert target_sel = 0
            report "Test 3 FAILED: expected target_sel=0, got " &
                   integer'image(target_sel)
            severity failure;
        report "Test 3 PASSED";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 4: MSI from source 3 (new 4th source), dest=1, vector=0x55
        -----------------------------------------------------------------------
        report "Test 4: MSI from source 3 (4th input), dest=1, vector=0x55";
        send_msi(msi_in(3), msi_in_rsp(3), 1, 16#55#);
        assert target_sel = 1
            report "Test 4 FAILED: expected target_sel=1, got " &
                   integer'image(target_sel)
            severity failure;
        report "Test 4 PASSED";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 5: Simultaneous sources 0 + 1, verify source 0 served first
        -----------------------------------------------------------------------
        report "Test 5: Simultaneous src0 + src1, priority check";

        -- Assert both source 0 and source 1 on the same cycle
        msi_in(0).awaddr  <= x"FEE" & x"00" & x"000";  -- dest=0
        msi_in(0).awvalid <= '1';
        msi_in(0).wdata   <= x"00000060";  -- vector=0x60
        msi_in(0).wstrb   <= "1111";
        msi_in(0).wvalid  <= '1';
        msi_in(0).bready  <= '1';

        msi_in(1).awaddr  <= x"FEE" & x"01" & x"000";  -- dest=1
        msi_in(1).awvalid <= '1';
        msi_in(1).wdata   <= x"00000070";  -- vector=0x70
        msi_in(1).wstrb   <= "1111";
        msi_in(1).wvalid  <= '1';
        msi_in(1).bready  <= '1';

        -- Wait for source 0 to be accepted (priority: src0 wins)
        wait until rising_edge(clk) and msi_in_rsp(0).awready = '1';
        msi_in(0).awvalid <= '0';
        msi_in(0).wvalid  <= '0';

        -- Source 0 should be routed first: target_sel = 0
        assert target_sel = 0
            report "Test 5 FAILED: expected src0 served first (target_sel=0), got " &
                   integer'image(target_sel)
            severity failure;

        -- Wait for src0 bresp
        if msi_in_rsp(0).bvalid = '0' then
            wait until rising_edge(clk) and msi_in_rsp(0).bvalid = '1';
        end if;
        msi_in(0).bready <= '0';

        -- Source 1 still pending; wait for it to be accepted
        wait until rising_edge(clk) and msi_in_rsp(1).awready = '1';
        msi_in(1).awvalid <= '0';
        msi_in(1).wvalid  <= '0';

        -- Source 1 now routed: target_sel = 1
        assert target_sel = 1
            report "Test 5 FAILED: expected src1 served second (target_sel=1), got " &
                   integer'image(target_sel)
            severity failure;

        -- Wait for src1 bresp
        if msi_in_rsp(1).bvalid = '0' then
            wait until rising_edge(clk) and msi_in_rsp(1).bvalid = '1';
        end if;
        msi_in(1).bready <= '0';

        report "Test 5 PASSED";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 6: Target routing: source 0 with dest=1 -> target_sel=1
        -----------------------------------------------------------------------
        report "Test 6: Source 0 with dest=1, verify target_sel=1";
        send_msi(msi_in(0), msi_in_rsp(0), 1, 16#80#);
        assert target_sel = 1
            report "Test 6 FAILED: expected target_sel=1, got " &
                   integer'image(target_sel)
            severity failure;
        report "Test 6 PASSED";
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        report "=== ALL MSI_ROUTER TESTS PASSED ===";
        std.env.finish;
    end process;

end architecture;

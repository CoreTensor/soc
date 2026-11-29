-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: tb_irq_mmio_mux.vhd
-- Standard: VHDL-2008
-- Testbench for irq_mmio_mux (AXI4-to-AXI-Lite demux for LAPIC/IOAPIC/HPET)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi4lite_pkg.all;
use work.soc_infra_pkg.all;

entity tb_irq_mmio_mux is
end entity;

architecture tb of tb_irq_mmio_mux is

    constant CLK_PERIOD : time := 10 ns;
    constant NUM_CORES  : natural := 2;

    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    -- AXI4 master signals (driven by testbench)
    signal axi4_in  : axi4_m2s_t := AXI4_M2S_INIT;
    signal axi4_out : axi4_s2m_t;

    -- Single LAPIC AXI-Lite port + core select
    signal lapic_out : axi4lite_master_out_t;
    signal lapic_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;
    signal lapic_sel : natural range 0 to NUM_CORES-1;

    -- IOAPIC AXI-Lite
    signal ioapic_out : axi4lite_master_out_t;
    signal ioapic_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- HPET AXI-Lite
    signal hpet_out : axi4lite_master_out_t;
    signal hpet_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- Stub registers
    signal lapic_reg0  : std_logic_vector(31 downto 0) := (others => '0');
    signal lapic_reg1  : std_logic_vector(31 downto 0) := (others => '0');
    signal ioapic_reg  : std_logic_vector(31 downto 0) := (others => '0');
    signal hpet_reg    : std_logic_vector(31 downto 0) := (others => '0');

    -- Capture which core was selected during last LAPIC transaction
    signal last_lapic_sel : natural range 0 to NUM_CORES-1 := 0;

begin

    clk <= not clk after CLK_PERIOD / 2;

    ---------------------------------------------------------------------------
    -- DUT
    ---------------------------------------------------------------------------
    dut : entity work.irq_mmio_mux
        generic map (
            G_NUM_CORES => NUM_CORES
        )
        port map (
            clk        => clk,
            rst_n      => rst_n,
            s_axi_in   => axi4_in,
            s_axi_out  => axi4_out,
            lapic_out  => lapic_out,
            lapic_in   => lapic_in,
            lapic_sel  => lapic_sel,
            ioapic_out => ioapic_out,
            ioapic_in  => ioapic_in,
            hpet_out   => hpet_out,
            hpet_in    => hpet_in
        );

    ---------------------------------------------------------------------------
    -- Stub slave: LAPIC (proper AXI-Lite: hold valid until ready)
    ---------------------------------------------------------------------------
    p_lapic : process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                lapic_in   <= AXIL_SLAVE_OUT_INIT;
                lapic_reg0 <= (others => '0');
                lapic_reg1 <= (others => '0');
            else
                -- Accept read address (one-shot)
                if lapic_out.arvalid = '1' and lapic_in.arready = '0' and
                   lapic_in.rvalid = '0' then
                    lapic_in.arready <= '1';
                    -- Set up read response (held until rready)
                    lapic_in.rdata   <= x"AA0000" &
                        std_logic_vector(to_unsigned(lapic_sel, 8));
                    lapic_in.rresp   <= AXIL_RESP_OKAY;
                    lapic_in.rvalid  <= '1';
                    last_lapic_sel   <= lapic_sel;
                else
                    lapic_in.arready <= '0';
                end if;

                -- Clear rvalid when rready accepted
                if lapic_in.rvalid = '1' and lapic_out.rready = '1' then
                    lapic_in.rvalid <= '0';
                end if;

                -- Accept write address+data (one-shot)
                if lapic_out.awvalid = '1' and lapic_out.wvalid = '1' and
                   lapic_in.awready = '0' and lapic_in.bvalid = '0' then
                    lapic_in.awready <= '1';
                    lapic_in.wready  <= '1';
                    if lapic_sel = 0 then
                        lapic_reg0 <= lapic_out.wdata;
                    else
                        lapic_reg1 <= lapic_out.wdata;
                    end if;
                    -- Set up write response (held until bready)
                    lapic_in.bresp   <= AXIL_RESP_OKAY;
                    lapic_in.bvalid  <= '1';
                    last_lapic_sel   <= lapic_sel;
                else
                    lapic_in.awready <= '0';
                    lapic_in.wready  <= '0';
                end if;

                -- Clear bvalid when bready accepted
                if lapic_in.bvalid = '1' and lapic_out.bready = '1' then
                    lapic_in.bvalid <= '0';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Stub slave: IOAPIC
    ---------------------------------------------------------------------------
    p_ioapic : process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                ioapic_in  <= AXIL_SLAVE_OUT_INIT;
                ioapic_reg <= (others => '0');
            else
                -- Read
                if ioapic_out.arvalid = '1' and ioapic_in.arready = '0' and
                   ioapic_in.rvalid = '0' then
                    ioapic_in.arready <= '1';
                    ioapic_in.rdata   <= x"10AC1C00";
                    ioapic_in.rresp   <= AXIL_RESP_OKAY;
                    ioapic_in.rvalid  <= '1';
                else
                    ioapic_in.arready <= '0';
                end if;

                if ioapic_in.rvalid = '1' and ioapic_out.rready = '1' then
                    ioapic_in.rvalid <= '0';
                end if;

                -- Write
                if ioapic_out.awvalid = '1' and ioapic_out.wvalid = '1' and
                   ioapic_in.awready = '0' and ioapic_in.bvalid = '0' then
                    ioapic_in.awready <= '1';
                    ioapic_in.wready  <= '1';
                    ioapic_reg        <= ioapic_out.wdata;
                    ioapic_in.bresp   <= AXIL_RESP_OKAY;
                    ioapic_in.bvalid  <= '1';
                else
                    ioapic_in.awready <= '0';
                    ioapic_in.wready  <= '0';
                end if;

                if ioapic_in.bvalid = '1' and ioapic_out.bready = '1' then
                    ioapic_in.bvalid <= '0';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Stub slave: HPET
    ---------------------------------------------------------------------------
    p_hpet : process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                hpet_in  <= AXIL_SLAVE_OUT_INIT;
                hpet_reg <= (others => '0');
            else
                -- Read
                if hpet_out.arvalid = '1' and hpet_in.arready = '0' and
                   hpet_in.rvalid = '0' then
                    hpet_in.arready <= '1';
                    hpet_in.rdata   <= x"FED0BEEF";
                    hpet_in.rresp   <= AXIL_RESP_OKAY;
                    hpet_in.rvalid  <= '1';
                else
                    hpet_in.arready <= '0';
                end if;

                if hpet_in.rvalid = '1' and hpet_out.rready = '1' then
                    hpet_in.rvalid <= '0';
                end if;

                -- Write
                if hpet_out.awvalid = '1' and hpet_out.wvalid = '1' and
                   hpet_in.awready = '0' and hpet_in.bvalid = '0' then
                    hpet_in.awready <= '1';
                    hpet_in.wready  <= '1';
                    hpet_reg        <= hpet_out.wdata;
                    hpet_in.bresp   <= AXIL_RESP_OKAY;
                    hpet_in.bvalid  <= '1';
                else
                    hpet_in.awready <= '0';
                    hpet_in.wready  <= '0';
                end if;

                if hpet_in.bvalid = '1' and hpet_out.bready = '1' then
                    hpet_in.bvalid <= '0';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Main test process
    ---------------------------------------------------------------------------
    test_proc : process

        procedure axi4_write(
            addr64 : std_logic_vector(63 downto 0);
            id4    : std_logic_vector(3 downto 0);
            data32 : std_logic_vector(31 downto 0)
        ) is
            variable wdata128 : std_logic_vector(127 downto 0) := (others => '0');
            variable wstrb16  : std_logic_vector(15 downto 0)  := (others => '0');
            variable word_sel : std_logic_vector(1 downto 0);
        begin
            word_sel := addr64(3 downto 2);
            case word_sel is
                when "00" =>
                    wdata128( 31 downto  0) := data32;
                    wstrb16(  3 downto  0)  := "1111";
                when "01" =>
                    wdata128( 63 downto 32) := data32;
                    wstrb16(  7 downto  4)  := "1111";
                when "10" =>
                    wdata128( 95 downto 64) := data32;
                    wstrb16( 11 downto  8)  := "1111";
                when "11" =>
                    wdata128(127 downto 96) := data32;
                    wstrb16( 15 downto 12)  := "1111";
                when others =>
                    wdata128(31 downto 0) := data32;
                    wstrb16(3 downto 0)   := "1111";
            end case;

            axi4_in.awaddr  <= addr64;
            axi4_in.awid    <= id4;
            axi4_in.awlen   <= x"00";
            axi4_in.awsize  <= "010";
            axi4_in.awburst <= "01";
            axi4_in.awvalid <= '1';
            axi4_in.wdata   <= wdata128;
            axi4_in.wstrb   <= wstrb16;
            axi4_in.wlast   <= '1';
            axi4_in.wvalid  <= '1';
            axi4_in.bready  <= '1';

            -- Wait for AW accepted
            wait until rising_edge(clk) and axi4_out.awready = '1';
            axi4_in.awvalid <= '0';

            -- Wait for W accepted (may be same cycle or later)
            if axi4_out.wready = '0' then
                wait until rising_edge(clk) and axi4_out.wready = '1';
            end if;
            axi4_in.wvalid <= '0';

            -- Wait for B response
            if axi4_out.bvalid = '0' then
                wait until rising_edge(clk) and axi4_out.bvalid = '1';
            end if;
            axi4_in.bready <= '0';
            wait until rising_edge(clk);
        end procedure;

        procedure axi4_read(
            addr64 : in  std_logic_vector(63 downto 0);
            id4    : in  std_logic_vector(3 downto 0);
            data32 : out std_logic_vector(31 downto 0);
            rresp  : out std_logic_vector(1 downto 0)
        ) is
            variable word_sel : std_logic_vector(1 downto 0);
        begin
            axi4_in.araddr  <= addr64;
            axi4_in.arid    <= id4;
            axi4_in.arlen   <= x"00";
            axi4_in.arsize  <= "010";
            axi4_in.arburst <= "01";
            axi4_in.arvalid <= '1';
            axi4_in.rready  <= '1';

            wait until rising_edge(clk) and axi4_out.arready = '1';
            axi4_in.arvalid <= '0';

            if axi4_out.rvalid = '0' then
                wait until rising_edge(clk) and axi4_out.rvalid = '1';
            end if;

            word_sel := addr64(3 downto 2);
            case word_sel is
                when "00"   => data32 := axi4_out.rdata( 31 downto  0);
                when "01"   => data32 := axi4_out.rdata( 63 downto 32);
                when "10"   => data32 := axi4_out.rdata( 95 downto 64);
                when "11"   => data32 := axi4_out.rdata(127 downto 96);
                when others => data32 := axi4_out.rdata( 31 downto  0);
            end case;
            rresp := axi4_out.rresp;

            axi4_in.rready <= '0';
            wait until rising_edge(clk);
        end procedure;

        variable rdata : std_logic_vector(31 downto 0);
        variable rresp : std_logic_vector(1 downto 0);

    begin
        wait for CLK_PERIOD * 3;
        rst_n <= '1';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: Write to LAPIC core 0 (AXI ID=0)
        -----------------------------------------------------------------------
        report "Test 1: Write to LAPIC range with AXI ID=0 -> core 0";
        axi4_write(x"00000000" & x"FEE00080", x"0", x"DEAD0000");
        assert lapic_reg0 = x"DEAD0000"
            report "Test 1 FAIL: LAPIC0 reg = " & to_hstring(lapic_reg0)
            severity failure;
        assert last_lapic_sel = 0
            report "Test 1 FAIL: lapic_sel should be 0"
            severity failure;
        report "Test 1: PASS";

        -----------------------------------------------------------------------
        -- Test 2: Write to LAPIC core 1 (AXI ID=1)
        -----------------------------------------------------------------------
        report "Test 2: Write to LAPIC range with AXI ID=1 -> core 1";
        axi4_write(x"00000000" & x"FEE00080", x"1", x"DEAD0001");
        assert lapic_reg1 = x"DEAD0001"
            report "Test 2 FAIL: LAPIC1 reg = " & to_hstring(lapic_reg1)
            severity failure;
        assert last_lapic_sel = 1
            report "Test 2 FAIL: lapic_sel should be 1"
            severity failure;
        report "Test 2: PASS";

        -----------------------------------------------------------------------
        -- Test 3: Read from LAPIC core 0 (AXI ID=0)
        -----------------------------------------------------------------------
        report "Test 3: Read from LAPIC range with AXI ID=0";
        axi4_read(x"00000000" & x"FEE00080", x"0", rdata, rresp);
        assert rdata = x"AA000000"
            report "Test 3 FAIL: rdata = " & to_hstring(rdata)
            severity failure;
        assert rresp = AXIL_RESP_OKAY
            report "Test 3 FAIL: rresp should be OKAY" severity failure;
        report "Test 3: PASS";

        -----------------------------------------------------------------------
        -- Test 4: Write to IOAPIC range
        -----------------------------------------------------------------------
        report "Test 4: Write to IOAPIC range (0xFEC00000)";
        axi4_write(x"00000000" & x"FEC00000", x"0", x"CAFE0004");
        assert ioapic_reg = x"CAFE0004"
            report "Test 4 FAIL: IOAPIC reg = " & to_hstring(ioapic_reg)
            severity failure;
        report "Test 4: PASS";

        -----------------------------------------------------------------------
        -- Test 5: Read from IOAPIC range
        -----------------------------------------------------------------------
        report "Test 5: Read from IOAPIC range";
        axi4_read(x"00000000" & x"FEC00000", x"0", rdata, rresp);
        assert rdata = x"10AC1C00"
            report "Test 5 FAIL: rdata = " & to_hstring(rdata)
            severity failure;
        assert rresp = AXIL_RESP_OKAY
            report "Test 5 FAIL: rresp should be OKAY" severity failure;
        report "Test 5: PASS";

        -----------------------------------------------------------------------
        -- Test 6: Write to HPET range
        -----------------------------------------------------------------------
        report "Test 6: Write to HPET range (0xFED00010)";
        axi4_write(x"00000000" & x"FED00010", x"0", x"BEEF0006");
        assert hpet_reg = x"BEEF0006"
            report "Test 6 FAIL: HPET reg = " & to_hstring(hpet_reg)
            severity failure;
        report "Test 6: PASS";

        -----------------------------------------------------------------------
        -- Test 7: Read from HPET range
        -----------------------------------------------------------------------
        report "Test 7: Read from HPET range";
        axi4_read(x"00000000" & x"FED00010", x"0", rdata, rresp);
        assert rdata = x"FED0BEEF"
            report "Test 7 FAIL: rdata = " & to_hstring(rdata)
            severity failure;
        assert rresp = AXIL_RESP_OKAY
            report "Test 7 FAIL: rresp should be OKAY" severity failure;
        report "Test 7: PASS";

        -----------------------------------------------------------------------
        -- Test 8: Back-to-back same target (two LAPIC writes to core 0)
        -----------------------------------------------------------------------
        report "Test 8: Back-to-back same target";
        axi4_write(x"00000000" & x"FEE00080", x"0", x"11110000");
        axi4_write(x"00000000" & x"FEE00080", x"0", x"22220000");
        assert lapic_reg0 = x"22220000"
            report "Test 8 FAIL: LAPIC0 reg should be 0x22220000, got " & to_hstring(lapic_reg0)
            severity failure;
        report "Test 8: PASS";

        -----------------------------------------------------------------------
        -- Test 9: Unknown address (verify no hang)
        -----------------------------------------------------------------------
        report "Test 9: Unknown address";
        axi4_read(x"00000000" & x"FF000000", x"0", rdata, rresp);
        report "Test 9: rresp = " & to_hstring(rresp) & " rdata = " & to_hstring(rdata);
        -- Just verify we didn't hang (test completes)
        report "Test 9: PASS (no hang)";

        -----------------------------------------------------------------------
        report "=== ALL IRQ_MMIO_MUX TESTS PASSED ===";
        std.env.finish;
    end process;

end architecture;

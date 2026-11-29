-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: tb_lapic.vhd
-- Standard: VHDL-2008
-- Testbench for Local APIC

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;

entity tb_lapic is
end entity;

architecture tb of tb_lapic is
    constant CLK_PERIOD : time := 10 ns;

    signal clk       : std_logic := '0';
    signal rst       : std_logic := '1';
    signal s_axi_in  : axi4lite_slave_in_t := AXIL_SLAVE_IN_INIT;
    signal s_axi_out : axi4lite_slave_out_t;

    signal cpu_intr      : std_logic;
    signal cpu_vector    : std_logic_vector(7 downto 0);
    signal cpu_intr_ack  : std_logic := '0';
    signal timer_tick    : std_logic := '0';
    signal ipi_send      : std_logic;
    signal ipi_dest      : std_logic_vector(7 downto 0);
    signal ipi_vector    : std_logic_vector(7 downto 0);
    signal ipi_mode      : std_logic_vector(2 downto 0);
    signal ipi_recv_valid  : std_logic := '0';
    signal ipi_recv_vector : std_logic_vector(7 downto 0) := x"00";
    signal lint0_pin     : std_logic := '0';
    signal lint1_pin     : std_logic := '0';

    -- Register offsets (as 32-bit addresses)
    constant REG_LAPIC_ID   : std_logic_vector(31 downto 0) := x"00000020";
    constant REG_VERSION    : std_logic_vector(31 downto 0) := x"00000030";
    constant REG_TPR        : std_logic_vector(31 downto 0) := x"00000080";
    constant REG_EOI        : std_logic_vector(31 downto 0) := x"000000B0";
    constant REG_SVR        : std_logic_vector(31 downto 0) := x"000000F0";
    constant REG_LVT_TIMER  : std_logic_vector(31 downto 0) := x"00000320";
    constant REG_LVT_LINT0  : std_logic_vector(31 downto 0) := x"00000350";
    constant REG_LVT_LINT1  : std_logic_vector(31 downto 0) := x"00000360";
    constant REG_TIMER_INIT : std_logic_vector(31 downto 0) := x"00000380";
    constant REG_TIMER_DIV  : std_logic_vector(31 downto 0) := x"000003E0";
    constant REG_ICR_LO     : std_logic_vector(31 downto 0) := x"00000300";
    constant REG_ICR_HI     : std_logic_vector(31 downto 0) := x"00000310";
    constant REG_ISR_BASE   : std_logic_vector(31 downto 0) := x"00000100";
    constant REG_IRR_BASE   : std_logic_vector(31 downto 0) := x"00000200";

begin

    clk <= not clk after CLK_PERIOD / 2;

    dut : entity work.lapic
        generic map (
            G_APIC_ID => x"05"
        )
        port map (
            clk            => clk,
            rst            => rst,
            s_axi_in       => s_axi_in,
            s_axi_out      => s_axi_out,
            cpu_intr        => cpu_intr,
            cpu_vector      => cpu_vector,
            cpu_intr_ack    => cpu_intr_ack,
            timer_tick      => timer_tick,
            ipi_send        => ipi_send,
            ipi_dest        => ipi_dest,
            ipi_vector      => ipi_vector,
            ipi_mode        => ipi_mode,
            ipi_recv_valid  => ipi_recv_valid,
            ipi_recv_vector => ipi_recv_vector,
            lint0_pin       => lint0_pin,
            lint1_pin       => lint1_pin
        );

    process
        procedure axil_write(addr, data : std_logic_vector(31 downto 0)) is
        begin
            s_axi_in.awaddr <= addr; s_axi_in.awvalid <= '1';
            s_axi_in.wdata <= data; s_axi_in.wstrb <= "1111"; s_axi_in.wvalid <= '1';
            s_axi_in.bready <= '1';
            wait until rising_edge(clk) and s_axi_out.awready = '1';
            s_axi_in.awvalid <= '0'; s_axi_in.wvalid <= '0';
            if s_axi_out.bvalid = '0' then
                wait until rising_edge(clk) and s_axi_out.bvalid = '1';
            end if;
            s_axi_in.bready <= '0';
            wait until rising_edge(clk);
        end procedure;

        procedure axil_read(addr : std_logic_vector(31 downto 0);
                            data : out std_logic_vector(31 downto 0)) is
        begin
            s_axi_in.araddr <= addr; s_axi_in.arvalid <= '1'; s_axi_in.rready <= '1';
            wait until rising_edge(clk) and s_axi_out.arready = '1';
            s_axi_in.arvalid <= '0';
            if s_axi_out.rvalid = '0' then
                wait until rising_edge(clk) and s_axi_out.rvalid = '1';
            end if;
            data := s_axi_out.rdata;
            s_axi_in.rready <= '0';
            wait until rising_edge(clk);
        end procedure;

        -- Wait for cpu_intr to assert, with a timeout
        procedure wait_for_intr(timeout_cycles : natural) is
            variable count : natural := 0;
        begin
            while cpu_intr = '0' and count < timeout_cycles loop
                wait until rising_edge(clk);
                count := count + 1;
            end loop;
            assert cpu_intr = '1'
                report "Timed out waiting for cpu_intr" severity failure;
        end procedure;

        variable rdata : std_logic_vector(31 downto 0);
    begin
        wait for CLK_PERIOD * 3;
        rst <= '0';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: Read LAPIC ID register
        -----------------------------------------------------------------------
        report "Test 1: Read LAPIC ID register (BUG-2: ID format)";
        axil_read(REG_LAPIC_ID, rdata);
        -- Intel SDM: APIC ID in bits[31:24]. G_APIC_ID=0x05 => 0x05000000
        assert rdata = x"05000000"
            report "Test 1 FAIL: LAPIC ID = " & to_hstring(rdata) &
                   ", expected 0x05000000 (Intel format bits[31:24])"
            severity failure;
        report "Test 1 PASSED: LAPIC ID = " & to_hstring(rdata);

        -----------------------------------------------------------------------
        -- Test 2: Read/write TPR
        -----------------------------------------------------------------------
        report "Test 2: Read/write TPR";
        axil_write(REG_TPR, x"00000042");
        axil_read(REG_TPR, rdata);
        assert rdata(7 downto 0) = x"42"
            report "Test 2 FAIL: TPR = " & to_hstring(rdata) &
                   ", expected 0x42 in bits [7:0]" severity failure;
        report "Test 2 PASSED: TPR = 0x" & to_hstring(rdata(7 downto 0));

        -- Reset TPR to 0 for subsequent tests
        axil_write(REG_TPR, x"00000000");

        -----------------------------------------------------------------------
        -- Test 3: MSI write delivery (IPI receive path)
        -----------------------------------------------------------------------
        report "Test 3: MSI write delivery via ipi_recv";

        -- Enable the APIC: SVR bit 8 = 1, spurious vector = 0xFF
        axil_write(REG_SVR, x"000001FF");

        -- Simulate receiving an IPI with vector 0x60
        ipi_recv_valid  <= '1';
        ipi_recv_vector <= x"60";
        wait until rising_edge(clk);
        ipi_recv_valid  <= '0';
        ipi_recv_vector <= x"00";

        -- Wait for cpu_intr to assert (IRR bit set, priority > PPR)
        wait_for_intr(10);

        assert cpu_vector = x"60"
            report "Test 3 FAIL: cpu_vector = " & to_hstring(cpu_vector) &
                   ", expected 0x60" severity failure;
        report "Test 3: cpu_intr asserted with vector 0x" & to_hstring(cpu_vector);

        -- Acknowledge the interrupt (moves IRR -> ISR)
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -- Write EOI to clear ISR
        axil_write(REG_EOI, x"00000000");

        -- Verify cpu_intr deasserted (no pending interrupts)
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        assert cpu_intr = '0'
            report "Test 3 FAIL: cpu_intr still asserted after EOI" severity failure;
        report "Test 3 PASSED: MSI delivery and EOI cleared ISR";

        -----------------------------------------------------------------------
        -- Test 4: Timer one-shot interrupt
        -----------------------------------------------------------------------
        report "Test 4: Timer one-shot interrupt";

        -- Set divide config to divide-by-1 (value 0b1011 = 0xB)
        axil_write(REG_TIMER_DIV, x"0000000B");

        -- Configure LVT Timer: unmasked, one-shot (bit 17=0), vector 0x50
        -- bit 16 = 0 (unmasked), bit 17 = 0 (one-shot)
        axil_write(REG_LVT_TIMER, x"00000050");

        -- Write initial count = 3 (small value for fast test)
        -- This also starts the timer
        axil_write(REG_TIMER_INIT, x"00000003");

        -- Provide timer ticks: the timer needs prescaler ticks to count down
        -- With divide-by-1, each timer_tick decrements once
        -- Count 3 -> 2 -> 1 -> 0 (fire on reaching 0), need 4 ticks total
        -- (3 ticks to decrement 3->2->1->0, then 1 more tick at 0 to fire)
        for i in 0 to 9 loop
            timer_tick <= '1';
            wait until rising_edge(clk);
            timer_tick <= '0';
            wait until rising_edge(clk);
        end loop;

        -- Wait for interrupt to propagate
        wait_for_intr(10);

        assert cpu_vector = x"50"
            report "Test 4 FAIL: cpu_vector = " & to_hstring(cpu_vector) &
                   ", expected 0x50" severity failure;
        report "Test 4: Timer interrupt fired with vector 0x" & to_hstring(cpu_vector);

        -- Acknowledge and EOI
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        axil_write(REG_EOI, x"00000000");
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        assert cpu_intr = '0'
            report "Test 4 FAIL: cpu_intr still asserted after timer EOI" severity failure;
        report "Test 4 PASSED: Timer one-shot interrupt delivered and cleared";

        -----------------------------------------------------------------------
        -- Test 5: LINT0 interrupt delivery
        -----------------------------------------------------------------------
        report "Test 5: LINT0 interrupt delivery";

        -- Configure LVT_LINT0: unmasked (bit 16=0), vector 0x40
        axil_write(REG_LVT_LINT0, x"00000040");

        -- Rising edge on lint0_pin
        lint0_pin <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        lint0_pin <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        lint0_pin <= '0';

        -- Wait for interrupt
        wait_for_intr(10);

        assert cpu_vector = x"40"
            report "Test 5 FAIL: cpu_vector = " & to_hstring(cpu_vector) &
                   ", expected 0x40" severity failure;
        report "Test 5: LINT0 interrupt with vector 0x" & to_hstring(cpu_vector);

        -- Acknowledge and EOI
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        axil_write(REG_EOI, x"00000000");
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        assert cpu_intr = '0'
            report "Test 5 FAIL: cpu_intr still asserted after LINT0 EOI" severity failure;
        report "Test 5 PASSED: LINT0 interrupt delivered and cleared";

        -----------------------------------------------------------------------
        -- Test 6: LINT1 interrupt delivery
        -----------------------------------------------------------------------
        report "Test 6: LINT1 interrupt delivery";

        -- Configure LVT_LINT1: unmasked (bit 16=0), vector 0x41
        axil_write(REG_LVT_LINT1, x"00000041");

        -- Rising edge on lint1_pin
        lint1_pin <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        lint1_pin <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        lint1_pin <= '0';

        -- Wait for interrupt
        wait_for_intr(10);

        assert cpu_vector = x"41"
            report "Test 6 FAIL: cpu_vector = " & to_hstring(cpu_vector) &
                   ", expected 0x41" severity failure;
        report "Test 6: LINT1 interrupt with vector 0x" & to_hstring(cpu_vector);

        -- Acknowledge and EOI
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        axil_write(REG_EOI, x"00000000");
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        assert cpu_intr = '0'
            report "Test 6 FAIL: cpu_intr still asserted after LINT1 EOI" severity failure;
        report "Test 6 PASSED: LINT1 interrupt delivered and cleared";

        -----------------------------------------------------------------------
        -- Test 7: LINT masked -- no interrupt
        -----------------------------------------------------------------------
        report "Test 7: LINT0 masked -- no interrupt";

        -- Configure LVT_LINT0: masked (bit 16=1), vector 0x40
        axil_write(REG_LVT_LINT0, x"00010040");

        -- Rising edge on lint0_pin
        lint0_pin <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        lint0_pin <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        lint0_pin <= '0';

        -- Wait several cycles and verify NO interrupt
        for i in 0 to 9 loop
            wait until rising_edge(clk);
        end loop;

        assert cpu_intr = '0'
            report "Test 7 FAIL: cpu_intr asserted despite LINT0 being masked"
            severity failure;
        report "Test 7 PASSED: Masked LINT0 did not generate interrupt";

        -----------------------------------------------------------------------
        -- Test 8: MSI write delivery via AXI (BUG-1)
        -- AXI writes to addr 0x000 (MSI address pattern) should set IRR.
        -- Current RTL: addr 0x000 hits 'when others => null', IRR never set.
        -----------------------------------------------------------------------
        report "Test 8: MSI write delivery via AXI (BUG-1)";

        -- Ensure APIC is enabled (already from Test 3, but be explicit)
        axil_write(REG_SVR, x"000001FF");
        -- Ensure TPR=0 (no priority blocking)
        axil_write(REG_TPR, x"00000000");

        -- Send AXI write to addr=0x000 (MSI format), wdata=vector 0x60
        axil_write(x"00000000", x"00000060");

        -- Wait for interrupt to propagate
        for cyc in 1 to 10 loop
            wait until rising_edge(clk);
        end loop;

        assert cpu_intr = '1'
            report "Test 8 FAIL: cpu_intr not asserted after MSI write to addr 0x000"
            severity failure;
        assert cpu_vector = x"60"
            report "Test 8 FAIL: cpu_vector = " & to_hstring(cpu_vector) &
                   ", expected 0x60" severity failure;
        report "Test 8 PASSED: MSI write delivery works";

        -- Clean up: ACK + EOI
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        axil_write(REG_EOI, x"00000000");
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 9A: IPI send fires on ICR_LO write (BUG-3)
        -- Intel SDM: writing ICR_LO triggers IPI send as one-cycle pulse.
        -----------------------------------------------------------------------
        report "Test 9A: IPI send on ICR_LO write (BUG-3)";

        -- Write ICR_HI: dest APIC 0
        axil_write(REG_ICR_HI, x"00000000");

        -- Start ICR_LO write and watch for the pulse
        s_axi_in.awaddr <= REG_ICR_LO; s_axi_in.awvalid <= '1';
        s_axi_in.wdata <= x"00000030"; s_axi_in.wstrb <= "1111"; s_axi_in.wvalid <= '1';
        s_axi_in.bready <= '1';
        wait until rising_edge(clk) and s_axi_out.awready = '1';
        s_axi_in.awvalid <= '0'; s_axi_in.wvalid <= '0';

        -- ipi_send pulse appears on the SAME edge as awready
        assert ipi_send = '1'
            report "Test 9A FAIL: ipi_send not asserted after ICR_LO write"
            severity failure;
        assert ipi_vector = x"30"
            report "Test 9A FAIL: ipi_vector = " & to_hstring(ipi_vector) &
                   ", expected 0x30" severity failure;

        -- Complete write response handshake
        if s_axi_out.bvalid = '0' then
            wait until rising_edge(clk) and s_axi_out.bvalid = '1';
        end if;
        s_axi_in.bready <= '0';
        wait until rising_edge(clk);
        report "Test 9A PASSED: IPI send fires on ICR_LO write";

        -----------------------------------------------------------------------
        -- Test 9B: IPI send is one-shot pulse (BUG-3)
        -- Pulse should auto-clear after one cycle.
        -----------------------------------------------------------------------
        report "Test 9B: IPI send is one-shot (BUG-3)";

        -- After Test 9A, ipi_send should already be '0' (pulse cleared)
        assert ipi_send = '0'
            report "Test 9B FAIL: ipi_send still asserted (not a pulse)"
            severity failure;

        -- Write ICR_LO again and verify pulse duration = 1 cycle
        s_axi_in.awaddr <= REG_ICR_LO; s_axi_in.awvalid <= '1';
        s_axi_in.wdata <= x"00001030"; s_axi_in.wstrb <= "1111"; s_axi_in.wvalid <= '1';
        s_axi_in.bready <= '1';
        wait until rising_edge(clk) and s_axi_out.awready = '1';
        s_axi_in.awvalid <= '0'; s_axi_in.wvalid <= '0';

        -- Pulse should be high on this edge (same as awready)
        assert ipi_send = '1'
            report "Test 9B: ipi_send should be '1' on pulse cycle" severity failure;
        -- Next cycle: pulse must be gone
        wait until rising_edge(clk);
        assert ipi_send = '0'
            report "Test 9B FAIL: ipi_send still asserted after 1 cycle " &
                   "(not one-shot)" severity failure;

        -- Complete write response
        if s_axi_out.bvalid = '0' then
            wait until rising_edge(clk) and s_axi_out.bvalid = '1';
        end if;
        s_axi_in.bready <= '0';
        wait until rising_edge(clk);
        report "Test 9B PASSED: IPI send is one-shot pulse";

        -----------------------------------------------------------------------
        -- Test 10: TPR priority blocking (baseline)
        -- TPR=0x40 blocks vectors with priority class < 4.
        -----------------------------------------------------------------------
        report "Test 10: TPR priority blocking";

        -- Set TPR=0x40 (priority class 4)
        axil_write(REG_TPR, x"00000040");

        -- Inject IPI with vector 0x30 (priority class 3 — below TPR)
        ipi_recv_valid  <= '1';
        ipi_recv_vector <= x"30";
        wait until rising_edge(clk);
        ipi_recv_valid  <= '0';
        ipi_recv_vector <= x"00";

        -- Wait and verify NO interrupt (blocked by TPR)
        for cyc in 1 to 10 loop
            wait until rising_edge(clk);
        end loop;
        assert cpu_intr = '0'
            report "Test 10 FAIL: vector 0x30 should be blocked by TPR=0x40"
            severity failure;
        report "Test 10: vector 0x30 blocked by TPR=0x40 (correct)";

        -- Inject IPI with vector 0x50 (priority class 5 — above TPR)
        ipi_recv_valid  <= '1';
        ipi_recv_vector <= x"50";
        wait until rising_edge(clk);
        ipi_recv_valid  <= '0';
        ipi_recv_vector <= x"00";

        wait_for_intr(10);
        assert cpu_vector = x"50"
            report "Test 10 FAIL: cpu_vector = " & to_hstring(cpu_vector) &
                   ", expected 0x50" severity failure;
        report "Test 10 PASSED: TPR priority blocking works";

        -- Clean up: ACK + EOI + clear TPR
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        axil_write(REG_EOI, x"00000000");
        axil_write(REG_TPR, x"00000000");

        -- Also service the blocked vector 0x30 (now unblocked after TPR=0)
        wait_for_intr(10);
        assert cpu_vector = x"30"
            report "Test 10: unblocked vector should be 0x30, got " &
                   to_hstring(cpu_vector) severity failure;
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        axil_write(REG_EOI, x"00000000");
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 11: IRR/ISR register reads (baseline)
        -----------------------------------------------------------------------
        report "Test 11: IRR/ISR register reads";

        -- Inject IPI vector 0x60
        ipi_recv_valid  <= '1';
        ipi_recv_vector <= x"60";
        wait until rising_edge(clk);
        ipi_recv_valid  <= '0';
        ipi_recv_vector <= x"00";

        wait_for_intr(10);
        assert cpu_vector = x"60"
            report "Test 11: cpu_vector should be 0x60" severity failure;

        -- Read IRR word: vector 0x60 → word index = 0x60/32 = 3
        -- Offset = IRR_BASE + 3*0x10 = 0x200 + 0x30 = 0x230
        -- Bit position = 0x60 mod 32 = 0
        axil_read(x"00000230", rdata);
        assert rdata(0) = '1'
            report "Test 11 FAIL: IRR bit 0 of word 3 should be set for vector 0x60, " &
                   "got " & to_hstring(rdata) severity failure;
        report "Test 11: IRR[0x230] = " & to_hstring(rdata);

        -- ACK interrupt (moves IRR -> ISR)
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -- Read ISR word: 0x100 + 3*0x10 = 0x130
        axil_read(x"00000130", rdata);
        assert rdata(0) = '1'
            report "Test 11 FAIL: ISR bit 0 of word 3 should be set after ACK, " &
                   "got " & to_hstring(rdata) severity failure;
        report "Test 11: ISR[0x130] = " & to_hstring(rdata);

        -- EOI: clears ISR
        axil_write(REG_EOI, x"00000000");
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        axil_read(x"00000130", rdata);
        assert rdata(0) = '0'
            report "Test 11 FAIL: ISR should be cleared after EOI, " &
                   "got " & to_hstring(rdata) severity failure;
        report "Test 11 PASSED: IRR/ISR register reads correct";

        -----------------------------------------------------------------------
        -- Test 12: ICR_LO/ICR_HI readback (baseline)
        -----------------------------------------------------------------------
        report "Test 12: ICR readback";

        -- Write ICR_HI = dest APIC 5
        axil_write(REG_ICR_HI, x"05000000");
        -- Write ICR_LO = vector 0x30
        axil_write(REG_ICR_LO, x"00000030");

        -- Read back ICR_HI
        axil_read(REG_ICR_HI, rdata);
        assert rdata = x"05000000"
            report "Test 12 FAIL: ICR_HI = " & to_hstring(rdata) &
                   ", expected 0x05000000" severity failure;

        -- Read back ICR_LO
        axil_read(REG_ICR_LO, rdata);
        assert rdata(7 downto 0) = x"30"
            report "Test 12 FAIL: ICR_LO vector bits = " &
                   to_hstring(rdata(7 downto 0)) &
                   ", expected 0x30" severity failure;

        -- Verify IPI output ports
        assert ipi_dest = x"05"
            report "Test 12 FAIL: ipi_dest = " & to_hstring(ipi_dest) &
                   ", expected 0x05" severity failure;
        assert ipi_vector = x"30"
            report "Test 12 FAIL: ipi_vector = " & to_hstring(ipi_vector) &
                   ", expected 0x30" severity failure;
        report "Test 12 PASSED: ICR readback correct";

        -----------------------------------------------------------------------
        -- Test 13: LAPIC ACK race condition (BUG-8)
        -- If a higher-priority interrupt arrives between cpu_intr assert
        -- and cpu_intr_ack, the correct (presented) vector should be moved
        -- to ISR, not the new higher-priority one.
        -----------------------------------------------------------------------
        report "Test 13: LAPIC ACK race condition (BUG-8)";

        -- Ensure APIC enabled, TPR=0
        axil_write(REG_SVR, x"000001FF");
        axil_write(REG_TPR, x"00000000");

        -- Inject vector 0x40 (priority class 4)
        ipi_recv_valid  <= '1';
        ipi_recv_vector <= x"40";
        wait until rising_edge(clk);
        ipi_recv_valid  <= '0';
        ipi_recv_vector <= x"00";

        -- Wait for cpu_intr to assert with vector 0x40
        wait_for_intr(10);
        assert cpu_vector = x"40"
            report "Test 13: initial vector should be 0x40, got " &
                   to_hstring(cpu_vector) severity failure;

        -- Now inject a HIGHER priority vector 0x80 (class 8) BEFORE ack
        ipi_recv_valid  <= '1';
        ipi_recv_vector <= x"80";
        wait until rising_edge(clk);
        ipi_recv_valid  <= '0';
        ipi_recv_vector <= x"00";

        -- ACK: should acknowledge the PRESENTED vector (0x40), not 0x80
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -- Read ISR word for vector 0x40 (word index 2, bit 0)
        -- ISR_BASE + 2*0x10 = 0x100 + 0x20 = 0x120
        axil_read(x"00000120", rdata);
        assert rdata(0) = '1'
            report "Test 13 FAIL: ISR bit for vector 0x40 should be set, got " &
                   to_hstring(rdata) severity failure;

        -- Vector 0x80 should still be in IRR (word 4, bit 0)
        -- IRR_BASE + 4*0x10 = 0x200 + 0x40 = 0x240
        axil_read(x"00000240", rdata);
        assert rdata(0) = '1'
            report "Test 13 FAIL: IRR bit for vector 0x80 should still be set, got " &
                   to_hstring(rdata) severity failure;

        report "Test 13 PASSED: ACK race handled correctly";

        -- Clean up: EOI 0x40, ACK+EOI 0x80
        axil_write(REG_EOI, x"00000000");
        wait_for_intr(10);
        cpu_intr_ack <= '1';
        wait until rising_edge(clk);
        cpu_intr_ack <= '0';
        wait until rising_edge(clk);
        axil_write(REG_EOI, x"00000000");
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        report "=== ALL LAPIC TESTS PASSED ===";
        std.env.finish;
    end process;

end architecture;

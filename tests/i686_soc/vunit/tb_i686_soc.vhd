-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- G6 i686 Homogeneous SoC Testbench
-- VHDL-2008
--
-- Tests dual-core i686 SoC:
--   1. Core 0 (BSP) boots from Boot ROM (reset vector at 0xFFFFFFF0)
--   2. Core 0 executes boot code and halts
--   3. Testbench verifies Core 0 halted in boot ROM
--   4. (Future: Core 0 releases Core 1 via SoC Ctrl, Core 1 boots)
--
-- For now, tests single-core (BSP) boot to validate infrastructure.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

entity tb_i686_soc is
    generic (
        -- Path to boot ROM hex file
        G_BOOT_HEX : string := "work/boot/boot_code.hex";  -- built by make (i686_soc.mk)
        -- Path to DRAM preload hex file
        G_DRAM_HEX : string := "";
        -- Number of cores to test
        G_NUM_CORES : natural := 2
    );
end entity tb_i686_soc;

architecture sim of tb_i686_soc is

    -- Clock and reset
    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    -- UART
    signal uart_tx : std_logic;
    signal uart_rx : std_logic := '1';

    -- Debug outputs
    signal dbg_pc     : std_logic_vector(32*G_NUM_CORES-1 downto 0);
    signal dbg_halted : std_logic_vector(G_NUM_CORES-1 downto 0);

    -- Test hooks
    signal sim_done : std_logic;
    signal sim_pass : std_logic;

    -- Simulation control
    constant CLK_PERIOD : time := 20 ns;  -- 50 MHz
    signal cycle_count : natural := 0;

    -- Test timeout
    constant MAX_CYCLES : natural := 100000;

    -- Clock control
    signal clk_enable : boolean := true;

    -- Helper: extract PC for core i
    function get_core_pc(pc_array : std_logic_vector; core_idx : natural)
        return std_logic_vector is
    begin
        return pc_array(32*(core_idx+1)-1 downto 32*core_idx);
    end function;

begin

    ---------------------------------------------------------------------------
    -- DUT: i686 Multi-Core SoC
    ---------------------------------------------------------------------------
    u_dut : entity work.i686_soc_top
        generic map (
            G_NUM_CORES    => G_NUM_CORES,
            G_DRAM_SIZE_MB => 1,  -- 1 MB for simulation
            G_BOOT_HEX     => G_BOOT_HEX,
            G_DRAM_HEX     => G_DRAM_HEX
        )
        port map (
            clk   => clk,
            rst_n => rst_n,

            uart_tx => uart_tx,
            uart_rx => uart_rx,

            dbg_pc     => dbg_pc,
            dbg_halted => dbg_halted,

            sim_done => sim_done,
            sim_pass => sim_pass
        );

    ---------------------------------------------------------------------------
    -- Clock Generation
    ---------------------------------------------------------------------------
    clk_gen : process
    begin
        while clk_enable loop
            clk <= '0';
            wait for CLK_PERIOD / 2;
            clk <= '1';
            wait for CLK_PERIOD / 2;
        end loop;
        wait;
    end process;

    ---------------------------------------------------------------------------
    -- Cycle Counter
    ---------------------------------------------------------------------------
    cycle_counter : process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '1' then
                cycle_count <= cycle_count + 1;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Main Test Sequence
    ---------------------------------------------------------------------------
    test_proc : process
        variable core0_pc : std_logic_vector(31 downto 0);
        variable core0_halt_detected : boolean := false;
        variable test_passed : boolean := false;
    begin
        report "TB_I686_SOC: i686 Homogeneous SoC Test Starting" severity note;
        report "TB_I686_SOC: Boot ROM: " & G_BOOT_HEX severity note;
        report "TB_I686_SOC: Core count: " & integer'image(G_NUM_CORES) severity note;

        -- Initial reset
        rst_n <= '0';
        wait for CLK_PERIOD * 10;
        rst_n <= '1';
        report "TB_I686_SOC: Reset released at cycle 0" severity note;

        -----------------------------------------------------------------------
        -- Wait for Core 0 (BSP) to boot and halt
        -----------------------------------------------------------------------
        report "TB_I686_SOC: ========== Core 0 Boot Phase ==========" severity note;

        wait for CLK_PERIOD * 20;
        core0_pc := get_core_pc(dbg_pc, 0);
        report "TB_I686_SOC: Initial Core 0 PC = " & to_hstring(core0_pc) severity note;

        -- Wait for Core 0 to halt
        for i in 1 to 5000 loop
            wait for CLK_PERIOD * 10;

            if dbg_halted(0) = '1' and not core0_halt_detected then
                core0_halt_detected := true;
                core0_pc := get_core_pc(dbg_pc, 0);
                report "TB_I686_SOC: Core 0 HALTED at cycle " & integer'image(cycle_count) &
                       " PC=" & to_hstring(core0_pc) severity note;
                wait for CLK_PERIOD * 100;
                exit;
            end if;

            if cycle_count >= MAX_CYCLES then
                report "TB_I686_SOC: Core 0 TIMEOUT at cycle " & integer'image(cycle_count) severity error;
                exit;
            end if;

            if (i mod 100) = 0 then
                core0_pc := get_core_pc(dbg_pc, 0);
                report "TB_I686_SOC: Cycle " & integer'image(cycle_count) &
                       " Core0_PC=" & to_hstring(core0_pc) &
                       " halted=" & std_logic'image(dbg_halted(0)) severity note;
            end if;
        end loop;

        -----------------------------------------------------------------------
        -- Validate Core 0 PC is in boot ROM range
        -----------------------------------------------------------------------
        core0_pc := get_core_pc(dbg_pc, 0);

        -- Boot ROM is at 0xFFFF_0000 - 0xFFFF_FFFF
        -- PC should be in this range after executing boot code
        if core0_pc(31 downto 16) = x"FFFF" or core0_pc(31 downto 12) = x"0000F" then
            report "TB_I686_SOC: Core 0 PC in expected range: " & to_hstring(core0_pc) severity note;
            test_passed := core0_halt_detected;
        else
            report "TB_I686_SOC: Core 0 PC NOT in expected boot ROM range: " &
                   to_hstring(core0_pc) severity warning;
            test_passed := false;
        end if;

        -----------------------------------------------------------------------
        -- Check other cores are held in reset
        -----------------------------------------------------------------------
        if G_NUM_CORES > 1 then
            for i in 1 to G_NUM_CORES-1 loop
                -- Cores 1..N-1 should not be halted (they're in reset, not running)
                -- Their PC may be undefined or at reset vector
                report "TB_I686_SOC: Core " & integer'image(i) &
                       " PC=" & to_hstring(get_core_pc(dbg_pc, i)) &
                       " halted=" & std_logic'image(dbg_halted(i)) severity note;
            end loop;
        end if;

        -----------------------------------------------------------------------
        -- Final Status Report
        -----------------------------------------------------------------------
        report "TB_I686_SOC: ========================================" severity note;

        if core0_halt_detected and test_passed then
            report "TB_I686_SOC: Core 0 (BSP): PASSED (halted in boot ROM)" severity note;
            report "TB_I686_SOC: ========================================" severity note;
            report "TB_I686_SOC: I686 HOMOGENEOUS SOC TEST PASSED" severity note;
            report "TB_I686_SOC: ========================================" severity note;
        else
            if not core0_halt_detected then
                report "TB_I686_SOC: Core 0 (BSP): FAILED (did not halt)" severity error;
            else
                report "TB_I686_SOC: Core 0 (BSP): FAILED (PC not in boot ROM)" severity error;
            end if;
            report "TB_I686_SOC: ========================================" severity error;
            report "TB_I686_SOC: I686 HOMOGENEOUS SOC TEST FAILED" severity error;
            report "TB_I686_SOC: ========================================" severity error;
        end if;

        -- Stop clock and end simulation
        clk_enable <= false;
        wait;
    end process;

end architecture sim;

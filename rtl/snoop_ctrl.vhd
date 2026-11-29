-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor Snoop Broadcast Controller
-- VHDL-2008
--
-- Monitors AXI write handshakes from each core and broadcasts invalidation
-- snoops to all OTHER cores.  Write-through caches simplify coherence:
-- snoops only need to INVALIDATE, no data writeback or ownership protocol.
--
-- Also handles CLFLUSH broadcast: enqueues invalidation to all other cores
-- and waits for all to acknowledge before signalling completion.
--
-- Architecture:
--   Input capture  -> Priority arbiter -> Per-target FIFOs -> Output FSMs
--
-- Self-snoop filtering: a core's own writes never snoop itself.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.soc_infra_pkg.all;
use work.safe_numeric_pkg.all;

entity snoop_ctrl is
    generic (
        G_NUM_CORES : natural range 1 to MAX_CORES := 2
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- AXI write observation (per-core, 32-bit address side)
        core_aw_valid : in  std_logic_vector(G_NUM_CORES-1 downto 0);
        core_aw_ready : in  std_logic_vector(G_NUM_CORES-1 downto 0);
        core_aw_addr  : in  word32_array_t(0 to G_NUM_CORES-1);

        -- CLFLUSH broadcast
        core_clflush_req  : in  std_logic_vector(G_NUM_CORES-1 downto 0);
        core_clflush_addr : in  word32_array_t(0 to G_NUM_CORES-1);
        core_clflush_ack  : out std_logic_vector(G_NUM_CORES-1 downto 0);

        -- Snoop output per core
        snoop_req  : out std_logic_vector(G_NUM_CORES-1 downto 0);
        snoop_addr : out word32_array_t(0 to G_NUM_CORES-1);
        snoop_inv  : out std_logic_vector(G_NUM_CORES-1 downto 0);
        snoop_ack  : in  std_logic_vector(G_NUM_CORES-1 downto 0);

        -- Drain status (all FIFOs empty, all FSMs idle)
        snoop_drain_complete : out std_logic
    );
end entity snoop_ctrl;

architecture rtl of snoop_ctrl is
begin

    ---------------------------------------------------------------------------
    -- Single-Core Bypass: No snoops needed
    ---------------------------------------------------------------------------
    gen_single_core : if G_NUM_CORES = 1 generate
        snoop_req            <= (others => '0');
        snoop_addr           <= (others => (others => '0'));
        snoop_inv            <= (others => '0');
        core_clflush_ack     <= core_clflush_req;  -- Immediate ack
        snoop_drain_complete <= '1';
    end generate gen_single_core;

    ---------------------------------------------------------------------------
    -- Multi-Core: Snoop broadcast with per-target FIFOs
    ---------------------------------------------------------------------------
    gen_multi_core : if G_NUM_CORES > 1 generate

        constant FIFO_DEPTH : natural := 4;

        -- FIFO entry: address + CLFLUSH tag
        type fifo_entry_t is record
            addr       : std_logic_vector(31 downto 0);
            is_clflush : std_logic;
        end record fifo_entry_t;

        type fifo_mem_t is array (0 to FIFO_DEPTH-1) of fifo_entry_t;
        type fifo_mem_array_t is array (0 to G_NUM_CORES-1) of fifo_mem_t;
        type ptr_array_t is array (0 to G_NUM_CORES-1) of unsigned(1 downto 0);
        type count_array_t is array (0 to G_NUM_CORES-1) of unsigned(2 downto 0);

        -- Per-target FIFO state
        signal fifo_mem_r  : fifo_mem_array_t;
        signal fifo_wr_ptr : ptr_array_t := (others => (others => '0'));
        signal fifo_rd_ptr : ptr_array_t := (others => (others => '0'));
        signal fifo_count  : count_array_t := (others => (others => '0'));

        -- Input capture: AW handshakes
        signal aw_pending : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');
        signal aw_addr_r  : word32_array_t(0 to G_NUM_CORES-1) := (others => (others => '0'));

        -- Input capture: CLFLUSH requests
        signal cf_pending : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');
        signal cf_addr_r  : word32_array_t(0 to G_NUM_CORES-1) := (others => (others => '0'));

        -- Arbiter outputs (combinational)
        signal arb_valid      : std_logic;
        signal arb_src        : natural range 0 to G_NUM_CORES-1;
        signal arb_addr       : std_logic_vector(31 downto 0);
        signal arb_is_clflush : std_logic;

        -- Output FSM per target
        type out_state_t is (SOUT_IDLE, SOUT_ACTIVE);
        type out_state_array_t is array (0 to G_NUM_CORES-1) of out_state_t;
        signal out_state        : out_state_array_t := (others => SOUT_IDLE);
        signal out_addr_r       : word32_array_t(0 to G_NUM_CORES-1) := (others => (others => '0'));
        signal out_is_clflush_r : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');

        -- CLFLUSH tracking (global, one at a time)
        type cf_state_t is (CF_IDLE, CF_WAIT);
        signal cf_state  : cf_state_t := CF_IDLE;
        signal cf_source : natural range 0 to G_NUM_CORES-1 := 0;
        signal cf_count  : unsigned(1 downto 0) := (others => '0');  -- 0..3

    begin

        -------------------------------------------------------------------
        -- Arbiter: select one pending source (CLFLUSH priority over AW)
        -------------------------------------------------------------------
        arb_proc : process(all)
            variable found    : boolean;
            variable all_room : boolean;
        begin
            arb_valid      <= '0';
            arb_src        <= 0;
            arb_addr       <= (others => '0');
            arb_is_clflush <= '0';
            found := false;

            -- Priority 1: CLFLUSH pending (only when no CLFLUSH in progress)
            for i in 0 to G_NUM_CORES-1 loop
                if not found and cf_pending(i) = '1' and cf_state = CF_IDLE then
                    all_room := true;
                    for j in 0 to G_NUM_CORES-1 loop
                        if j /= i and fifo_count(j) = to_unsigned(FIFO_DEPTH, 3) then
                            all_room := false;
                        end if;
                    end loop;
                    if all_room then
                        arb_valid      <= '1';
                        arb_src        <= i;
                        arb_addr       <= cf_addr_r(i);
                        arb_is_clflush <= '1';
                        found := true;
                    end if;
                end if;
            end loop;

            -- Priority 2: AW pending
            for i in 0 to G_NUM_CORES-1 loop
                if not found and aw_pending(i) = '1' then
                    all_room := true;
                    for j in 0 to G_NUM_CORES-1 loop
                        if j /= i and fifo_count(j) = to_unsigned(FIFO_DEPTH, 3) then
                            all_room := false;
                        end if;
                    end loop;
                    if all_room then
                        arb_valid      <= '1';
                        arb_src        <= i;
                        arb_addr       <= aw_addr_r(i);
                        arb_is_clflush <= '0';
                        found := true;
                    end if;
                end if;
            end loop;
        end process arb_proc;

        -------------------------------------------------------------------
        -- Main clocked process
        -------------------------------------------------------------------
        main_proc : process(clk)
            variable v_count     : count_array_t;
            variable v_cf_done   : std_logic_vector(G_NUM_CORES-1 downto 0);
            variable v_cf_done_n : natural range 0 to G_NUM_CORES;
        begin
            if rising_edge(clk) then
                if rst_n = '0' then
                    aw_pending <= (others => '0');
                    cf_pending <= (others => '0');
                    for i in 0 to G_NUM_CORES-1 loop
                        aw_addr_r(i)       <= (others => '0');
                        cf_addr_r(i)       <= (others => '0');
                        fifo_wr_ptr(i)     <= (others => '0');
                        fifo_rd_ptr(i)     <= (others => '0');
                        fifo_count(i)      <= (others => '0');
                        out_state(i)       <= SOUT_IDLE;
                        out_addr_r(i)      <= (others => '0');
                        out_is_clflush_r(i) <= '0';
                    end loop;
                    cf_state  <= CF_IDLE;
                    cf_source <= 0;
                    cf_count  <= (others => '0');
                    core_clflush_ack <= (others => '0');
                else
                    -- Defaults
                    core_clflush_ack <= (others => '0');
                    v_count   := fifo_count;
                    v_cf_done := (others => '0');

                    -------------------------------------------------------
                    -- Input capture: AW handshakes
                    -------------------------------------------------------
                    for i in 0 to G_NUM_CORES-1 loop
                        if core_aw_valid(i) = '1' and core_aw_ready(i) = '1'
                           and aw_pending(i) = '0' then
                            aw_pending(i) <= '1';
                            aw_addr_r(i)  <= core_aw_addr(i);
                        end if;
                        -- synthesis translate_off
                        assert not (core_aw_valid(i) = '1' and core_aw_ready(i) = '1'
                                    and aw_pending(i) = '1')
                            report "SNOOP_CTRL: AW capture overflow core " &
                                   integer'image(i)
                            severity warning;
                        -- synthesis translate_on
                    end loop;

                    -------------------------------------------------------
                    -- Input capture: CLFLUSH requests
                    -------------------------------------------------------
                    for i in 0 to G_NUM_CORES-1 loop
                        if core_clflush_req(i) = '1' and cf_pending(i) = '0'
                           and cf_state = CF_IDLE then
                            cf_pending(i) <= '1';
                            cf_addr_r(i)  <= core_clflush_addr(i);
                        end if;
                    end loop;

                    -------------------------------------------------------
                    -- Arbiter: enqueue to target FIFOs
                    -------------------------------------------------------
                    if arb_valid = '1' then
                        for j in 0 to G_NUM_CORES-1 loop
                            if j /= arb_src then
                                fifo_mem_r(j)(safe_to_nat(fifo_wr_ptr(j))) <= (
                                    addr       => arb_addr,
                                    is_clflush => arb_is_clflush
                                );
                                fifo_wr_ptr(j) <= fifo_wr_ptr(j) + 1;
                                v_count(j) := v_count(j) + 1;
                            end if;
                        end loop;

                        if arb_is_clflush = '1' then
                            cf_pending(arb_src) <= '0';
                            cf_state  <= CF_WAIT;
                            cf_source <= arb_src;
                            cf_count  <= to_unsigned(G_NUM_CORES - 1, 2);
                        else
                            aw_pending(arb_src) <= '0';
                        end if;
                    end if;

                    -------------------------------------------------------
                    -- Output FSM per target
                    -------------------------------------------------------
                    for j in 0 to G_NUM_CORES-1 loop
                        case out_state(j) is
                            when SOUT_IDLE =>
                                if fifo_count(j) > 0 then
                                    -- Dequeue
                                    out_addr_r(j)       <= fifo_mem_r(j)(safe_to_nat(fifo_rd_ptr(j))).addr;
                                    out_is_clflush_r(j) <= fifo_mem_r(j)(safe_to_nat(fifo_rd_ptr(j))).is_clflush;
                                    fifo_rd_ptr(j)      <= fifo_rd_ptr(j) + 1;
                                    v_count(j) := v_count(j) - 1;
                                    out_state(j) <= SOUT_ACTIVE;
                                end if;

                            when SOUT_ACTIVE =>
                                if snoop_ack(j) = '1' then
                                    v_cf_done(j) := out_is_clflush_r(j);
                                    out_state(j) <= SOUT_IDLE;
                                end if;
                        end case;
                    end loop;

                    -- Commit FIFO counts
                    fifo_count <= v_count;

                    -------------------------------------------------------
                    -- CLFLUSH completion tracking
                    -------------------------------------------------------
                    if cf_state = CF_WAIT then
                        v_cf_done_n := 0;
                        for j in 0 to G_NUM_CORES-1 loop
                            if v_cf_done(j) = '1' then
                                v_cf_done_n := v_cf_done_n + 1;
                            end if;
                        end loop;
                        if safe_to_nat(cf_count) <= v_cf_done_n then
                            core_clflush_ack(cf_source) <= '1';
                            cf_state <= CF_IDLE;
                        else
                            cf_count <= cf_count - to_unsigned(v_cf_done_n, 2);
                        end if;
                    end if;

                end if;
            end if;
        end process main_proc;

        -------------------------------------------------------------------
        -- Snoop outputs (active when output FSM in SOUT_ACTIVE)
        -------------------------------------------------------------------
        gen_snoop_out : for j in 0 to G_NUM_CORES-1 generate
            snoop_req(j)  <= '1' when out_state(j) = SOUT_ACTIVE else '0';
            snoop_inv(j)  <= '1' when out_state(j) = SOUT_ACTIVE else '0';
            snoop_addr(j) <= out_addr_r(j);
        end generate gen_snoop_out;

        -------------------------------------------------------------------
        -- Drain complete: all FIFOs empty and all output FSMs idle
        -------------------------------------------------------------------
        drain_proc : process(all)
            variable v_empty : std_logic;
        begin
            v_empty := '1';
            for j in 0 to G_NUM_CORES-1 loop
                if fifo_count(j) > 0 then
                    v_empty := '0';
                end if;
                if out_state(j) /= SOUT_IDLE then
                    v_empty := '0';
                end if;
            end loop;
            snoop_drain_complete <= v_empty;
        end process drain_proc;

    end generate gen_multi_core;

end architecture rtl;

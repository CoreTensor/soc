-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: plic.vhd
-- Standard: VHDL-2008
-- RISC-V Platform-Level Interrupt Controller (PLIC)
--
-- Implements the RISC-V PLIC specification for external interrupt handling.
-- MMIO @ 0x0C00_0000 (16MB region per spec)
--
-- Key Features:
--   - 32 interrupt sources (configurable)
--   - 1 hart context (single CPU for now)
--   - Per-source priority (0-7)
--   - Per-context priority threshold
--   - Claim/complete mechanism
--   - MSI delivery via writes to 0x0C00_1000 + (source × 4)
--
-- Memory Map:
--   0x000000: source 0 priority
--   0x000004: source 1 priority
--   ...
--   0x00007C: source 31 priority
--   0x001000: pending bitmap (32 bits)
--   0x002000: context 0 enable mask (32 bits)
--   0x200000: context 0 threshold
--   0x200004: context 0 claim/complete

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;
use work.safe_numeric_pkg.all;

entity plic is
    generic (
        G_NUM_SOURCES : natural := 32;  -- Number of interrupt sources
        G_NUM_CONTEXTS: natural := 1    -- Number of hart contexts
    );
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;

        -- AXI4-Lite slave interface
        s_axi_in  : in  axi4lite_slave_in_t;
        s_axi_out : out axi4lite_slave_out_t;

        -- External interrupt sources (directly from devices)
        irq_sources : in  std_logic_vector(G_NUM_SOURCES-1 downto 0) := (others => '0');

        -- Interrupt output to hart (meip for RISC-V)
        hart_irq    : out std_logic_vector(G_NUM_CONTEXTS-1 downto 0)
    );
end entity plic;

architecture rtl of plic is

    ---------------------------------------------------------------------------
    -- Register Offsets (byte addresses)
    ---------------------------------------------------------------------------
    constant REG_PRIORITY_BASE : natural := 16#000000#;  -- 0x000 + (src × 4)
    constant REG_PENDING       : natural := 16#001000#;  -- Pending bitmap
    constant REG_MSI_BASE      : natural := 16#001000#;  -- MSI target (overlaps pending)
    constant REG_ENABLE_BASE   : natural := 16#002000#;  -- Per-context enables
    constant REG_CONTEXT_BASE  : natural := 16#200000#;  -- Per-context threshold/claim

    ---------------------------------------------------------------------------
    -- Internal Registers
    ---------------------------------------------------------------------------

    -- Per-source priority (3 bits each, 0 = disabled)
    type priority_array_t is array (0 to G_NUM_SOURCES-1) of std_logic_vector(2 downto 0);
    signal priorities : priority_array_t := (others => (others => '0'));

    -- Pending bitmap (one bit per source)
    signal pending : std_logic_vector(G_NUM_SOURCES-1 downto 0) := (others => '0');

    -- Claimed bitmap (one bit per source, cleared on complete)
    signal claimed : std_logic_vector(G_NUM_SOURCES-1 downto 0) := (others => '0');

    -- Per-context enable mask
    type enable_array_t is array (0 to G_NUM_CONTEXTS-1) of std_logic_vector(G_NUM_SOURCES-1 downto 0);
    signal enables : enable_array_t := (others => (others => '0'));

    -- Per-context threshold
    type threshold_array_t is array (0 to G_NUM_CONTEXTS-1) of std_logic_vector(2 downto 0);
    signal thresholds : threshold_array_t := (others => (others => '0'));

    -- Edge detection for IRQ sources
    signal irq_sources_r : std_logic_vector(G_NUM_SOURCES-1 downto 0) := (others => '0');

    -- AXI interface
    signal axi_out_r : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- FSM
    type state_t is (IDLE, READ_RESP, WRITE_RESP);
    signal state : state_t := IDLE;
    signal reg_addr : std_logic_vector(23 downto 0);  -- 16MB region

    ---------------------------------------------------------------------------
    -- Find highest priority pending interrupt for a context
    ---------------------------------------------------------------------------
    function find_highest_pending(
        pend   : std_logic_vector;
        enab   : std_logic_vector;
        clmd   : std_logic_vector;
        prios  : priority_array_t;
        thresh : std_logic_vector(2 downto 0)
    ) return natural is
        variable highest_prio : unsigned(2 downto 0) := (others => '0');
        variable highest_src  : natural := 0;
    begin
        for i in 0 to G_NUM_SOURCES-1 loop
            -- Check: pending, enabled, not claimed, priority > threshold
            if pend(i) = '1' and enab(i) = '1' and clmd(i) = '0' and
               unsigned(prios(i)) > unsigned(thresh) and
               unsigned(prios(i)) > highest_prio then
                highest_prio := unsigned(prios(i));
                highest_src := i;
            end if;
        end loop;

        if highest_prio > 0 then
            return highest_src;
        else
            return G_NUM_SOURCES;  -- No interrupt
        end if;
    end function;

begin

    -- AXI output
    s_axi_out <= axi_out_r;

    ---------------------------------------------------------------------------
    -- Interrupt Output Logic
    ---------------------------------------------------------------------------
    gen_hart_irq: for ctx in 0 to G_NUM_CONTEXTS-1 generate
        hart_irq(ctx) <= '1' when find_highest_pending(pending, enables(ctx), claimed,
                                                        priorities, thresholds(ctx)) < G_NUM_SOURCES
                         else '0';
    end generate;

    ---------------------------------------------------------------------------
    -- Main Process
    ---------------------------------------------------------------------------
    process(clk)
        variable rdata     : std_logic_vector(31 downto 0);
        variable addr      : natural;
        variable src_idx   : natural;
        variable ctx_idx   : natural;
        variable claim_src : natural;
    begin
        if rising_edge(clk) then
            -- Default handshakes
            axi_out_r.awready <= '0';
            axi_out_r.wready  <= '0';
            axi_out_r.arready <= '0';
            axi_out_r.bvalid  <= '0';
            axi_out_r.rvalid  <= '0';

            if rst = '1' then
                state <= IDLE;
                priorities <= (others => (others => '0'));
                pending <= (others => '0');
                claimed <= (others => '0');
                enables <= (others => (others => '0'));
                thresholds <= (others => (others => '0'));
                irq_sources_r <= (others => '0');
            else
                -- Capture IRQ sources (edge detect: rising edge sets pending)
                irq_sources_r <= irq_sources;
                for i in 0 to G_NUM_SOURCES-1 loop
                    if irq_sources(i) = '1' and irq_sources_r(i) = '0' then
                        pending(i) <= '1';
                    end if;
                end loop;

                -- AXI state machine
                case state is
                    when IDLE =>
                        -- Handle read
                        if s_axi_in.arvalid = '1' then
                            axi_out_r.arready <= '1';
                            reg_addr <= s_axi_in.araddr(23 downto 0);
                            state <= READ_RESP;
                        -- Handle write
                        elsif s_axi_in.awvalid = '1' and s_axi_in.wvalid = '1' then
                            axi_out_r.awready <= '1';
                            axi_out_r.wready <= '1';
                            reg_addr <= s_axi_in.awaddr(23 downto 0);

                            addr := safe_to_nat(unsigned(s_axi_in.awaddr(23 downto 0)));

                            -- Priority registers
                            if addr >= REG_PRIORITY_BASE and addr < REG_PRIORITY_BASE + G_NUM_SOURCES * 4 then
                                src_idx := (addr - REG_PRIORITY_BASE) / 4;
                                if src_idx < G_NUM_SOURCES then
                                    priorities(src_idx) <= s_axi_in.wdata(2 downto 0);
                                end if;

                            -- MSI target writes (set pending bit)
                            elsif addr >= REG_MSI_BASE and addr < REG_MSI_BASE + G_NUM_SOURCES * 4 then
                                src_idx := (addr - REG_MSI_BASE) / 4;
                                if src_idx < G_NUM_SOURCES then
                                    pending(src_idx) <= '1';
                                end if;

                            -- Enable registers
                            elsif addr >= REG_ENABLE_BASE and addr < REG_ENABLE_BASE + G_NUM_CONTEXTS * 128 then
                                ctx_idx := (addr - REG_ENABLE_BASE) / 128;
                                if ctx_idx < G_NUM_CONTEXTS then
                                    enables(ctx_idx) <= s_axi_in.wdata(G_NUM_SOURCES-1 downto 0);
                                end if;

                            -- Context threshold
                            elsif addr >= REG_CONTEXT_BASE then
                                ctx_idx := (addr - REG_CONTEXT_BASE) / 4096;
                                if ctx_idx < G_NUM_CONTEXTS then
                                    if (addr mod 4096) = 0 then
                                        -- Threshold
                                        thresholds(ctx_idx) <= s_axi_in.wdata(2 downto 0);
                                    elsif (addr mod 4096) = 4 then
                                        -- Complete: write source ID clears claim
                                        src_idx := safe_to_nat(unsigned(s_axi_in.wdata(4 downto 0)));
                                        if src_idx < G_NUM_SOURCES then
                                            claimed(src_idx) <= '0';
                                        end if;
                                    end if;
                                end if;
                            end if;

                            state <= WRITE_RESP;
                        end if;

                    when READ_RESP =>
                        axi_out_r.rvalid <= '1';
                        axi_out_r.rresp <= AXIL_RESP_OKAY;

                        addr := safe_to_nat(unsigned(reg_addr));
                        rdata := (others => '0');

                        -- Priority registers
                        if addr >= REG_PRIORITY_BASE and addr < REG_PRIORITY_BASE + G_NUM_SOURCES * 4 then
                            src_idx := (addr - REG_PRIORITY_BASE) / 4;
                            if src_idx < G_NUM_SOURCES then
                                rdata(2 downto 0) := priorities(src_idx);
                            end if;

                        -- Pending register
                        elsif addr = REG_PENDING then
                            rdata(G_NUM_SOURCES-1 downto 0) := pending;

                        -- Enable registers
                        elsif addr >= REG_ENABLE_BASE and addr < REG_ENABLE_BASE + G_NUM_CONTEXTS * 128 then
                            ctx_idx := (addr - REG_ENABLE_BASE) / 128;
                            if ctx_idx < G_NUM_CONTEXTS then
                                rdata(G_NUM_SOURCES-1 downto 0) := enables(ctx_idx);
                            end if;

                        -- Context threshold/claim
                        elsif addr >= REG_CONTEXT_BASE then
                            ctx_idx := (addr - REG_CONTEXT_BASE) / 4096;
                            if ctx_idx < G_NUM_CONTEXTS then
                                if (addr mod 4096) = 0 then
                                    -- Threshold
                                    rdata(2 downto 0) := thresholds(ctx_idx);
                                elsif (addr mod 4096) = 4 then
                                    -- Claim: return highest pending source and mark claimed
                                    claim_src := find_highest_pending(pending, enables(ctx_idx), claimed,
                                                                      priorities, thresholds(ctx_idx));
                                    if claim_src < G_NUM_SOURCES then
                                        rdata := std_logic_vector(to_unsigned(claim_src, 32));
                                        -- Mark as claimed
                                        claimed(claim_src) <= '1';
                                        pending(claim_src) <= '0';
                                    else
                                        rdata := (others => '0');  -- No interrupt
                                    end if;
                                end if;
                            end if;
                        end if;

                        axi_out_r.rdata <= rdata;

                        if s_axi_in.rready = '1' then
                            state <= IDLE;
                        end if;

                    when WRITE_RESP =>
                        axi_out_r.bvalid <= '1';
                        axi_out_r.bresp <= AXIL_RESP_OKAY;

                        if s_axi_in.bready = '1' then
                            state <= IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: irq_mmio_mux.vhd
-- Standard: VHDL-2008
-- IRQ MMIO Sub-Decoder
--
-- Takes AXI4 from crossbar S4 (128-bit, 40-bit addr), converts to AXI-Lite,
-- then sub-decodes to per-core LAPIC, IOAPIC, or HPET based on address.
--
-- Address ranges:
--   0xFEE0_0000 : LAPIC (target core from AXI ID)
--   0xFEC0_0000 : IOAPIC
--   0xFED0_0000 : HPET

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi4lite_pkg.all;
use work.soc_infra_pkg.all;

entity irq_mmio_mux is
    generic (
        G_NUM_CORES : natural range 1 to MAX_CORES := 2
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- AXI4 from crossbar S4 (128-bit, 40-bit addr)
        s_axi_in  : in  axi4_m2s_t;
        s_axi_out : out axi4_s2m_t;

        -- Per-core LAPIC AXI-Lite master ports
        lapic_out : out axi4lite_master_out_t;
        lapic_in  : in  axi4lite_slave_out_t;
        lapic_sel : out natural range 0 to G_NUM_CORES-1;

        -- IOAPIC AXI-Lite
        ioapic_out : out axi4lite_master_out_t;
        ioapic_in  : in  axi4lite_slave_out_t;

        -- HPET AXI-Lite
        hpet_out : out axi4lite_master_out_t;
        hpet_in  : in  axi4lite_slave_out_t
    );
end entity irq_mmio_mux;

architecture rtl of irq_mmio_mux is

    -- AXI4 → AXI-Lite converted signals
    signal axil_out : axi4lite_master_out_t;

    -- Target decode
    type target_t is (TGT_LAPIC, TGT_IOAPIC, TGT_HPET, TGT_NONE);
    signal active_target : target_t := TGT_NONE;
    signal active_core   : natural range 0 to G_NUM_CORES-1 := 0;

    -- FSM
    type state_t is (IDLE, SERVE_RD, SERVE_WR, WAIT_RD_RESP, WAIT_WR_RESP);
    signal state : state_t := IDLE;

    -- Output registers
    signal lapic_out_r  : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal ioapic_out_r : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal hpet_out_r   : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal axil_in_r    : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- Address decode helper
    function decode_target(addr : std_logic_vector(31 downto 0)) return target_t is
    begin
        if addr(31 downto 12) = x"FEE00" then
            return TGT_LAPIC;
        elsif addr(31 downto 12) = x"FEC00" then
            return TGT_IOAPIC;
        elsif addr(31 downto 10) = x"FED00" & "00" then
            return TGT_HPET;
        else
            return TGT_NONE;
        end if;
    end function;

    -- Selected target response
    signal tgt_rsp : axi4lite_slave_out_t;

begin

    ---------------------------------------------------------------------------
    -- AXI4 (128-bit) → AXI4-Lite (32-bit)
    ---------------------------------------------------------------------------
    u_converter : entity work.axi4_to_axilite
        port map (
            clk      => clk,
            rst_n    => rst_n,
            axi4_in  => s_axi_in,
            axi4_out => s_axi_out,
            axil_out => axil_out,
            axil_in  => axil_in_r
        );

    -- Output assignments
    lapic_out  <= lapic_out_r;
    ioapic_out <= ioapic_out_r;
    hpet_out   <= hpet_out_r;
    lapic_sel  <= active_core;

    -- Mux target response based on active target
    tgt_rsp <= lapic_in  when active_target = TGT_LAPIC else
               ioapic_in when active_target = TGT_IOAPIC else
               hpet_in   when active_target = TGT_HPET else
               AXIL_SLAVE_OUT_INIT;

    ---------------------------------------------------------------------------
    -- Sub-decode and routing FSM
    ---------------------------------------------------------------------------
    process(clk)
        variable tgt  : target_t;
        variable core : natural range 0 to G_NUM_CORES-1;
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                state <= IDLE;
                active_target <= TGT_NONE;
                active_core <= 0;
                lapic_out_r  <= AXIL_MASTER_OUT_INIT;
                ioapic_out_r <= AXIL_MASTER_OUT_INIT;
                hpet_out_r   <= AXIL_MASTER_OUT_INIT;
                axil_in_r    <= AXIL_SLAVE_OUT_INIT;
            else
                -- Default: clear converter request handshakes
                axil_in_r.arready <= '0';
                axil_in_r.awready <= '0';
                axil_in_r.wready  <= '0';

                -- Hold rvalid/bvalid until converter acknowledges (AXI-Lite protocol)
                if axil_in_r.rvalid = '1' and axil_out.rready = '1' then
                    axil_in_r.rvalid <= '0';
                end if;
                if axil_in_r.bvalid = '1' and axil_out.bready = '1' then
                    axil_in_r.bvalid <= '0';
                end if;

                case state is
                    when IDLE =>
                        lapic_out_r  <= AXIL_MASTER_OUT_INIT;
                        ioapic_out_r <= AXIL_MASTER_OUT_INIT;
                        hpet_out_r   <= AXIL_MASTER_OUT_INIT;

                        -- Read request
                        if axil_out.arvalid = '1' then
                            axil_in_r.arready <= '1';
                            tgt := decode_target(axil_out.araddr);
                            active_target <= tgt;
                            core := get_core_from_id(s_axi_in.arid, G_NUM_CORES);
                            active_core <= core;

                            -- Forward read to target
                            case tgt is
                                when TGT_LAPIC =>
                                    lapic_out_r.araddr  <= axil_out.araddr;
                                    lapic_out_r.arprot  <= axil_out.arprot;
                                    lapic_out_r.arvalid <= '1';
                                when TGT_IOAPIC =>
                                    ioapic_out_r.araddr  <= axil_out.araddr;
                                    ioapic_out_r.arprot  <= axil_out.arprot;
                                    ioapic_out_r.arvalid <= '1';
                                when TGT_HPET =>
                                    hpet_out_r.araddr  <= axil_out.araddr;
                                    hpet_out_r.arprot  <= axil_out.arprot;
                                    hpet_out_r.arvalid <= '1';
                                when TGT_NONE =>
                                    -- Decode error: return immediately
                                    axil_in_r.rdata  <= (others => '1');
                                    axil_in_r.rresp  <= AXIL_RESP_DECERR;
                                    axil_in_r.rvalid <= '1';
                            end case;

                            if tgt /= TGT_NONE then
                                state <= SERVE_RD;
                            end if;

                        -- Write request
                        elsif axil_out.awvalid = '1' and axil_out.wvalid = '1' then
                            axil_in_r.awready <= '1';
                            axil_in_r.wready  <= '1';
                            tgt := decode_target(axil_out.awaddr);
                            active_target <= tgt;
                            core := get_core_from_id(s_axi_in.awid, G_NUM_CORES);
                            active_core <= core;

                            case tgt is
                                when TGT_LAPIC =>
                                    lapic_out_r.awaddr  <= axil_out.awaddr;
                                    lapic_out_r.awprot  <= axil_out.awprot;
                                    lapic_out_r.awvalid <= '1';
                                    lapic_out_r.wdata   <= axil_out.wdata;
                                    lapic_out_r.wstrb   <= axil_out.wstrb;
                                    lapic_out_r.wvalid  <= '1';
                                when TGT_IOAPIC =>
                                    ioapic_out_r.awaddr  <= axil_out.awaddr;
                                    ioapic_out_r.awprot  <= axil_out.awprot;
                                    ioapic_out_r.awvalid <= '1';
                                    ioapic_out_r.wdata   <= axil_out.wdata;
                                    ioapic_out_r.wstrb   <= axil_out.wstrb;
                                    ioapic_out_r.wvalid  <= '1';
                                when TGT_HPET =>
                                    hpet_out_r.awaddr  <= axil_out.awaddr;
                                    hpet_out_r.awprot  <= axil_out.awprot;
                                    hpet_out_r.awvalid <= '1';
                                    hpet_out_r.wdata   <= axil_out.wdata;
                                    hpet_out_r.wstrb   <= axil_out.wstrb;
                                    hpet_out_r.wvalid  <= '1';
                                when TGT_NONE =>
                                    axil_in_r.bresp  <= AXIL_RESP_DECERR;
                                    axil_in_r.bvalid <= '1';
                            end case;

                            if tgt /= TGT_NONE then
                                state <= SERVE_WR;
                            end if;
                        end if;

                    -- Wait for target to accept read address
                    when SERVE_RD =>
                        if tgt_rsp.arready = '1' then
                            lapic_out_r.arvalid  <= '0';
                            ioapic_out_r.arvalid <= '0';
                            hpet_out_r.arvalid   <= '0';
                            -- Set rready on the active target
                            case active_target is
                                when TGT_LAPIC  => lapic_out_r.rready  <= '1';
                                when TGT_IOAPIC => ioapic_out_r.rready <= '1';
                                when TGT_HPET   => hpet_out_r.rready   <= '1';
                                when others => null;
                            end case;
                            state <= WAIT_RD_RESP;
                        end if;

                    -- Wait for target to accept write address + data
                    when SERVE_WR =>
                        case active_target is
                            when TGT_LAPIC =>
                                if tgt_rsp.awready = '1' then lapic_out_r.awvalid <= '0'; end if;
                                if tgt_rsp.wready  = '1' then lapic_out_r.wvalid  <= '0'; end if;
                                if lapic_out_r.awvalid = '0' and lapic_out_r.wvalid = '0' then
                                    lapic_out_r.bready <= '1';
                                    state <= WAIT_WR_RESP;
                                end if;
                            when TGT_IOAPIC =>
                                if tgt_rsp.awready = '1' then ioapic_out_r.awvalid <= '0'; end if;
                                if tgt_rsp.wready  = '1' then ioapic_out_r.wvalid  <= '0'; end if;
                                if ioapic_out_r.awvalid = '0' and ioapic_out_r.wvalid = '0' then
                                    ioapic_out_r.bready <= '1';
                                    state <= WAIT_WR_RESP;
                                end if;
                            when TGT_HPET =>
                                if tgt_rsp.awready = '1' then hpet_out_r.awvalid <= '0'; end if;
                                if tgt_rsp.wready  = '1' then hpet_out_r.wvalid  <= '0'; end if;
                                if hpet_out_r.awvalid = '0' and hpet_out_r.wvalid = '0' then
                                    hpet_out_r.bready <= '1';
                                    state <= WAIT_WR_RESP;
                                end if;
                            when others =>
                                state <= IDLE;
                        end case;

                    -- Wait for read data from target
                    when WAIT_RD_RESP =>
                        if tgt_rsp.rvalid = '1' then
                            lapic_out_r.rready  <= '0';
                            ioapic_out_r.rready <= '0';
                            hpet_out_r.rready   <= '0';
                            axil_in_r.rdata  <= tgt_rsp.rdata;
                            axil_in_r.rresp  <= tgt_rsp.rresp;
                            axil_in_r.rvalid <= '1';
                            state <= IDLE;
                        end if;

                    -- Wait for write response from target
                    when WAIT_WR_RESP =>
                        if tgt_rsp.bvalid = '1' then
                            lapic_out_r.bready  <= '0';
                            ioapic_out_r.bready <= '0';
                            hpet_out_r.bready   <= '0';
                            axil_in_r.bresp  <= tgt_rsp.bresp;
                            axil_in_r.bvalid <= '1';
                            state <= IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;

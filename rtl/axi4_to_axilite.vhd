-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: axi4_to_axilite.vhd
-- Standard: VHDL-2008
-- AXI4 (128-bit burst) to AXI4-Lite (32-bit single) Protocol Converter
--
-- Converts AXI4-Full (64-bit address, 128-bit data, burst capable)
-- to AXI4-Lite (32-bit address/data, single-beat) for MMIO peripherals.
--
-- Read path: each 128-bit AXI4 beat is split into 4 sequential 32-bit
-- AXI-Lite reads, assembled into 128 bits, and returned as one AXI4 beat.
-- Multi-beat INCR bursts are supported (arlen >= 0).
--
-- Write path: single-beat only (steers one 32-bit word from 128-bit data
-- based on address byte-lane selection).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi4lite_pkg.all;

entity axi4_to_axilite is
    port (
        clk     : in  std_logic;
        rst_n   : in  std_logic;

        -- AXI4 slave interface (from crossbar)
        axi4_in  : in  axi4_m2s_t;
        axi4_out : out axi4_s2m_t;

        -- AXI4-Lite master interface (to peripheral)
        axil_out : out axi4lite_master_out_t;
        axil_in  : in  axi4lite_slave_out_t
    );
end entity axi4_to_axilite;

architecture rtl of axi4_to_axilite is

    -- FSM states
    type state_t is (IDLE,
                     RD_BEAT_AXIL, RD_BEAT_RESP, RD_BEAT_DONE,
                     WR_AXIL, WR_AXIL_RESP, WR_DONE);
    signal state : state_t := IDLE;

    -- Write channel acceptance tracking
    signal aw_sent : std_logic := '0';
    signal w_sent  : std_logic := '0';

    -- Captured fields (write path)
    signal captured_addr  : std_logic_vector(31 downto 0);
    signal captured_id    : std_logic_vector(3 downto 0);
    signal captured_wdata : std_logic_vector(31 downto 0);
    signal captured_wstrb : std_logic_vector(3 downto 0);
    signal captured_bresp : std_logic_vector(1 downto 0);

    -- Read burst tracking
    signal beat_addr   : unsigned(31 downto 0) := (others => '0');
    signal burst_len   : unsigned(7 downto 0)  := (others => '0');
    signal burst_cnt   : unsigned(7 downto 0)  := (others => '0');
    signal word_cnt    : unsigned(1 downto 0)  := (others => '0');
    signal beat_data   : std_logic_vector(127 downto 0) := (others => '0');
    signal beat_rresp  : std_logic_vector(1 downto 0)   := (others => '0');

    -- Output registers
    signal axi4_out_r : axi4_s2m_t := AXI4_S2M_INIT;
    signal axil_out_r : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;

    -- Extract 32-bit word from 128-bit data based on address
    function extract_word(data : std_logic_vector(127 downto 0);
                          addr : std_logic_vector(3 downto 0)) return std_logic_vector is
    begin
        case addr(3 downto 2) is
            when "00"   => return data(31 downto 0);
            when "01"   => return data(63 downto 32);
            when "10"   => return data(95 downto 64);
            when "11"   => return data(127 downto 96);
            when others => return data(31 downto 0);
        end case;
    end function;

    -- Extract 4-bit strobe from 16-bit strobe based on address
    function extract_strb(strb : std_logic_vector(15 downto 0);
                          addr : std_logic_vector(3 downto 0)) return std_logic_vector is
    begin
        case addr(3 downto 2) is
            when "00"   => return strb(3 downto 0);
            when "01"   => return strb(7 downto 4);
            when "10"   => return strb(11 downto 8);
            when "11"   => return strb(15 downto 12);
            when others => return strb(3 downto 0);
        end case;
    end function;

begin

    -- Output assignments
    axi4_out <= axi4_out_r;
    axil_out <= axil_out_r;

    ---------------------------------------------------------------------------
    -- Main State Machine
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                state <= IDLE;
                axi4_out_r <= AXI4_S2M_INIT;
                axil_out_r <= AXIL_MASTER_OUT_INIT;
                captured_addr  <= (others => '0');
                captured_id    <= (others => '0');
                captured_wdata <= (others => '0');
                captured_wstrb <= (others => '0');
                captured_bresp <= (others => '0');
                beat_addr   <= (others => '0');
                burst_len   <= (others => '0');
                burst_cnt   <= (others => '0');
                word_cnt    <= (others => '0');
                beat_data   <= (others => '0');
                beat_rresp  <= (others => '0');
                aw_sent <= '0';
                w_sent  <= '0';
            else
                -- Default: clear one-shot handshakes
                axi4_out_r.arready <= '0';
                axi4_out_r.awready <= '0';
                axi4_out_r.wready  <= '0';

                case state is
                    when IDLE =>
                        -- Clear all AXI-Lite outputs
                        axil_out_r <= AXIL_MASTER_OUT_INIT;
                        -- Clear AXI4 response valids
                        axi4_out_r.rvalid <= '0';
                        axi4_out_r.bvalid <= '0';

                        -- Prioritize reads over writes
                        if axi4_in.arvalid = '1' then
                            -- Accept read address and burst params
                            axi4_out_r.arready <= '1';
                            captured_id <= axi4_in.arid;
                            beat_addr   <= unsigned(axi4_in.araddr(31 downto 0));
                            burst_len   <= unsigned(axi4_in.arlen);
                            burst_cnt   <= (others => '0');
                            word_cnt    <= (others => '0');
                            beat_data   <= (others => '0');
                            beat_rresp  <= "00";
                            state <= RD_BEAT_AXIL;

                        elsif axi4_in.awvalid = '1' and axi4_in.wvalid = '1' then
                            -- Accept both write address + write data together.
                            -- awaddr is 16B-aligned; recover byte offset from
                            -- wstrb to reconstruct the true AXI-Lite address.
                            axi4_out_r.awready <= '1';
                            axi4_out_r.wready  <= '1';
                            captured_id    <= axi4_in.awid;
                            if axi4_in.wstrb(15 downto 12) /= "0000" then
                                captured_addr  <= axi4_in.awaddr(31 downto 4) & x"C";
                                captured_wdata <= axi4_in.wdata(127 downto 96);
                                captured_wstrb <= axi4_in.wstrb(15 downto 12);
                            elsif axi4_in.wstrb(11 downto 8) /= "0000" then
                                captured_addr  <= axi4_in.awaddr(31 downto 4) & x"8";
                                captured_wdata <= axi4_in.wdata(95 downto 64);
                                captured_wstrb <= axi4_in.wstrb(11 downto 8);
                            elsif axi4_in.wstrb(7 downto 4) /= "0000" then
                                captured_addr  <= axi4_in.awaddr(31 downto 4) & x"4";
                                captured_wdata <= axi4_in.wdata(63 downto 32);
                                captured_wstrb <= axi4_in.wstrb(7 downto 4);
                            else
                                captured_addr  <= axi4_in.awaddr(31 downto 4) & x"0";
                                captured_wdata <= axi4_in.wdata(31 downto 0);
                                captured_wstrb <= axi4_in.wstrb(3 downto 0);
                            end if;
                            aw_sent <= '0';
                            w_sent  <= '0';
                            state <= WR_AXIL;
                        end if;

                    -----------------------------------------------------------
                    -- Read Path: 4 AXI-Lite reads per 128-bit AXI4 beat
                    -----------------------------------------------------------
                    when RD_BEAT_AXIL =>
                        -- Issue AXI-Lite read for current 32-bit word
                        -- Address = beat base (16B-aligned) + word_cnt * 4
                        axil_out_r.araddr  <= std_logic_vector(beat_addr(31 downto 4))
                                              & std_logic_vector(word_cnt) & "00";
                        axil_out_r.arprot  <= "000";
                        axil_out_r.arvalid <= '1';

                        if axil_in.arready = '1' then
                            axil_out_r.arvalid <= '0';
                            state <= RD_BEAT_RESP;
                        end if;

                    when RD_BEAT_RESP =>
                        -- Wait for AXI-Lite read data
                        axil_out_r.arvalid <= '0';
                        axil_out_r.rready  <= '1';

                        if axil_in.rvalid = '1' then
                            axil_out_r.rready <= '0';
                            -- Accumulate 32-bit word into 128-bit beat
                            case word_cnt is
                                when "00"   => beat_data(31 downto 0)   <= axil_in.rdata;
                                when "01"   => beat_data(63 downto 32)  <= axil_in.rdata;
                                when "10"   => beat_data(95 downto 64)  <= axil_in.rdata;
                                when others => beat_data(127 downto 96) <= axil_in.rdata;
                            end case;
                            -- Track worst response
                            if axil_in.rresp /= "00" then
                                beat_rresp <= axil_in.rresp;
                            end if;

                            if word_cnt = "11" then
                                -- All 4 words received, present beat
                                word_cnt <= (others => '0');
                                state <= RD_BEAT_DONE;
                            else
                                word_cnt <= word_cnt + 1;
                                state <= RD_BEAT_AXIL;
                            end if;
                        end if;

                    when RD_BEAT_DONE =>
                        -- Present assembled 128-bit beat to AXI4 master
                        axi4_out_r.rid    <= captured_id;
                        axi4_out_r.rdata  <= beat_data;
                        axi4_out_r.rresp  <= beat_rresp;
                        axi4_out_r.rvalid <= '1';
                        if burst_cnt = burst_len then
                            axi4_out_r.rlast <= '1';
                        else
                            axi4_out_r.rlast <= '0';
                        end if;

                        -- Gate with pre-edge rvalid to prevent zero-width pulse:
                        -- rvalid must be visible for at least 1 cycle before
                        -- we act on the handshake.
                        if axi4_out_r.rvalid = '1' and axi4_in.rready = '1' then
                            if burst_cnt = burst_len then
                                -- Last beat accepted, done
                                state <= IDLE;
                            else
                                -- More beats: advance to next 16-byte block
                                axi4_out_r.rvalid <= '0';
                                burst_cnt  <= burst_cnt + 1;
                                beat_addr  <= beat_addr + 16;
                                beat_data  <= (others => '0');
                                beat_rresp <= "00";
                                state <= RD_BEAT_AXIL;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Write Path (single-beat, unchanged)
                    -----------------------------------------------------------
                    when WR_AXIL =>
                        -- Issue write to AXI-Lite slave (only if not yet accepted)
                        axil_out_r.awaddr  <= captured_addr;
                        axil_out_r.awprot  <= "000";
                        axil_out_r.wdata   <= captured_wdata;
                        axil_out_r.wstrb   <= captured_wstrb;

                        if aw_sent = '0' then
                            axil_out_r.awvalid <= '1';
                        end if;
                        if w_sent = '0' then
                            axil_out_r.wvalid  <= '1';
                        end if;

                        -- Track independent acceptance
                        if axil_in.awready = '1' then
                            axil_out_r.awvalid <= '0';
                            aw_sent <= '1';
                        end if;
                        if axil_in.wready = '1' then
                            axil_out_r.wvalid <= '0';
                            w_sent <= '1';
                        end if;

                        -- Both accepted? Wait for response
                        if (axil_in.awready = '1' or aw_sent = '1') and
                           (axil_in.wready  = '1' or w_sent  = '1') then
                            axil_out_r.awvalid <= '0';
                            axil_out_r.wvalid  <= '0';
                            state <= WR_AXIL_RESP;
                        end if;

                    when WR_AXIL_RESP =>
                        -- Wait for AXI-Lite write response
                        axil_out_r.awvalid <= '0';
                        axil_out_r.wvalid  <= '0';
                        axil_out_r.bready  <= '1';

                        if axil_in.bvalid = '1' then
                            axil_out_r.bready <= '0';
                            captured_bresp <= axil_in.bresp;
                            state <= WR_DONE;
                        end if;

                    when WR_DONE =>
                        -- Present write response to AXI4 master, hold until accepted
                        axi4_out_r.bid    <= captured_id;
                        axi4_out_r.bresp  <= captured_bresp;
                        axi4_out_r.bvalid <= '1';

                        if axi4_out_r.bvalid = '1' and axi4_in.bready = '1' then
                            state <= IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

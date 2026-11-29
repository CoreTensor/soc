-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor AXI4-Lite 1:2 Address Demux
-- VHDL-2008
--
-- Routes AXI4-Lite transactions to one of two downstream slaves
-- based on a single address bit.
--   addr[G_ADDR_BIT] = 1 -> port A (e.g., PLIC at 0x0Cxx_xxxx)
--   addr[G_ADDR_BIT] = 0 -> port B (e.g., CLINT at 0x02xx_xxxx)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;

entity axil_addr_demux is
    generic (
        G_ADDR_BIT : natural := 27
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- Upstream slave port (from master / bridge)
        s_in  : in  axi4lite_master_out_t;
        s_out : out axi4lite_slave_out_t;

        -- Downstream A: addr[bit]=1 (PLIC)
        a_out : out axi4lite_master_out_t;
        a_in  : in  axi4lite_slave_out_t;

        -- Downstream B: addr[bit]=0 (CLINT)
        b_out : out axi4lite_master_out_t;
        b_in  : in  axi4lite_slave_out_t
    );
end entity axil_addr_demux;

architecture rtl of axil_addr_demux is

    type state_t is (
        IDLE,
        RD_FWD,
        RD_RESP,
        WR_WAIT_W,
        WR_FWD,
        WR_RESP
    );

    signal state  : state_t := IDLE;
    signal target : std_logic := '0';  -- '0' = B (CLINT), '1' = A (PLIC)

    -- Captured request fields
    signal cap_araddr : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_arprot : std_logic_vector(2 downto 0)  := (others => '0');
    signal cap_awaddr : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_awprot : std_logic_vector(2 downto 0)  := (others => '0');
    signal cap_wdata  : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_wstrb  : std_logic_vector(3 downto 0)  := (others => '0');

    -- Guard: ensure awvalid/wvalid are visible for at least 1 cycle
    -- before checking tgt_awready/tgt_wready in WR_FWD
    signal wr_fwd_started : std_logic := '0';

    -- Response from selected target
    signal tgt_arready : std_logic;
    signal tgt_rdata   : std_logic_vector(31 downto 0);
    signal tgt_rresp   : std_logic_vector(1 downto 0);
    signal tgt_rvalid  : std_logic;
    signal tgt_awready : std_logic;
    signal tgt_wready  : std_logic;
    signal tgt_bresp   : std_logic_vector(1 downto 0);
    signal tgt_bvalid  : std_logic;

begin

    -- Mux target responses based on selected port
    tgt_arready <= a_in.arready when target = '1' else b_in.arready;
    tgt_rdata   <= a_in.rdata   when target = '1' else b_in.rdata;
    tgt_rresp   <= a_in.rresp   when target = '1' else b_in.rresp;
    tgt_rvalid  <= a_in.rvalid  when target = '1' else b_in.rvalid;
    tgt_awready <= a_in.awready when target = '1' else b_in.awready;
    tgt_wready  <= a_in.wready  when target = '1' else b_in.wready;
    tgt_bresp   <= a_in.bresp   when target = '1' else b_in.bresp;
    tgt_bvalid  <= a_in.bvalid  when target = '1' else b_in.bvalid;

    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                state   <= IDLE;
                target  <= '0';
                s_out   <= AXIL_SLAVE_OUT_INIT;
                a_out   <= AXIL_MASTER_OUT_INIT;
                b_out   <= AXIL_MASTER_OUT_INIT;
                cap_araddr <= (others => '0');
                cap_arprot <= (others => '0');
                cap_awaddr <= (others => '0');
                cap_awprot <= (others => '0');
                cap_wdata  <= (others => '0');
                cap_wstrb  <= (others => '0');
                wr_fwd_started <= '0';
            else
                -- Clear one-shot handshakes each cycle
                s_out.arready <= '0';
                s_out.awready <= '0';
                s_out.wready  <= '0';
                s_out.rvalid  <= '0';
                s_out.bvalid  <= '0';

                case state is

                    when IDLE =>
                        a_out <= AXIL_MASTER_OUT_INIT;
                        b_out <= AXIL_MASTER_OUT_INIT;

                        -- Priority: read over write
                        if s_in.arvalid = '1' then
                            -- Accept AR, capture, determine target
                            s_out.arready <= '1';
                            cap_araddr <= s_in.araddr;
                            cap_arprot <= s_in.arprot;
                            target     <= s_in.araddr(G_ADDR_BIT);

                            -- Forward AR to selected target
                            if s_in.araddr(G_ADDR_BIT) = '1' then
                                a_out.araddr  <= s_in.araddr;
                                a_out.arprot  <= s_in.arprot;
                                a_out.arvalid <= '1';
                            else
                                b_out.araddr  <= s_in.araddr;
                                b_out.arprot  <= s_in.arprot;
                                b_out.arvalid <= '1';
                            end if;
                            state <= RD_FWD;

                        elsif s_in.awvalid = '1' then
                            -- Accept AW, capture, determine target
                            s_out.awready <= '1';
                            cap_awaddr <= s_in.awaddr;
                            cap_awprot <= s_in.awprot;
                            target     <= s_in.awaddr(G_ADDR_BIT);

                            -- Check if W is also available
                            if s_in.wvalid = '1' then
                                s_out.wready <= '1';
                                cap_wdata <= s_in.wdata;
                                cap_wstrb <= s_in.wstrb;
                                state <= WR_FWD;
                            else
                                state <= WR_WAIT_W;
                            end if;
                        end if;

                    -------------------------------------------------------
                    -- Read path
                    -------------------------------------------------------
                    when RD_FWD =>
                        -- Hold AR valid to target until accepted
                        if target = '1' then
                            a_out.araddr  <= cap_araddr;
                            a_out.arprot  <= cap_arprot;
                            a_out.arvalid <= '1';
                        else
                            b_out.araddr  <= cap_araddr;
                            b_out.arprot  <= cap_arprot;
                            b_out.arvalid <= '1';
                        end if;

                        if tgt_arready = '1' then
                            -- AR accepted, wait for read response
                            a_out.arvalid <= '0';
                            b_out.arvalid <= '0';
                            if target = '1' then
                                a_out.rready <= '1';
                            else
                                b_out.rready <= '1';
                            end if;
                            state <= RD_RESP;
                        end if;

                    when RD_RESP =>
                        -- Hold rready to target
                        if target = '1' then
                            a_out.rready <= '1';
                        else
                            b_out.rready <= '1';
                        end if;

                        if tgt_rvalid = '1' then
                            -- Forward read response to upstream
                            s_out.rdata  <= tgt_rdata;
                            s_out.rresp  <= tgt_rresp;
                            s_out.rvalid <= '1';
                            a_out.rready <= '0';
                            b_out.rready <= '0';
                            state <= IDLE;
                        end if;

                    -------------------------------------------------------
                    -- Write path
                    -------------------------------------------------------
                    when WR_WAIT_W =>
                        -- AW accepted, waiting for W from upstream
                        if s_in.wvalid = '1' then
                            s_out.wready <= '1';
                            cap_wdata <= s_in.wdata;
                            cap_wstrb <= s_in.wstrb;
                            state <= WR_FWD;
                        end if;

                    when WR_FWD =>
                        -- Present AW+W to target simultaneously
                        if target = '1' then
                            a_out.awaddr  <= cap_awaddr;
                            a_out.awprot  <= cap_awprot;
                            a_out.awvalid <= '1';
                            a_out.wdata   <= cap_wdata;
                            a_out.wstrb   <= cap_wstrb;
                            a_out.wvalid  <= '1';
                            a_out.bready  <= '1';
                        else
                            b_out.awaddr  <= cap_awaddr;
                            b_out.awprot  <= cap_awprot;
                            b_out.awvalid <= '1';
                            b_out.wdata   <= cap_wdata;
                            b_out.wstrb   <= cap_wstrb;
                            b_out.wvalid  <= '1';
                            b_out.bready  <= '1';
                        end if;

                        -- Guard: awvalid/wvalid must be visible for at
                        -- least 1 cycle before checking ready (prevents
                        -- zero-width pulse when target pre-asserts ready)
                        if wr_fwd_started = '1' and tgt_awready = '1' and tgt_wready = '1' then
                            a_out.awvalid <= '0';
                            a_out.wvalid  <= '0';
                            b_out.awvalid <= '0';
                            b_out.wvalid  <= '0';
                            wr_fwd_started <= '0';
                            state <= WR_RESP;
                        else
                            wr_fwd_started <= '1';
                        end if;

                    when WR_RESP =>
                        -- Hold bready to target
                        if target = '1' then
                            a_out.bready <= '1';
                        else
                            b_out.bready <= '1';
                        end if;

                        if tgt_bvalid = '1' then
                            -- Forward write response to upstream
                            s_out.bresp  <= tgt_bresp;
                            s_out.bvalid <= '1';
                            a_out.bready <= '0';
                            b_out.bready <= '0';
                            state <= IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

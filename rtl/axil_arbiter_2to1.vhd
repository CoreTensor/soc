-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: axil_arbiter_2to1.vhd
-- Standard: VHDL-2008
-- 2-to-1 AXI4-Lite arbiter. Port A has priority over port B.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.axi4lite_pkg.all;

entity axil_arbiter_2to1 is
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;
        -- Port A (higher priority)
        a_in  : in  axi4lite_master_out_t;
        a_out : out axi4lite_slave_out_t;
        -- Port B (lower priority)
        b_in  : in  axi4lite_master_out_t;
        b_out : out axi4lite_slave_out_t;
        -- Downstream slave
        m_out : out axi4lite_master_out_t;
        m_in  : in  axi4lite_slave_out_t
    );
end entity;

architecture rtl of axil_arbiter_2to1 is

    type state_t is (
        IDLE,
        SERVE_A_RD,
        SERVE_A_WR,
        SERVE_A_WR_DATA,
        SERVE_B_RD,
        SERVE_B_WR,
        SERVE_B_WR_DATA,
        WAIT_RD_RESP,
        WAIT_WR_RESP
    );

    signal state     : state_t := IDLE;
    signal arb_src   : std_logic := '0';  -- '0' = A, '1' = B

    -- Captured address/data for forwarding to slave
    signal cap_araddr : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_arprot : std_logic_vector(2 downto 0)  := (others => '0');
    signal cap_awaddr : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_awprot : std_logic_vector(2 downto 0)  := (others => '0');
    signal cap_wdata  : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_wstrb  : std_logic_vector(3 downto 0)  := (others => '0');

begin

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state     <= IDLE;
                arb_src   <= '0';
                a_out     <= AXIL_SLAVE_OUT_INIT;
                b_out     <= AXIL_SLAVE_OUT_INIT;
                m_out     <= AXIL_MASTER_OUT_INIT;
                cap_araddr <= (others => '0');
                cap_arprot <= (others => '0');
                cap_awaddr <= (others => '0');
                cap_awprot <= (others => '0');
                cap_wdata  <= (others => '0');
                cap_wstrb  <= (others => '0');
            else
                -- Clear one-shot handshakes each cycle
                a_out.arready <= '0';
                a_out.awready <= '0';
                a_out.wready  <= '0';
                a_out.rvalid  <= '0';
                a_out.bvalid  <= '0';
                b_out.arready <= '0';
                b_out.awready <= '0';
                b_out.wready  <= '0';
                b_out.rvalid  <= '0';
                b_out.bvalid  <= '0';

                case state is

                    when IDLE =>
                        -- Clear downstream outputs
                        m_out <= AXIL_MASTER_OUT_INIT;

                        -- Priority: A read > A write > B read > B write
                        if a_in.arvalid = '1' then
                            -- Accept AR from A, capture, forward to slave
                            a_out.arready <= '1';
                            cap_araddr    <= a_in.araddr;
                            cap_arprot    <= a_in.arprot;
                            m_out.araddr  <= a_in.araddr;
                            m_out.arprot  <= a_in.arprot;
                            m_out.arvalid <= '1';
                            arb_src       <= '0';
                            state         <= SERVE_A_RD;

                        elsif a_in.awvalid = '1' then
                            -- Accept AW from A, capture
                            a_out.awready <= '1';
                            cap_awaddr    <= a_in.awaddr;
                            cap_awprot    <= a_in.awprot;
                            arb_src       <= '0';
                            state         <= SERVE_A_WR;

                        elsif b_in.arvalid = '1' then
                            -- Accept AR from B, capture, forward to slave
                            b_out.arready <= '1';
                            cap_araddr    <= b_in.araddr;
                            cap_arprot    <= b_in.arprot;
                            m_out.araddr  <= b_in.araddr;
                            m_out.arprot  <= b_in.arprot;
                            m_out.arvalid <= '1';
                            arb_src       <= '1';
                            state         <= SERVE_B_RD;

                        elsif b_in.awvalid = '1' and b_in.wvalid = '1' then
                            -- Accept AW+W from B together (CF8/CFC pattern)
                            b_out.awready <= '1';
                            b_out.wready  <= '1';
                            cap_awaddr    <= b_in.awaddr;
                            cap_awprot    <= b_in.awprot;
                            cap_wdata     <= b_in.wdata;
                            cap_wstrb     <= b_in.wstrb;
                            arb_src       <= '1';
                            state         <= SERVE_B_WR_DATA;

                        elsif b_in.awvalid = '1' then
                            -- Accept AW from B, wait for W
                            b_out.awready <= '1';
                            cap_awaddr    <= b_in.awaddr;
                            cap_awprot    <= b_in.awprot;
                            arb_src       <= '1';
                            state         <= SERVE_B_WR;
                        end if;

                    -----------------------------------------------------------
                    -- Read path
                    -----------------------------------------------------------
                    when SERVE_A_RD =>
                        -- Hold AR valid to slave until accepted
                        m_out.araddr  <= cap_araddr;
                        m_out.arprot  <= cap_arprot;
                        m_out.arvalid <= '1';
                        if m_in.arready = '1' then
                            m_out.arvalid <= '0';
                            m_out.rready  <= '1';
                            state         <= WAIT_RD_RESP;
                        end if;

                    when SERVE_B_RD =>
                        -- Hold AR valid to slave until accepted
                        m_out.araddr  <= cap_araddr;
                        m_out.arprot  <= cap_arprot;
                        m_out.arvalid <= '1';
                        if m_in.arready = '1' then
                            m_out.arvalid <= '0';
                            m_out.rready  <= '1';
                            state         <= WAIT_RD_RESP;
                        end if;

                    when WAIT_RD_RESP =>
                        m_out.rready <= '1';
                        if m_in.rvalid = '1' then
                            -- Forward read response to the requesting port
                            if arb_src = '0' then
                                a_out.rdata  <= m_in.rdata;
                                a_out.rresp  <= m_in.rresp;
                                a_out.rvalid <= '1';
                            else
                                b_out.rdata  <= m_in.rdata;
                                b_out.rresp  <= m_in.rresp;
                                b_out.rvalid <= '1';
                            end if;
                            m_out.rready <= '0';
                            state        <= IDLE;
                        end if;

                    -----------------------------------------------------------
                    -- Write path (A)
                    -----------------------------------------------------------
                    when SERVE_A_WR =>
                        -- Wait for W data from port A
                        if a_in.wvalid = '1' then
                            a_out.wready <= '1';
                            cap_wdata    <= a_in.wdata;
                            cap_wstrb    <= a_in.wstrb;
                            state        <= SERVE_A_WR_DATA;
                        end if;

                    when SERVE_A_WR_DATA =>
                        -- Present AW+W to slave simultaneously
                        m_out.awaddr  <= cap_awaddr;
                        m_out.awprot  <= cap_awprot;
                        m_out.awvalid <= '1';
                        m_out.wdata   <= cap_wdata;
                        m_out.wstrb   <= cap_wstrb;
                        m_out.wvalid  <= '1';
                        m_out.bready  <= '1';
                        if m_in.awready = '1' and m_in.wready = '1' then
                            m_out.awvalid <= '0';
                            m_out.wvalid  <= '0';
                            state         <= WAIT_WR_RESP;
                        end if;

                    -----------------------------------------------------------
                    -- Write path (B)
                    -----------------------------------------------------------
                    when SERVE_B_WR =>
                        -- Wait for W data from port B
                        if b_in.wvalid = '1' then
                            b_out.wready <= '1';
                            cap_wdata    <= b_in.wdata;
                            cap_wstrb    <= b_in.wstrb;
                            state        <= SERVE_B_WR_DATA;
                        end if;

                    when SERVE_B_WR_DATA =>
                        -- Present AW+W to slave simultaneously
                        m_out.awaddr  <= cap_awaddr;
                        m_out.awprot  <= cap_awprot;
                        m_out.awvalid <= '1';
                        m_out.wdata   <= cap_wdata;
                        m_out.wstrb   <= cap_wstrb;
                        m_out.wvalid  <= '1';
                        m_out.bready  <= '1';
                        if m_in.awready = '1' and m_in.wready = '1' then
                            m_out.awvalid <= '0';
                            m_out.wvalid  <= '0';
                            state         <= WAIT_WR_RESP;
                        end if;

                    -----------------------------------------------------------
                    -- Write response
                    -----------------------------------------------------------
                    when WAIT_WR_RESP =>
                        m_out.bready <= '1';
                        if m_in.bvalid = '1' then
                            -- Forward write response to the requesting port
                            if arb_src = '0' then
                                a_out.bresp  <= m_in.bresp;
                                a_out.bvalid <= '1';
                            else
                                b_out.bresp  <= m_in.bresp;
                                b_out.bvalid <= '1';
                            end if;
                            m_out.bready <= '0';
                            state        <= IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor CLINT (Core Local Interruptor)
-- VHDL-2008
--
-- SiFive-standard CLINT at AXI4-Lite slave interface.
-- Provides MSIP (software interrupt), MTIME (timer), MTIMECMP (timer compare).
--
-- Register layout (offsets from base 0x0200_0000):
--   0x0000 + 4*i : MSIP[i]       (RW) Bit 0: software interrupt pending (sticky)
--   0x4000 + 8*i : MTIMECMP[i]   (RW) 64-bit timer compare (two 32-bit halves)
--   0xBFF8       : MTIME          (RW) 64-bit free-running counter (two 32-bit halves)
--
-- MSIP is a sticky latch: write 1 to set, write 0 to clear.
-- MTIP is asserted when mtime >= mtimecmp (combinational).
-- MTIME increments every clock cycle.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;
use work.safe_numeric_pkg.all;

entity clint is
    generic (
        G_NUM_CORES : natural range 1 to 4 := 2
    );
    port (
        clk    : in  std_logic;
        rst_n  : in  std_logic;

        -- AXI4-Lite slave interface
        s_axi_in  : in  axi4lite_slave_in_t;
        s_axi_out : out axi4lite_slave_out_t;

        -- Timer interrupt pending (mtime >= mtimecmp)
        mtip_out : out std_logic_vector(G_NUM_CORES-1 downto 0);

        -- Software interrupt pending (MSIP sticky latch)
        msip_out : out std_logic_vector(G_NUM_CORES-1 downto 0)
    );
end entity clint;

architecture rtl of clint is

    -- MTIME: 64-bit free-running counter
    signal mtime_reg : unsigned(63 downto 0) := (others => '0');

    -- MTIMECMP: per-core 64-bit compare registers (init all-1s = no interrupt)
    type mtimecmp_array_t is array (0 to G_NUM_CORES-1) of unsigned(63 downto 0);
    signal mtimecmp_reg : mtimecmp_array_t := (others => (others => '1'));

    -- MSIP: per-core software interrupt pending (sticky latch)
    signal msip_reg : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');

    -- AXI FSM
    type rd_state_t is (RD_IDLE, RD_DATA);
    type wr_state_t is (WR_IDLE, WR_DATA, WR_RESP);
    signal rd_state : rd_state_t := RD_IDLE;
    signal wr_state : wr_state_t := WR_IDLE;

    signal rd_addr : std_logic_vector(15 downto 0) := (others => '0');
    signal wr_addr : std_logic_vector(15 downto 0) := (others => '0');

    -- Captured write data (for simultaneous AW+W acceptance)
    signal wr_wdata     : std_logic_vector(31 downto 0) := (others => '0');
    signal wr_w_captured : std_logic := '0';

    -- Combinational read data
    signal rd_data_word : std_logic_vector(31 downto 0);

begin

    ---------------------------------------------------------------------------
    -- MTIP: combinational mtime >= mtimecmp
    ---------------------------------------------------------------------------
    gen_mtip : for i in 0 to G_NUM_CORES-1 generate
        mtip_out(i) <= '1' when mtime_reg >= mtimecmp_reg(i) else '0';
    end generate;

    ---------------------------------------------------------------------------
    -- MSIP: direct output from sticky latch
    ---------------------------------------------------------------------------
    gen_msip : for i in 0 to G_NUM_CORES-1 generate
        msip_out(i) <= msip_reg(i);
    end generate;

    ---------------------------------------------------------------------------
    -- Register Read Mux (combinational)
    ---------------------------------------------------------------------------
    process(rd_addr, mtime_reg, mtimecmp_reg, msip_reg)
        variable offset   : natural;
        variable core_idx : natural;
        variable cmp_off  : natural;
    begin
        offset := safe_to_nat(unsigned(rd_addr(15 downto 2))) * 4;
        rd_data_word <= (others => '0');

        -- MSIP region: 0x0000 + 4*i
        if offset < 16#4000# then
            core_idx := offset / 4;
            if core_idx < G_NUM_CORES then
                rd_data_word(0) <= msip_reg(core_idx);
            end if;

        -- MTIMECMP region: 0x4000 + 8*i
        elsif offset >= 16#4000# and offset < 16#BFF8# then
            cmp_off := offset - 16#4000#;
            core_idx := cmp_off / 8;
            if core_idx < G_NUM_CORES then
                if (cmp_off mod 8) = 0 then
                    rd_data_word <= std_logic_vector(mtimecmp_reg(core_idx)(31 downto 0));
                else
                    rd_data_word <= std_logic_vector(mtimecmp_reg(core_idx)(63 downto 32));
                end if;
            end if;

        -- MTIME: 0xBFF8 (low), 0xBFFC (high)
        elsif offset = 16#BFF8# then
            rd_data_word <= std_logic_vector(mtime_reg(31 downto 0));
        elsif offset = 16#BFFC# then
            rd_data_word <= std_logic_vector(mtime_reg(63 downto 32));
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- AXI Read Channel FSM
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                rd_state <= RD_IDLE;
                s_axi_out.arready <= '0';
                s_axi_out.rvalid  <= '0';
                s_axi_out.rdata   <= (others => '0');
                s_axi_out.rresp   <= AXIL_RESP_OKAY;
            else
                case rd_state is
                    when RD_IDLE =>
                        s_axi_out.arready <= '1';
                        s_axi_out.rvalid  <= '0';
                        if s_axi_in.arvalid = '1' and s_axi_out.arready = '1' then
                            rd_addr <= s_axi_in.araddr(15 downto 0);
                            s_axi_out.arready <= '0';
                            rd_state <= RD_DATA;
                        end if;

                    when RD_DATA =>
                        s_axi_out.rdata  <= rd_data_word;
                        s_axi_out.rresp  <= AXIL_RESP_OKAY;
                        s_axi_out.rvalid <= '1';
                        -- Gate: rvalid must be registered high before
                        -- completing handshake (prevents zero-width pulse
                        -- when master pre-asserts rready)
                        if s_axi_out.rvalid = '1' and s_axi_in.rready = '1' then
                            s_axi_out.rvalid <= '0';
                            rd_state <= RD_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- AXI Write Channel FSM + MTIME auto-increment
    ---------------------------------------------------------------------------
    process(clk)
        variable offset   : natural;
        variable core_idx : natural;
        variable cmp_off  : natural;
        variable wdata32  : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                wr_state <= WR_IDLE;
                s_axi_out.awready <= '0';
                s_axi_out.wready  <= '0';
                s_axi_out.bvalid  <= '0';
                s_axi_out.bresp   <= AXIL_RESP_OKAY;
                wr_wdata      <= (others => '0');
                wr_w_captured <= '0';
                mtime_reg    <= (others => '0');
                msip_reg     <= (others => '0');
                for i in 0 to G_NUM_CORES-1 loop
                    mtimecmp_reg(i) <= (others => '1');
                end loop;
            else
                -- MTIME auto-increment (write overrides via last-assignment-wins)
                mtime_reg <= mtime_reg + 1;

                case wr_state is
                    when WR_IDLE =>
                        -- Accept AW+W simultaneously (required by axil_addr_demux)
                        s_axi_out.awready <= '1';
                        s_axi_out.wready  <= '1';
                        s_axi_out.bvalid  <= '0';
                        wr_w_captured <= '0';
                        if s_axi_in.awvalid = '1' and s_axi_out.awready = '1' then
                            wr_addr <= s_axi_in.awaddr(15 downto 0);
                            s_axi_out.awready <= '0';
                            if s_axi_in.wvalid = '1' then
                                -- Both AW+W available: capture W data
                                wr_wdata     <= s_axi_in.wdata;
                                wr_w_captured <= '1';
                                s_axi_out.wready <= '0';
                            end if;
                            wr_state <= WR_DATA;
                        end if;

                    when WR_DATA =>
                        if wr_w_captured = '0' then
                            -- Sequential case: AW accepted, waiting for W
                            s_axi_out.wready <= '1';
                            if s_axi_in.wvalid = '1' then
                                wr_wdata     <= s_axi_in.wdata;
                                wr_w_captured <= '1';
                                s_axi_out.wready <= '0';
                            end if;
                        else
                            -- W data captured, process write
                            s_axi_out.wready <= '0';
                            offset  := safe_to_nat(unsigned(wr_addr(15 downto 2))) * 4;
                            wdata32 := wr_wdata;

                            -- MSIP region: 0x0000 + 4*i
                            if offset < 16#4000# then
                                core_idx := offset / 4;
                                if core_idx < G_NUM_CORES then
                                    msip_reg(core_idx) <= wdata32(0);
                                end if;

                            -- MTIMECMP region: 0x4000 + 8*i
                            elsif offset >= 16#4000# and offset < 16#BFF8# then
                                cmp_off := offset - 16#4000#;
                                core_idx := cmp_off / 8;
                                if core_idx < G_NUM_CORES then
                                    if (cmp_off mod 8) = 0 then
                                        mtimecmp_reg(core_idx)(31 downto 0) <= unsigned(wdata32);
                                    else
                                        mtimecmp_reg(core_idx)(63 downto 32) <= unsigned(wdata32);
                                    end if;
                                end if;

                            -- MTIME: 0xBFF8 (low), 0xBFFC (high)
                            elsif offset = 16#BFF8# then
                                mtime_reg(31 downto 0) <= unsigned(wdata32);
                            elsif offset = 16#BFFC# then
                                mtime_reg(63 downto 32) <= unsigned(wdata32);
                            end if;

                            wr_state <= WR_RESP;
                        end if;

                    when WR_RESP =>
                        s_axi_out.bresp  <= AXIL_RESP_OKAY;
                        s_axi_out.bvalid <= '1';
                        -- Gate: bvalid must be registered high before
                        -- completing handshake (prevents zero-width pulse
                        -- when master pre-asserts bready)
                        if s_axi_out.bvalid = '1' and s_axi_in.bready = '1' then
                            s_axi_out.bvalid <= '0';
                            wr_state <= WR_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;

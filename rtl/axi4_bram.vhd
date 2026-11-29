-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor AXI4-Full BRAM Slave
-- VHDL-2008
--
-- Single-port BRAM with AXI4-Full interface (128-bit data, 64-bit address).
-- Supports single-beat read/write with byte enables.
-- Default 64KB, configurable via generic.
--
-- Protocol:
--   Read:  AR->R handshake (1 cycle response)
--   Write: AW+W->B handshake (1 cycle response, AW/W can arrive in any order)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.safe_numeric_pkg.all;

entity axi4_bram is
    generic (
        -- Memory size in bytes (must be power of 2, minimum 16)
        G_SIZE_BYTES : positive := 65536;  -- 64KB default
        -- Base address in memory map
        G_BASE_ADDR  : std_logic_vector(63 downto 0) := (others => '0')
    );
    port (
        clk     : in  std_logic;
        rst     : in  std_logic;

        -- AXI4 slave interface (128-bit data, 64-bit address)
        axi_in  : in  axi4_m2s_t;
        axi_out : out axi4_s2m_t
    );
end entity axi4_bram;

architecture rtl of axi4_bram is

    ---------------------------------------------------------------------------
    -- Constants
    ---------------------------------------------------------------------------
    -- Number of 128-bit (16-byte) words
    constant C_NUM_WORDS : positive := G_SIZE_BYTES / 16;
    -- Address width for word-addressed memory array (drop bits 3:0)
    constant C_ADDR_BITS : positive := 12;  -- 4K words = 64KB at 16B/word

    -- State machine encoding
    constant S_IDLE       : std_logic_vector(2 downto 0) := "000";
    constant S_READ_RESP  : std_logic_vector(2 downto 0) := "001";
    constant S_WRITE_RESP : std_logic_vector(2 downto 0) := "010";
    constant S_WRITE_WAIT_AW : std_logic_vector(2 downto 0) := "011";
    constant S_WRITE_WAIT_W  : std_logic_vector(2 downto 0) := "100";

    ---------------------------------------------------------------------------
    -- Memory Array (128-bit words)
    ---------------------------------------------------------------------------
    type mem_array_t is array (0 to C_NUM_WORDS-1) of std_logic_vector(127 downto 0);

    impure function init_mem return mem_array_t is
        variable mem : mem_array_t := (others => (others => '0'));
    begin
        return mem;
    end function;

    signal mem : mem_array_t := init_mem;

    ---------------------------------------------------------------------------
    -- Internal Signals
    ---------------------------------------------------------------------------
    signal state : std_logic_vector(2 downto 0) := S_IDLE;

    -- Latched addresses/data for write transactions
    signal aw_addr_r  : std_logic_vector(63 downto 0) := (others => '0');
    signal w_data_r   : std_logic_vector(127 downto 0) := (others => '0');
    signal w_strb_r   : std_logic_vector(15 downto 0) := (others => '0');

    -- Latched transaction IDs (echo back on response)
    signal aw_id_r    : std_logic_vector(AXI4_ID_WIDTH-1 downto 0) := (others => '0');
    signal ar_id_r    : std_logic_vector(AXI4_ID_WIDTH-1 downto 0) := (others => '0');

    -- Output registers
    signal awready_r  : std_logic := '0';
    signal wready_r   : std_logic := '0';
    signal bvalid_r   : std_logic := '0';
    signal bresp_r    : std_logic_vector(1 downto 0) := AXI_RESP_OKAY;
    signal bid_r      : std_logic_vector(AXI4_ID_WIDTH-1 downto 0) := (others => '0');
    signal arready_r  : std_logic := '0';
    signal rvalid_r   : std_logic := '0';
    signal rdata_r    : std_logic_vector(127 downto 0) := (others => '0');
    signal rresp_r    : std_logic_vector(1 downto 0) := AXI_RESP_OKAY;
    signal rid_r      : std_logic_vector(AXI4_ID_WIDTH-1 downto 0) := (others => '0');

    -- Address calculations (word index = addr[C_ADDR_BITS+3 : 4])
    signal ar_word_addr : unsigned(C_ADDR_BITS-1 downto 0);
    signal aw_word_addr : unsigned(C_ADDR_BITS-1 downto 0);

    ---------------------------------------------------------------------------
    -- Byte-enable write helper (128-bit word, 16-bit strobe)
    ---------------------------------------------------------------------------
    procedure apply_strobe(
        variable word : inout std_logic_vector(127 downto 0);
        signal   data : in    std_logic_vector(127 downto 0);
        signal   strb : in    std_logic_vector(15 downto 0)
    ) is
    begin
        for i in 0 to 15 loop
            if strb(i) = '1' then
                word(i*8+7 downto i*8) := data(i*8+7 downto i*8);
            end if;
        end loop;
    end procedure;

begin

    ---------------------------------------------------------------------------
    -- Address Extraction (16-byte aligned, drop bits 3:0)
    ---------------------------------------------------------------------------
    ar_word_addr <= unsigned(axi_in.araddr(C_ADDR_BITS+3 downto 4));
    aw_word_addr <= unsigned(aw_addr_r(C_ADDR_BITS+3 downto 4));

    ---------------------------------------------------------------------------
    -- Main State Machine
    ---------------------------------------------------------------------------
    process(clk)
        variable byte_data : std_logic_vector(127 downto 0);
        variable wr_addr_v : unsigned(C_ADDR_BITS-1 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state <= S_IDLE;
                awready_r <= '0';
                wready_r <= '0';
                bvalid_r <= '0';
                arready_r <= '0';
                rvalid_r <= '0';
                rdata_r <= (others => '0');
                bresp_r <= AXI_RESP_OKAY;
                rresp_r <= AXI_RESP_OKAY;
                bid_r <= (others => '0');
                rid_r <= (others => '0');
                aw_id_r <= (others => '0');
                ar_id_r <= (others => '0');

            else
                -- Default: deassert ready/valid signals
                awready_r <= '0';
                wready_r <= '0';
                arready_r <= '0';

                -- Clear response valids when master acknowledges
                if bvalid_r = '1' and axi_in.bready = '1' then
                    bvalid_r <= '0';
                end if;

                if rvalid_r = '1' and axi_in.rready = '1' then
                    rvalid_r <= '0';
                end if;

                case state is
                    when S_IDLE =>
                        -- Priority: read over write (simpler pipeline)
                        if axi_in.arvalid = '1' then
                            arready_r <= '1';
                            ar_id_r <= axi_in.arid;
                            rdata_r <= mem(safe_to_nat(ar_word_addr));
                            rresp_r <= AXI_RESP_OKAY;
                            rid_r <= axi_in.arid;
                            state <= S_READ_RESP;

                        elsif axi_in.awvalid = '1' and axi_in.wvalid = '1' then
                            awready_r <= '1';
                            wready_r <= '1';
                            aw_id_r <= axi_in.awid;
                            bid_r <= axi_in.awid;
                            -- Perform write with byte enables
                            wr_addr_v := unsigned(axi_in.awaddr(C_ADDR_BITS+3 downto 4));
                            byte_data := mem(safe_to_nat(wr_addr_v));
                            for i in 0 to 15 loop
                                if axi_in.wstrb(i) = '1' then
                                    byte_data(i*8+7 downto i*8) := axi_in.wdata(i*8+7 downto i*8);
                                end if;
                            end loop;
                            mem(safe_to_nat(wr_addr_v)) <= byte_data;
                            bresp_r <= AXI_RESP_OKAY;
                            state <= S_WRITE_RESP;

                        elsif axi_in.awvalid = '1' then
                            awready_r <= '1';
                            aw_addr_r <= axi_in.awaddr;
                            aw_id_r <= axi_in.awid;
                            state <= S_WRITE_WAIT_W;

                        elsif axi_in.wvalid = '1' then
                            wready_r <= '1';
                            w_data_r <= axi_in.wdata;
                            w_strb_r <= axi_in.wstrb;
                            state <= S_WRITE_WAIT_AW;
                        end if;

                    when S_READ_RESP =>
                        rvalid_r <= '1';
                        if rvalid_r = '1' and axi_in.rready = '1' then
                            state <= S_IDLE;
                        end if;

                    when S_WRITE_RESP =>
                        bvalid_r <= '1';
                        if bvalid_r = '1' and axi_in.bready = '1' then
                            state <= S_IDLE;
                        end if;

                    when S_WRITE_WAIT_W =>
                        if axi_in.wvalid = '1' then
                            wready_r <= '1';
                            bid_r <= aw_id_r;
                            byte_data := mem(safe_to_nat(aw_word_addr));
                            for i in 0 to 15 loop
                                if axi_in.wstrb(i) = '1' then
                                    byte_data(i*8+7 downto i*8) := axi_in.wdata(i*8+7 downto i*8);
                                end if;
                            end loop;
                            mem(safe_to_nat(aw_word_addr)) <= byte_data;
                            bresp_r <= AXI_RESP_OKAY;
                            state <= S_WRITE_RESP;
                        end if;

                    when S_WRITE_WAIT_AW =>
                        if axi_in.awvalid = '1' then
                            awready_r <= '1';
                            aw_id_r <= axi_in.awid;
                            bid_r <= axi_in.awid;
                            wr_addr_v := unsigned(axi_in.awaddr(C_ADDR_BITS+3 downto 4));
                            byte_data := mem(safe_to_nat(wr_addr_v));
                            for i in 0 to 15 loop
                                if w_strb_r(i) = '1' then
                                    byte_data(i*8+7 downto i*8) := w_data_r(i*8+7 downto i*8);
                                end if;
                            end loop;
                            mem(safe_to_nat(wr_addr_v)) <= byte_data;
                            bresp_r <= AXI_RESP_OKAY;
                            state <= S_WRITE_RESP;
                        end if;

                    when others =>
                        state <= S_IDLE;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Output Assignments
    ---------------------------------------------------------------------------
    axi_out.awready <= awready_r;
    axi_out.wready  <= wready_r;
    axi_out.bid     <= bid_r;
    axi_out.bresp   <= bresp_r;
    axi_out.bvalid  <= bvalid_r;
    axi_out.arready <= arready_r;
    axi_out.rid     <= rid_r;
    axi_out.rdata   <= rdata_r;
    axi_out.rresp   <= rresp_r;
    axi_out.rvalid  <= rvalid_r;
    axi_out.rlast   <= '1';

    ---------------------------------------------------------------------------
    -- PSL Assertions (AXI4 Protocol Compliance)
    ---------------------------------------------------------------------------

    -- psl default clock is rising_edge(clk);

    -- psl assert always (rvalid_r = '1') -> (state = S_READ_RESP or prev(state = S_READ_RESP));
    -- psl assert always (bvalid_r = '1') -> (state = S_WRITE_RESP or prev(state = S_WRITE_RESP));
    -- psl assert always (rvalid_r = '1') -> (rid_r = ar_id_r);
    -- psl assert always (bvalid_r = '1') -> (bid_r = aw_id_r);
    -- psl assert always (rvalid_r = '1' and axi_in.rready = '0') -> next(rvalid_r = '1');
    -- psl assert always (bvalid_r = '1' and axi_in.bready = '0') -> next(bvalid_r = '1');
    -- psl assert always (rvalid_r = '1' and axi_in.rready = '0') -> next(rdata_r = prev(rdata_r));

    -- synthesis translate_off
    assert not (arready_r = '1' and awready_r = '1')
        report "AXI4 BRAM: simultaneous arready and awready"
        severity warning;

    assert bresp_r = AXI_RESP_OKAY
        report "AXI4 BRAM: unexpected bresp value"
        severity warning;

    assert rresp_r = AXI_RESP_OKAY
        report "AXI4 BRAM: unexpected rresp value"
        severity warning;

    assert axi_out.rlast = '1'
        report "AXI4 BRAM: rlast must be '1' for single-beat"
        severity warning;

    assert not (axi_in.wvalid = '1' and axi_in.wlast = '0')
        report "AXI4 BRAM: wlast must be '1' (bursts not supported)"
        severity error;

    assert not (axi_in.arvalid = '1' and axi_in.arlen /= AXI_LEN_1)
        report "AXI4 BRAM: arlen must be 0 (bursts not supported)"
        severity error;

    assert not (axi_in.awvalid = '1' and axi_in.awlen /= AXI_LEN_1)
        report "AXI4 BRAM: awlen must be 0 (bursts not supported)"
        severity error;
    -- synthesis translate_on

end architecture rtl;

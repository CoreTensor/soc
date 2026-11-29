-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor Boot ROM
-- VHDL-2008
--
-- 64KB BRAM-based ROM for i686 boot code.
-- Memory mapped at 0xFFFF_0000 - 0xFFFF_FFFF.
-- AXI4 slave interface (128-bit data, 40-bit address).
-- Read-only: writes return SLVERR.
--
-- ROM content can be initialized via generic or file.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

use work.axi4_pkg.all;
use work.safe_numeric_pkg.all;

entity boot_rom is
    generic (
        G_SIZE_BYTES : natural := 65536;  -- 64KB
        G_HEX_FILE   : string := ""       -- Optional hex file for initialization
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- AXI4 slave interface
        axi_in  : in  axi4_m2s_t;
        axi_out : out axi4_s2m_t
    );
end entity boot_rom;

architecture rtl of boot_rom is

    -- ROM is 128 bits wide (16 bytes per word)
    constant ROM_WORDS : natural := G_SIZE_BYTES / 16;
    constant ADDR_BITS : natural := 12;  -- log2(4096) = 12 for 64KB / 16 = 4096 words

    type rom_t is array (0 to ROM_WORDS-1) of std_logic_vector(127 downto 0);

    -- Initialize ROM content from hex file or with default pattern
    impure function init_rom return rom_t is
        variable rom : rom_t := (others => (others => '0'));
        variable addr : natural;
        file hex_file : text;
        variable line_buf : line;
        variable hex_data : std_logic_vector(127 downto 0);
        variable good : boolean;
        variable word_idx : natural := 0;
    begin
        -- Default: fill with x86 NOPs (0x90)
        for i in 0 to ROM_WORDS-1 loop
            rom(i) := x"90909090909090909090909090909090";
        end loop;

        -- Default reset vector at 0xFFF0 within ROM (offset 0xFFF0 / 16 = 0xFFF)
        -- Put a JMP to itself (EB FE = short jump -2)
        addr := 16#FFF#;  -- 0xFFF0 / 16
        rom(addr) := x"9090909090909090909090909090FEEB";  -- FEEB at bytes 14-15

        -- Load from hex file if specified
        if G_HEX_FILE /= "" then
            file_open(hex_file, G_HEX_FILE, read_mode);
            while not endfile(hex_file) and word_idx < ROM_WORDS loop
                readline(hex_file, line_buf);
                -- Skip empty lines and comments
                if line_buf'length > 0 and line_buf(line_buf'left) /= '#' then
                    hread(line_buf, hex_data, good);
                    if good then
                        rom(word_idx) := hex_data;
                        word_idx := word_idx + 1;
                    end if;
                end if;
            end loop;
            file_close(hex_file);
        end if;

        return rom;
    end function;

    signal rom : rom_t := init_rom;

    -- AXI state machine
    type rd_state_t is (RD_ST_IDLE, RD_ST_READ, RD_ST_DATA, RD_ST_WAIT);
    type wr_state_t is (WR_ST_IDLE, WR_ST_DATA, WR_ST_RESP);
    signal rd_state : rd_state_t := RD_ST_IDLE;
    signal wr_state : wr_state_t := WR_ST_IDLE;

    -- Latched transaction info
    signal rd_addr : unsigned(ADDR_BITS-1 downto 0) := (others => '0');
    signal rd_id   : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_len  : unsigned(7 downto 0) := (others => '0');
    signal rd_beat : unsigned(7 downto 0) := (others => '0');
    signal rd_data_buf : std_logic_vector(127 downto 0) := (others => '0');
    signal wr_id   : std_logic_vector(3 downto 0) := (others => '0');

begin

    ---------------------------------------------------------------------------
    -- AXI Read Channel FSM
    ---------------------------------------------------------------------------
    process(clk)
        variable rom_addr : natural;
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                rd_state <= RD_ST_IDLE;
                axi_out.arready <= '0';
                axi_out.rvalid <= '0';
                axi_out.rdata <= (others => '0');
                axi_out.rresp <= AXI_RESP_OKAY;
                axi_out.rlast <= '1';
                axi_out.rid <= (others => '0');
            else
                case rd_state is
                    when RD_ST_IDLE =>
                        axi_out.arready <= '1';
                        axi_out.rvalid <= '0';
                        if axi_in.arvalid = '1' and axi_out.arready = '1' then
                            -- Extract address within ROM (mask to 64KB)
                            rd_addr <= unsigned(axi_in.araddr(ADDR_BITS+3 downto 4));
                            rd_id <= axi_in.arid;
                            rd_len <= unsigned(axi_in.arlen);
                            rd_beat <= (others => '0');
                            axi_out.arready <= '0';
                            rd_state <= RD_ST_READ;
                        end if;

                    when RD_ST_READ =>
                        -- Read from ROM
                        rom_addr := safe_to_nat(rd_addr);
                        if rom_addr < ROM_WORDS then
                            rd_data_buf <= rom(rom_addr);
                        else
                            rd_data_buf <= (others => '0');
                        end if;
                        rd_state <= RD_ST_DATA;

                    when RD_ST_DATA =>
                        -- Assert data and rvalid
                        axi_out.rdata <= rd_data_buf;
                        axi_out.rid <= rd_id;
                        axi_out.rresp <= AXI_RESP_OKAY;
                        if rd_beat = rd_len then
                            axi_out.rlast <= '1';
                        else
                            axi_out.rlast <= '0';
                        end if;
                        axi_out.rvalid <= '1';
                        rd_state <= RD_ST_WAIT;

                    when RD_ST_WAIT =>
                        -- Hold rvalid until rready handshake completes
                        if axi_in.rready = '1' then
                            axi_out.rvalid <= '0';
                            if rd_beat = rd_len then
                                -- Burst complete
                                rd_state <= RD_ST_IDLE;
                            else
                                -- More beats: increment address
                                rd_addr <= rd_addr + 1;
                                rd_beat <= rd_beat + 1;
                                rd_state <= RD_ST_READ;
                            end if;
                        end if;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- AXI Write Channel FSM (ROM is read-only, return SLVERR)
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                wr_state <= WR_ST_IDLE;
                axi_out.awready <= '0';
                axi_out.wready <= '0';
                axi_out.bvalid <= '0';
                axi_out.bresp <= AXI_RESP_OKAY;
                axi_out.bid <= (others => '0');
            else
                case wr_state is
                    when WR_ST_IDLE =>
                        axi_out.awready <= '1';
                        axi_out.wready <= '0';
                        axi_out.bvalid <= '0';
                        if axi_in.awvalid = '1' and axi_out.awready = '1' then
                            wr_id <= axi_in.awid;
                            axi_out.awready <= '0';
                            axi_out.wready <= '1';
                            wr_state <= WR_ST_DATA;
                        end if;

                    when WR_ST_DATA =>
                        if axi_in.wvalid = '1' and axi_out.wready = '1' then
                            axi_out.wready <= '0';
                            wr_state <= WR_ST_RESP;
                        end if;

                    when WR_ST_RESP =>
                        axi_out.bid <= wr_id;
                        axi_out.bresp <= AXI_RESP_SLVERR;  -- ROM is read-only
                        axi_out.bvalid <= '1';
                        if axi_out.bvalid = '1' and axi_in.bready = '1' then
                            axi_out.bvalid <= '0';
                            wr_state <= WR_ST_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;

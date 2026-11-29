-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: pci_cf8cfc.vhd
-- Standard: VHDL-2008
-- PCI Configuration Mechanism 1 (I/O ports CF8/CFC)
--
-- Port 0xCF8: CONFIG_ADDRESS (32-bit)
-- Ports 0xCFC-0xCFF: CONFIG_DATA (byte-addressable within 32-bit dword)
-- Translates to AXI-Lite ECAM access. Multi-cycle (pio_ready stalls CPU).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.io_port_pkg.all;
use work.axi4lite_pkg.all;

entity pci_cf8cfc is
    generic (
        G_ECAM_BASE : std_logic_vector(31 downto 0) := x"90000000"
    );
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;

        -- I/O port bus
        pio_in  : in  pio_slave_in_t;
        pio_out : out pio_slave_out_t;

        -- AXI4-Lite master (to ECAM config space)
        m_axi_out : out axi4lite_master_out_t;
        m_axi_in  : in  axi4lite_slave_out_t
    );
end entity pci_cf8cfc;

architecture rtl of pci_cf8cfc is

    -- CONFIG_ADDRESS register (port 0xCF8)
    signal config_addr : std_logic_vector(31 downto 0) := (others => '0');

    -- State machine for multi-cycle ECAM access
    type state_t is (IDLE, ECAM_RD_ADDR, ECAM_RD_WAIT, ECAM_WR_ADDR, ECAM_WR_WAIT, DONE);
    signal state : state_t := IDLE;

    signal axi_out_r : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal rdata_r   : std_logic_vector(31 downto 0) := (others => '0');
    signal ready_r   : std_logic := '0';

    -- Build ECAM address from CONFIG_ADDRESS
    -- CF8 format: [31]=enable, [23:16]=bus, [15:11]=dev, [10:8]=func, [7:2]=reg, [1:0]=0
    -- ECAM format: base + (bus << 20) + (dev << 15) + (func << 12) + reg
    function ecam_addr(cfg_addr : std_logic_vector(31 downto 0);
                       base     : std_logic_vector(31 downto 0))
        return std_logic_vector is
        variable addr : unsigned(31 downto 0);
    begin
        addr := unsigned(base);
        addr := addr + (unsigned(cfg_addr(23 downto 16)) & x"00000");  -- bus << 20
        addr(19 downto 15) := addr(19 downto 15) + unsigned(cfg_addr(15 downto 11));  -- dev << 15
        addr(14 downto 12) := addr(14 downto 12) + unsigned(cfg_addr(10 downto 8));   -- func << 12
        addr(11 downto 2)  := addr(11 downto 2) + unsigned(cfg_addr(7 downto 2));     -- reg (dword aligned)
        addr(1 downto 0) := "00";
        return std_logic_vector(addr);
    end function;

begin

    m_axi_out <= axi_out_r;
    pio_out.rdata <= rdata_r;
    pio_out.ready <= ready_r;

    process(clk)
    begin
        if rising_edge(clk) then
            ready_r <= '0';

            if rst = '1' then
                state      <= IDLE;
                config_addr<= (others => '0');
                axi_out_r  <= AXIL_MASTER_OUT_INIT;
                rdata_r    <= (others => '0');
            else
                case state is
                    when IDLE =>
                        if pio_in.rd = '1' or pio_in.wr = '1' then
                            if pio_addr_match(pio_in.addr, PIO_PCI_CF8) then
                                -- CF8: CONFIG_ADDRESS
                                if pio_in.wr = '1' then
                                    config_addr <= pio_in.wdata;
                                end if;
                                rdata_r <= config_addr;
                                ready_r <= '1';

                            elsif pio_addr_match(pio_in.addr, PIO_PCI_CFC_BASE, PIO_PCI_CFC_LAST) then
                                -- CFC-CFF: CONFIG_DATA
                                if config_addr(31) = '0' then
                                    -- Enable bit not set → return 0xFF
                                    rdata_r <= x"FFFFFFFF";
                                    ready_r <= '1';
                                elsif pio_in.rd = '1' then
                                    -- Issue ECAM read
                                    axi_out_r.araddr  <= ecam_addr(config_addr, G_ECAM_BASE);
                                    axi_out_r.arvalid <= '1';
                                    state <= ECAM_RD_ADDR;
                                elsif pio_in.wr = '1' then
                                    -- Issue ECAM write
                                    axi_out_r.awaddr  <= ecam_addr(config_addr, G_ECAM_BASE);
                                    axi_out_r.awvalid <= '1';
                                    axi_out_r.wdata   <= pio_in.wdata;
                                    axi_out_r.wstrb   <= "1111";
                                    axi_out_r.wvalid  <= '1';
                                    state <= ECAM_WR_ADDR;
                                end if;
                            end if;
                        end if;

                    when ECAM_RD_ADDR =>
                        if m_axi_in.arready = '1' then
                            axi_out_r.arvalid <= '0';
                            state <= ECAM_RD_WAIT;
                        end if;

                    when ECAM_RD_WAIT =>
                        axi_out_r.rready <= '1';
                        if m_axi_in.rvalid = '1' then
                            rdata_r <= m_axi_in.rdata;
                            -- rready stays '1' this cycle; DONE clears it
                            state <= DONE;
                        end if;

                    when ECAM_WR_ADDR =>
                        if m_axi_in.awready = '1' then
                            axi_out_r.awvalid <= '0';
                        end if;
                        if m_axi_in.wready = '1' then
                            axi_out_r.wvalid <= '0';
                        end if;
                        if axi_out_r.awvalid = '0' and axi_out_r.wvalid = '0' then
                            state <= ECAM_WR_WAIT;
                        end if;

                    when ECAM_WR_WAIT =>
                        axi_out_r.bready <= '1';
                        if m_axi_in.bvalid = '1' then
                            -- bready stays '1' this cycle; DONE clears it
                            state <= DONE;
                        end if;

                    when DONE =>
                        axi_out_r.rready <= '0';
                        axi_out_r.bready <= '0';
                        ready_r <= '1';
                        state <= IDLE;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;

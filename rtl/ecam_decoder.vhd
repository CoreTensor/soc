-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- ecam_decoder.vhd
-- Standard: VHDL-2008
-- PCIe ECAM (Enhanced Configuration Access Mechanism) decoder
-- Routes config space accesses to appropriate device config modules
--
-- Standard ECAM Address Encoding (within 256MB region):
--   [27:20] = Bus number (8 bits, 256 buses)
--   [19:15] = Device number (5 bits, 32 devices per bus)
--   [14:12] = Function number (3 bits, 8 functions per device)
--   [11:0]  = Register offset (4KB config space per function)
--
-- Device Topology (G_NUM_DEVICES devices on Bus 1, sequential device numbers):
--   Bus 0 = Root Complex (not enumerable, returns 0xFFFFFFFF)
--   Bus 1, Device i, Function 0 = cfg_out(i) / cfg_in(i)
--   All other combinations = 0xFFFFFFFF (no device)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.ecam_pkg.all;
use work.safe_numeric_pkg.all;

entity ecam_decoder is
    generic (
        ECAM_BASE     : std_logic_vector(31 downto 0) := x"90000000";
        G_NUM_DEVICES : positive := 4
    );
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;

        -- CPU/master side (single DWORD access)
        cpu_valid : in  std_logic;
        cpu_write : in  std_logic;
        cpu_addr  : in  std_logic_vector(31 downto 0);
        cpu_wdata : in  std_logic_vector(31 downto 0);
        cpu_wstrb : in  std_logic_vector(3 downto 0);
        cpu_rdata : out std_logic_vector(31 downto 0);
        cpu_ready : out std_logic;

        -- Per-device config bus (index = PCI device number on Bus 1)
        cfg_out : out ecam_cfg_out_array_t(0 to G_NUM_DEVICES - 1);
        cfg_in  : in  ecam_cfg_in_array_t(0 to G_NUM_DEVICES - 1)
    );
end entity;

architecture rtl of ecam_decoder is

    -- Decoded ECAM fields
    signal bus_num    : std_logic_vector(7 downto 0);
    signal dev_num    : std_logic_vector(4 downto 0);
    signal func_num   : std_logic_vector(2 downto 0);
    signal reg_offset : std_logic_vector(11 downto 0);

    -- Address in ECAM range
    signal addr_in_ecam : boolean;

    -- Device selection: 0 = no device, 1..N = device index + 1
    signal selected_dev : natural range 0 to G_NUM_DEVICES;

    -- Response registers
    signal ready_r : std_logic := '0';
    signal rdata_r : std_logic_vector(31 downto 0) := (others => '0');

begin

    -- Check if address is in ECAM range (2MB window: Bus 0 and Bus 1)
    addr_in_ecam <= unsigned(cpu_addr) >= unsigned(ECAM_BASE) and
                    unsigned(cpu_addr) < unsigned(ECAM_BASE) + x"200000";

    -- Extract standard ECAM fields
    bus_num    <= cpu_addr(27 downto 20);
    dev_num    <= cpu_addr(19 downto 15);
    func_num   <= cpu_addr(14 downto 12);
    reg_offset <= cpu_addr(11 downto 0);

    -- Device selection: Bus 1, Function 0, Device 0..N-1
    process(addr_in_ecam, bus_num, dev_num, func_num)
        variable dev_idx : natural;
    begin
        selected_dev <= 0;
        if addr_in_ecam and bus_num = x"01" and func_num = "000" then
            dev_idx := safe_to_nat(unsigned(dev_num));
            if dev_idx < G_NUM_DEVICES then
                selected_dev <= dev_idx + 1;
            end if;
        end if;
    end process;

    -- Config bus routing (active for all devices, gated by we/re)
    gen_cfg : for i in 0 to G_NUM_DEVICES - 1 generate
        cfg_out(i).addr  <= reg_offset;
        cfg_out(i).wdata <= cpu_wdata;
        cfg_out(i).wstrb <= cpu_wstrb;
        cfg_out(i).we    <= '1' when cpu_valid = '1' and cpu_write = '1'
                                 and selected_dev = i + 1 else '0';
        cfg_out(i).re    <= '1' when cpu_valid = '1' and cpu_write = '0'
                                 and selected_dev = i + 1 else '0';
    end generate;

    -- Response logic
    process(clk)
    begin
        if rising_edge(clk) then
            ready_r <= '0';
            rdata_r <= (others => '1');

            if rst = '1' then
                ready_r <= '0';
            elsif cpu_valid = '1' then
                ready_r <= '1';
                if selected_dev > 0 then
                    rdata_r <= cfg_in(selected_dev - 1).rdata;
                end if;
            end if;
        end if;
    end process;

    cpu_ready <= ready_r;
    cpu_rdata <= rdata_r;

end architecture;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: msi_router.vhd
-- Standard: VHDL-2008
-- MSI Router for Multi-Core i686 SoC
--
-- Routes MSI writes from PCI devices to target LAPIC based on
-- destination APIC ID encoded in MSI address.
--
-- MSI Address Format (x86):
--   Bits [31:20] = 0xFEE (fixed LAPIC base)
--   Bits [19:12] = Destination APIC ID
--   Bits [11:4]  = Reserved (extended dest ID in x2APIC, ignored here)
--   Bit [3]      = RH (Redirection Hint) - ignored for now
--   Bit [2]      = DM (Destination Mode) - 0=Physical, 1=Logical
--   Bits [1:0]   = Reserved
--
-- For simplicity, this implementation uses physical destination mode only.
-- Logical mode and redirection would require additional arbitration.
--
-- Fixed priority arbiter: source 0 = highest priority.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;
use work.safe_numeric_pkg.all;

entity msi_router is
    generic (
        G_NUM_SOURCES : positive := 3;                    -- Number of MSI input ports
        G_NUM_TARGETS : natural range 1 to 8 := 2         -- Number of LAPIC targets
    );
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;

        -- MSI input array (index 0 = highest priority)
        msi_in     : in  axi4lite_master_out_array_t(0 to G_NUM_SOURCES - 1);
        msi_in_rsp : out axi4lite_slave_out_array_t(0 to G_NUM_SOURCES - 1);

        -- LAPIC output (directly to each LAPIC's AXI slave)
        lapic_out : out axi4lite_master_out_t;
        lapic_in  : in  axi4lite_slave_out_t;

        -- Target select (which LAPIC receives the MSI)
        target_sel : out natural range 0 to G_NUM_TARGETS-1
    );
end entity msi_router;

architecture rtl of msi_router is

    -- FSM states
    type state_t is (IDLE, ROUTE, WAIT_RESP);
    signal state : state_t := IDLE;

    -- Active source tracking
    signal active_src : natural range 0 to G_NUM_SOURCES - 1 := 0;

    -- Captured target from MSI address
    signal captured_target : natural range 0 to G_NUM_TARGETS-1 := 0;

    -- Output registers
    signal lapic_out_r : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal msi_rsp_r   : axi4lite_slave_out_array_t(0 to G_NUM_SOURCES - 1) :=
        (others => AXIL_SLAVE_OUT_INIT);

    -- Extract destination APIC ID from MSI address
    function get_msi_dest(addr : std_logic_vector(31 downto 0)) return natural is
        variable dest_id : unsigned(7 downto 0);
    begin
        -- MSI address bits [19:12] = destination APIC ID
        dest_id := unsigned(addr(19 downto 12));
        -- Clamp to valid range
        if dest_id >= G_NUM_TARGETS then
            return 0;  -- Default to BSP if invalid
        else
            return safe_to_nat(dest_id);
        end if;
    end function;

begin

    -- Output assignments
    lapic_out  <= lapic_out_r;
    msi_in_rsp <= msi_rsp_r;
    target_sel <= captured_target;

    ---------------------------------------------------------------------------
    -- MSI Router State Machine
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state <= IDLE;
                active_src <= 0;
                captured_target <= 0;
                lapic_out_r <= AXIL_MASTER_OUT_INIT;
                msi_rsp_r <= (others => AXIL_SLAVE_OUT_INIT);
            else
                -- Default: clear handshakes
                for i in 0 to G_NUM_SOURCES - 1 loop
                    msi_rsp_r(i).awready <= '0';
                    msi_rsp_r(i).wready  <= '0';
                    msi_rsp_r(i).bvalid  <= '0';
                end loop;

                case state is
                    when IDLE =>
                        -- Clear LAPIC outputs
                        lapic_out_r <= AXIL_MASTER_OUT_INIT;

                        -- Fixed priority scan: source 0 = highest
                        for i in 0 to G_NUM_SOURCES - 1 loop
                            if msi_in(i).awvalid = '1' and msi_in(i).wvalid = '1' then
                                active_src <= i;
                                captured_target <= get_msi_dest(msi_in(i).awaddr);

                                -- Accept address and data
                                msi_rsp_r(i).awready <= '1';
                                msi_rsp_r(i).wready  <= '1';

                                -- Forward to LAPIC
                                lapic_out_r.awaddr  <= msi_in(i).awaddr;
                                lapic_out_r.awvalid <= '1';
                                lapic_out_r.awprot  <= msi_in(i).awprot;
                                lapic_out_r.wdata   <= msi_in(i).wdata;
                                lapic_out_r.wstrb   <= msi_in(i).wstrb;
                                lapic_out_r.wvalid  <= '1';

                                state <= ROUTE;
                                exit;  -- First match wins (fixed priority)
                            end if;
                        end loop;

                    when ROUTE =>
                        -- Wait for LAPIC to accept address and data
                        if lapic_in.awready = '1' then
                            lapic_out_r.awvalid <= '0';
                        end if;
                        if lapic_in.wready = '1' then
                            lapic_out_r.wvalid <= '0';
                        end if;

                        -- When both accepted, wait for response
                        if lapic_out_r.awvalid = '0' and lapic_out_r.wvalid = '0' then
                            state <= WAIT_RESP;
                        end if;

                    when WAIT_RESP =>
                        -- Wait for write response from LAPIC
                        lapic_out_r.bready <= '1';

                        if lapic_in.bvalid = '1' then
                            lapic_out_r.bready <= '0';

                            -- Forward response to original source
                            msi_rsp_r(active_src).bresp  <= lapic_in.bresp;
                            msi_rsp_r(active_src).bvalid <= '1';

                            state <= IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

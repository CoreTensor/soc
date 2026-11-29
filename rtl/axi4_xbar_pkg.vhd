-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: axi4_xbar_pkg.vhd
-- Standard: VHDL-2008
-- Parameterized AXI4 Crossbar Package
--
-- Defines types and utilities for building parameterized NxM AXI4 crossbars.
-- Supports the CoreTensor SoC's 64-bit address, 128-bit data bus configuration.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;

package axi4_xbar_pkg is

    ---------------------------------------------------------------------------
    -- Crossbar Configuration Types
    ---------------------------------------------------------------------------

    -- Maximum supported dimensions (compile-time limits)
    constant XBAR_MAX_MASTERS : natural := 8;
    constant XBAR_MAX_SLAVES  : natural := 8;

    -- Priority type for arbitration
    type xbar_priority_array_t is array (natural range <>) of natural;

    -- Fixed-size priority type for synthesis (GHDL synthesis can't handle
    -- unconstrained array generics)
    type xbar_priority_fixed_t is array (0 to XBAR_MAX_MASTERS-1) of natural;

    -- Slave address region definition
    type xbar_region_t is record
        base : std_logic_vector(63 downto 0);  -- Region base address
        mask : std_logic_vector(63 downto 0);  -- Address mask (1 = match bit)
    end record xbar_region_t;

    type xbar_region_array_t is array (natural range <>) of xbar_region_t;

    -- Initial/default region (matches nothing)
    constant XBAR_REGION_INIT : xbar_region_t := (
        base => (others => '0'),
        mask => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Arbitration State Types
    ---------------------------------------------------------------------------

    -- Grant state: which master owns a slave port
    -- NUM_MASTERS indicates no master has grant
    type xbar_grant_array_t is array (natural range <>) of natural;

    -- Transaction tracking: which slave a master is accessing
    -- NUM_SLAVES indicates no active transaction
    type xbar_slave_sel_array_t is array (natural range <>) of natural;

    ---------------------------------------------------------------------------
    -- Address Decode Function
    ---------------------------------------------------------------------------

    -- Decode which slave an address maps to
    -- Returns slave index, or num_slaves if no match (decode error)
    function xbar_decode_addr(
        addr       : std_logic_vector(63 downto 0);
        regions    : xbar_region_array_t;
        num_slaves : natural
    ) return natural;

    ---------------------------------------------------------------------------
    -- Arbitration Function
    ---------------------------------------------------------------------------

    -- Find highest priority master requesting a slave
    -- Returns master index, or num_masters if no requests
    function xbar_arbitrate(
        requests   : std_logic_vector;
        priorities : xbar_priority_fixed_t;
        rr_counter : unsigned;
        num_masters: natural
    ) return natural;

    ---------------------------------------------------------------------------
    -- CoreTensor SoC Memory Map Constants (for default configuration)
    ---------------------------------------------------------------------------

    -- Slave indices
    constant XBAR_SLAVE_DRAM     : natural := 0;
    constant XBAR_SLAVE_BOOTROM  : natural := 1;
    constant XBAR_SLAVE_SOC_CTRL : natural := 2;
    constant XBAR_SLAVE_PCIE     : natural := 3;
    constant XBAR_SLAVE_LAPIC    : natural := 4;
    constant XBAR_SLAVE_PLIC     : natural := 5;
    constant XBAR_SLAVE_ERROR    : natural := 6;

    -- Master indices
    constant XBAR_MASTER_I686    : natural := 0;
    constant XBAR_MASTER_RISCV   : natural := 1;
    constant XBAR_MASTER_GPU_DMA : natural := 2;
    constant XBAR_MASTER_USB_UPP : natural := 3;
    constant XBAR_MASTER_USB_SHV : natural := 4;
    constant XBAR_MASTER_ETH_DMA : natural := 5;

end package axi4_xbar_pkg;

package body axi4_xbar_pkg is

    ---------------------------------------------------------------------------
    -- Address Decode Implementation
    ---------------------------------------------------------------------------
    function xbar_decode_addr(
        addr       : std_logic_vector(63 downto 0);
        regions    : xbar_region_array_t;
        num_slaves : natural
    ) return natural is
    begin
        for i in 0 to num_slaves - 1 loop
            if (addr and regions(i).mask) = (regions(i).base and regions(i).mask) then
                return i;
            end if;
        end loop;
        -- No match - return error slave (last index)
        return num_slaves;
    end function;

    ---------------------------------------------------------------------------
    -- Arbitration Implementation
    ---------------------------------------------------------------------------
    function xbar_arbitrate(
        requests   : std_logic_vector;
        priorities : xbar_priority_fixed_t;
        rr_counter : unsigned;
        num_masters: natural
    ) return natural is
        variable highest_prio : natural := 0;
        variable winner       : natural := num_masters;  -- No winner
        variable tie_count    : natural := 0;
        variable first_tie    : natural := num_masters;
        variable rr_idx       : natural := 0;
        variable rr_count     : natural := 0;
    begin
        -- Find highest priority requesting master
        for i in 0 to num_masters - 1 loop
            if requests(i) = '1' then
                if winner = num_masters then
                    -- First requester
                    winner := i;
                    highest_prio := priorities(i);
                    first_tie := i;
                    tie_count := 1;
                elsif priorities(i) > highest_prio then
                    -- Higher priority wins
                    winner := i;
                    highest_prio := priorities(i);
                    first_tie := i;
                    tie_count := 1;
                elsif priorities(i) = highest_prio then
                    -- Tie - count for round-robin
                    tie_count := tie_count + 1;
                end if;
            end if;
        end loop;

        -- Break ties with round-robin
        if tie_count > 1 then
            -- Find nth tied master based on rr_counter
            rr_idx := to_integer(rr_counter) mod tie_count;
            rr_count := 0;
            for i in 0 to num_masters - 1 loop
                if requests(i) = '1' and priorities(i) = highest_prio then
                    if rr_count = rr_idx then
                        winner := i;
                        exit;
                    end if;
                    rr_count := rr_count + 1;
                end if;
            end loop;
        end if;

        return winner;
    end function;

end package body axi4_xbar_pkg;

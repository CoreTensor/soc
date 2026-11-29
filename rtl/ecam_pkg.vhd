-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- ecam_pkg.vhd
-- Standard: VHDL-2008
-- Record types for parameterized ECAM config bus interface

library ieee;
use ieee.std_logic_1164.all;

package ecam_pkg is

    -- Config bus output: ECAM decoder → device config space
    type ecam_cfg_out_t is record
        addr  : std_logic_vector(11 downto 0);  -- 4KB config space
        we    : std_logic;
        re    : std_logic;
        wdata : std_logic_vector(31 downto 0);
        wstrb : std_logic_vector(3 downto 0);
    end record ecam_cfg_out_t;

    -- Config bus input: device config space → ECAM decoder
    type ecam_cfg_in_t is record
        rdata : std_logic_vector(31 downto 0);
    end record ecam_cfg_in_t;

    type ecam_cfg_out_array_t is array (natural range <>) of ecam_cfg_out_t;
    type ecam_cfg_in_array_t  is array (natural range <>) of ecam_cfg_in_t;

    constant ECAM_CFG_OUT_INIT : ecam_cfg_out_t := (
        addr  => (others => '0'),
        we    => '0',
        re    => '0',
        wdata => (others => '0'),
        wstrb => (others => '0')
    );

    constant ECAM_CFG_IN_INIT : ecam_cfg_in_t := (
        rdata => (others => '0')
    );

end package ecam_pkg;

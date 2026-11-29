-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: axi4_xbar.vhd
-- Standard: VHDL-2008
-- Parameterized AXI4 Crossbar (N Masters x M Slaves)
--
-- Generic crossbar supporting any master/slave count via VHDL-2008
-- unconstrained array ports.
--
-- Features:
--   - Priority-based arbitration with round-robin tie-breaking
--   - Address-based slave decode (CoreTensor SoC memory map)
--   - Transaction ID routing for responses
--   - Single outstanding transaction per master (simplified)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi4_xbar_pkg.all;

entity axi4_xbar is
    generic (
        G_NUM_MASTERS : natural;
        G_NUM_SLAVES  : natural;
        G_PRIORITIES  : xbar_priority_fixed_t   -- (0 to XBAR_MAX_MASTERS-1)
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- Master interfaces (from CPUs and DMA engines)
        m_out : in  axi4_m2s_array_t(0 to G_NUM_MASTERS-1);
        m_in  : out axi4_s2m_array_t(0 to G_NUM_MASTERS-1);

        -- Slave interfaces (to memory/peripherals)
        s_out : out axi4_m2s_array_t(0 to G_NUM_SLAVES-1);
        s_in  : in  axi4_s2m_array_t(0 to G_NUM_SLAVES-1)
    );
end entity axi4_xbar;

architecture rtl of axi4_xbar is

    -- Read channel tracking per master
    signal m_rd_slave  : xbar_slave_sel_array_t(0 to G_NUM_MASTERS-1) := (others => G_NUM_SLAVES);
    signal m_rd_active : std_logic_vector(G_NUM_MASTERS-1 downto 0) := (others => '0');

    -- Write channel tracking per master
    signal m_wr_slave  : xbar_slave_sel_array_t(0 to G_NUM_MASTERS-1) := (others => G_NUM_SLAVES);
    signal m_wr_active : std_logic_vector(G_NUM_MASTERS-1 downto 0) := (others => '0');

    -- Arbitration grants per slave (which master owns it)
    signal s_ar_grant : xbar_grant_array_t(0 to G_NUM_SLAVES-1) := (others => G_NUM_MASTERS);
    signal s_aw_grant : xbar_grant_array_t(0 to G_NUM_SLAVES-1) := (others => G_NUM_MASTERS);

    -- Round-robin counter for tie-breaking
    signal rr_counter : unsigned(2 downto 0) := (others => '0');

    -- Address decode for each master
    type slave_sel_array_t is array (0 to G_NUM_MASTERS-1) of natural range 0 to G_NUM_SLAVES;
    signal m_ar_slave_sel : slave_sel_array_t;
    signal m_aw_slave_sel : slave_sel_array_t;

    -- Extended address decode function (matches CoreTensor memory map)
    function decode_slave_ext(addr : std_logic_vector(63 downto 0)) return natural is
    begin
        -- CLINT: 0x0200_0000 - 0x0200_FFFF (64KB, RISC-V SiFive standard)
        if addr(39 downto 16) = x"000200" and addr(63 downto 40) = (63 downto 40 => '0') then
            return 4;  -- SLAVE_IRQ (CLINT shares S4 with PLIC)
        end if;

        -- DRAM: 0x0000_0000 - 0x7FFF_FFFF (2GB)
        if unsigned(addr(63 downto 31)) = 0 then
            return 0;  -- SLAVE_DRAM
        end if;

        -- Boot ROM: 0xFFFF_0000 - 0xFFFF_FFFF (64KB)
        if addr(39 downto 16) = x"00FFFF" and addr(63 downto 40) = (63 downto 40 => '0') then
            return 1;  -- SLAVE_BOOTROM
        end if;

        -- SoC Control: 0xA000_0000 - 0xA000_FFFF (64KB)
        if addr(39 downto 16) = x"00A000" and addr(63 downto 40) = (63 downto 40 => '0') then
            return 2;  -- SLAVE_SOC_CTRL
        end if;

        -- PCIe BAR MMIO: 0x8000_0000 - 0x81FF_FFFF (32MB)
        if addr(63 downto 25) = (63 downto 25 => '0') & "1000" then
            return 3;  -- SLAVE_PCIE
        end if;

        -- ECAM: 0x9000_0000 - 0x900F_FFFF (1MB)
        if addr(39 downto 20) = x"00900" and addr(63 downto 40) = (63 downto 40 => '0') then
            return 3;  -- SLAVE_PCIE (same slave handles ECAM and BAR)
        end if;

        -- LAPIC: 0xFEE0_0000 - 0xFEE0_0FFF (4KB)
        if addr(39 downto 12) = x"00FEE00" and addr(63 downto 40) = (63 downto 40 => '0') then
            return 4;  -- SLAVE_IRQ (LAPIC/PLIC)
        end if;

        -- IOAPIC: 0xFEC0_0000 - 0xFEC0_0FFF (4KB)
        if addr(39 downto 12) = x"00FEC00" and addr(63 downto 40) = (63 downto 40 => '0') then
            return 4;  -- SLAVE_IRQ (IOAPIC)
        end if;

        -- HPET: 0xFED0_0000 - 0xFED0_03FF (1KB)
        if addr(39 downto 10) = x"00FED00" & "00" and addr(63 downto 40) = (63 downto 40 => '0') then
            return 4;  -- SLAVE_IRQ (HPET)
        end if;

        -- PLIC: 0x0C00_0000 - 0x0FFF_FFFF (64MB)
        if addr(63 downto 26) = (63 downto 26 => '0') & "11" then
            return 4;  -- SLAVE_IRQ (LAPIC/PLIC)
        end if;

        -- Default: decode error (invalid address)
        return G_NUM_SLAVES;  -- Will be treated as error
    end function;

begin

    ---------------------------------------------------------------------------
    -- Address Decode
    ---------------------------------------------------------------------------
    gen_addr_decode: for i in 0 to G_NUM_MASTERS-1 generate
        m_ar_slave_sel(i) <= decode_slave_ext(m_out(i).araddr);
        m_aw_slave_sel(i) <= decode_slave_ext(m_out(i).awaddr);
    end generate;

    ---------------------------------------------------------------------------
    -- Read Channel Arbitration
    ---------------------------------------------------------------------------
    process(clk)
        variable m_wants : std_logic_vector(G_NUM_MASTERS-1 downto 0);
        variable winner  : natural;
        variable ar_m    : natural;
        variable rd_s    : natural;
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                m_rd_active <= (others => '0');
                m_rd_slave <= (others => G_NUM_SLAVES);
                s_ar_grant <= (others => G_NUM_MASTERS);
                rr_counter <= (others => '0');
            else
                -- Per-slave arbitration
                for s in 0 to G_NUM_SLAVES-1 loop
                    if s_ar_grant(s) = G_NUM_MASTERS then
                        -- Slave is free, check for requests
                        for m in 0 to G_NUM_MASTERS-1 loop
                            m_wants(m) := '0';
                            if m_out(m).arvalid = '1' and
                               m_ar_slave_sel(m) = s and
                               m_rd_active(m) = '0' then
                                m_wants(m) := '1';
                            end if;
                        end loop;

                        -- Find winner
                        winner := xbar_arbitrate(m_wants, G_PRIORITIES, rr_counter, G_NUM_MASTERS);
                        if winner < G_NUM_MASTERS then
                            s_ar_grant(s) <= winner;
                            rr_counter <= rr_counter + 1;
                        end if;
                    end if;

                    -- Track AR handshake completion
                    if s_ar_grant(s) < G_NUM_MASTERS then
                        ar_m := s_ar_grant(s);

                        if s_in(s).arready = '1' and m_out(ar_m).arvalid = '1' then
                            m_rd_active(ar_m) <= '1';
                            m_rd_slave(ar_m) <= s;
                            s_ar_grant(s) <= G_NUM_MASTERS;  -- Release grant
                        end if;
                    end if;
                end loop;

                -- Track read transaction completion (R channel with rlast)
                for m in 0 to G_NUM_MASTERS-1 loop
                    if m_rd_active(m) = '1' then
                        rd_s := m_rd_slave(m);
                        if rd_s < G_NUM_SLAVES then
                            if s_in(rd_s).rvalid = '1' and m_out(m).rready = '1' and s_in(rd_s).rlast = '1' then
                                m_rd_active(m) <= '0';
                                m_rd_slave(m) <= G_NUM_SLAVES;
                            end if;
                        end if;
                    end if;
                end loop;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Write Channel Arbitration
    ---------------------------------------------------------------------------
    process(clk)
        variable m_wants : std_logic_vector(G_NUM_MASTERS-1 downto 0);
        variable winner  : natural;
        variable aw_m    : natural;
        variable wr_s    : natural;
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                m_wr_active <= (others => '0');
                m_wr_slave <= (others => G_NUM_SLAVES);
                s_aw_grant <= (others => G_NUM_MASTERS);
            else
                -- Per-slave arbitration
                for s in 0 to G_NUM_SLAVES-1 loop
                    if s_aw_grant(s) = G_NUM_MASTERS then
                        -- Slave is free, check for requests
                        for m in 0 to G_NUM_MASTERS-1 loop
                            m_wants(m) := '0';
                            if m_out(m).awvalid = '1' and
                               m_aw_slave_sel(m) = s and
                               m_wr_active(m) = '0' then
                                m_wants(m) := '1';
                            end if;
                        end loop;

                        -- Find winner
                        winner := xbar_arbitrate(m_wants, G_PRIORITIES, rr_counter, G_NUM_MASTERS);
                        if winner < G_NUM_MASTERS then
                            s_aw_grant(s) <= winner;
                        end if;
                    end if;

                    -- Track AW handshake completion
                    if s_aw_grant(s) < G_NUM_MASTERS then
                        aw_m := s_aw_grant(s);

                        if s_in(s).awready = '1' and m_out(aw_m).awvalid = '1' then
                            m_wr_active(aw_m) <= '1';
                            m_wr_slave(aw_m) <= s;
                            s_aw_grant(s) <= G_NUM_MASTERS;  -- Release grant
                        end if;
                    end if;
                end loop;

                -- Track write transaction completion (B channel handshake)
                for m in 0 to G_NUM_MASTERS-1 loop
                    if m_wr_active(m) = '1' then
                        wr_s := m_wr_slave(m);
                        if wr_s < G_NUM_SLAVES then
                            if s_in(wr_s).bvalid = '1' and m_out(m).bready = '1' then
                                m_wr_active(m) <= '0';
                                m_wr_slave(m) <= G_NUM_SLAVES;
                            end if;
                        end if;
                    end if;
                end loop;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Master-to-Slave Request Routing (combinational, per-slave generate)
    ---------------------------------------------------------------------------
    gen_slave_routing : for s in 0 to G_NUM_SLAVES-1 generate
        signal owner_rd : natural range 0 to G_NUM_MASTERS := G_NUM_MASTERS;
        signal owner_wr : natural range 0 to G_NUM_MASTERS := G_NUM_MASTERS;
        -- Effective W-channel owner: AW grant master (during grant) or write-active master
        signal eff_wr   : natural range 0 to G_NUM_MASTERS := G_NUM_MASTERS;
    begin
        -- Find which master owns read channel for this slave
        process(m_rd_slave)
        begin
            owner_rd <= G_NUM_MASTERS;
            for m in 0 to G_NUM_MASTERS-1 loop
                if m_rd_slave(m) = s then owner_rd <= m; end if;
            end loop;
        end process;

        -- Find which master owns write channel for this slave
        process(m_wr_slave)
        begin
            owner_wr <= G_NUM_MASTERS;
            for m in 0 to G_NUM_MASTERS-1 loop
                if m_wr_slave(m) = s then owner_wr <= m; end if;
            end loop;
        end process;

        -- W channel must be routed during AW grant phase (before AW handshake
        -- completes) so slaves that require simultaneous AW+W see both.
        eff_wr <= s_aw_grant(s) when s_aw_grant(s) < G_NUM_MASTERS else owner_wr;

        -- AR channel routing
        s_out(s).arid    <= m_out(s_ar_grant(s)).arid    when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).araddr  <= m_out(s_ar_grant(s)).araddr  when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).arlen   <= m_out(s_ar_grant(s)).arlen   when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).arsize  <= m_out(s_ar_grant(s)).arsize  when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).arburst <= m_out(s_ar_grant(s)).arburst when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).arlock  <= m_out(s_ar_grant(s)).arlock  when s_ar_grant(s) < G_NUM_MASTERS else '0';
        s_out(s).arcache <= m_out(s_ar_grant(s)).arcache when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).arprot  <= m_out(s_ar_grant(s)).arprot  when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).arqos   <= m_out(s_ar_grant(s)).arqos   when s_ar_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).arvalid <= m_out(s_ar_grant(s)).arvalid when s_ar_grant(s) < G_NUM_MASTERS else '0';
        s_out(s).rready  <= m_out(owner_rd).rready       when owner_rd < G_NUM_MASTERS else '0';

        -- AW channel routing
        s_out(s).awid    <= m_out(s_aw_grant(s)).awid    when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awaddr  <= m_out(s_aw_grant(s)).awaddr  when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awlen   <= m_out(s_aw_grant(s)).awlen   when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awsize  <= m_out(s_aw_grant(s)).awsize  when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awburst <= m_out(s_aw_grant(s)).awburst when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awlock  <= m_out(s_aw_grant(s)).awlock  when s_aw_grant(s) < G_NUM_MASTERS else '0';
        s_out(s).awcache <= m_out(s_aw_grant(s)).awcache when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awprot  <= m_out(s_aw_grant(s)).awprot  when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awqos   <= m_out(s_aw_grant(s)).awqos   when s_aw_grant(s) < G_NUM_MASTERS else (others => '0');
        s_out(s).awvalid <= m_out(s_aw_grant(s)).awvalid when s_aw_grant(s) < G_NUM_MASTERS else '0';

        -- W channel routing (uses eff_wr so W is presented alongside AW during grant)
        s_out(s).wdata  <= m_out(eff_wr).wdata  when eff_wr < G_NUM_MASTERS else (others => '0');
        s_out(s).wstrb  <= m_out(eff_wr).wstrb  when eff_wr < G_NUM_MASTERS else (others => '0');
        s_out(s).wlast  <= m_out(eff_wr).wlast  when eff_wr < G_NUM_MASTERS else '0';
        s_out(s).wvalid <= m_out(eff_wr).wvalid when eff_wr < G_NUM_MASTERS else '0';
        s_out(s).bready <= m_out(eff_wr).bready when eff_wr < G_NUM_MASTERS else '0';
    end generate;

    ---------------------------------------------------------------------------
    -- Slave-to-Master Response Routing (combinational, per-master generate)
    ---------------------------------------------------------------------------
    gen_master_responses : for m in 0 to G_NUM_MASTERS-1 generate
        process(s_ar_grant, s_aw_grant, m_rd_slave, m_wr_slave, s_in, m_out)
            variable rd_s : natural;
            variable wr_s : natural;
        begin
            -- Default: no response
            m_in(m).arready <= '0';
            m_in(m).rid     <= (others => '0');
            m_in(m).rdata   <= (others => '0');
            m_in(m).rresp   <= AXI_RESP_DECERR;
            m_in(m).rlast   <= '1';
            m_in(m).rvalid  <= '0';
            m_in(m).awready <= '0';
            m_in(m).wready  <= '0';
            m_in(m).bid     <= (others => '0');
            m_in(m).bresp   <= AXI_RESP_DECERR;
            m_in(m).bvalid  <= '0';

            -- arready: from whichever slave granted AR to this master
            for s in 0 to G_NUM_SLAVES-1 loop
                if s_ar_grant(s) = m then
                    m_in(m).arready <= s_in(s).arready;
                end if;
            end loop;

            -- Read data: from the slave this master is reading
            rd_s := m_rd_slave(m);
            if rd_s < G_NUM_SLAVES then
                m_in(m).rid    <= s_in(rd_s).rid;
                m_in(m).rdata  <= s_in(rd_s).rdata;
                m_in(m).rresp  <= s_in(rd_s).rresp;
                m_in(m).rlast  <= s_in(rd_s).rlast;
                m_in(m).rvalid <= s_in(rd_s).rvalid;
            end if;

            -- awready: from whichever slave granted AW to this master
            for s in 0 to G_NUM_SLAVES-1 loop
                if s_aw_grant(s) = m then
                    m_in(m).awready <= s_in(s).awready;
                end if;
            end loop;

            -- Write response: from the slave this master is writing
            wr_s := m_wr_slave(m);
            if wr_s < G_NUM_SLAVES then
                m_in(m).wready <= s_in(wr_s).wready;
                m_in(m).bid    <= s_in(wr_s).bid;
                m_in(m).bresp  <= s_in(wr_s).bresp;
                m_in(m).bvalid <= s_in(wr_s).bvalid;
            end if;

            -- wready during AW grant phase (before m_wr_slave is set)
            for s in 0 to G_NUM_SLAVES-1 loop
                if s_aw_grant(s) = m then
                    m_in(m).wready <= s_in(s).wready;
                end if;
            end loop;
        end process;
    end generate;

end architecture rtl;

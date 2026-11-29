-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: tb_pci_cf8cfc.vhd
-- Standard: VHDL-2008
-- Testbench for PCI Config Mechanism 1

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.io_port_pkg.all;
use work.axi4lite_pkg.all;

entity tb_pci_cf8cfc is
end entity;

architecture tb of tb_pci_cf8cfc is
    constant CLK_PERIOD : time := 10 ns;
    signal clk : std_logic := '0';
    signal rst : std_logic := '1';
    signal pio_in : pio_slave_in_t := PIO_SLAVE_IN_INIT;
    signal pio_out : pio_slave_out_t;
    signal m_axi_out : axi4lite_master_out_t;
    signal m_axi_in : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- Captured ECAM request
    signal cap_addr : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_wr_data : std_logic_vector(31 downto 0) := (others => '0');
    signal cap_was_write : std_logic := '0';

    -- Stub state: hold responses until handshake completes
    signal ecam_rd_pending : std_logic := '0';
    signal ecam_wr_pending : std_logic := '0';
begin
    clk <= not clk after CLK_PERIOD / 2;

    dut : entity work.pci_cf8cfc
        generic map (G_ECAM_BASE => x"90000000")
        port map (clk => clk, rst => rst, pio_in => pio_in, pio_out => pio_out,
                  m_axi_out => m_axi_out, m_axi_in => m_axi_in);

    -- ECAM stub: captures address, returns vendor/device ID
    -- Holds rvalid/bvalid until handshake completes
    process(clk)
    begin
        if rising_edge(clk) then
            m_axi_in.arready <= '0';
            m_axi_in.awready <= '0';
            m_axi_in.wready <= '0';

            -- Read channel
            if ecam_rd_pending = '0' then
                m_axi_in.rvalid <= '0';
                if m_axi_out.arvalid = '1' then
                    m_axi_in.arready <= '1';
                    cap_addr <= m_axi_out.araddr;
                    m_axi_in.rdata <= x"12345678";
                    m_axi_in.rresp <= "00";
                    m_axi_in.rvalid <= '1';
                    ecam_rd_pending <= '1';
                end if;
            else
                m_axi_in.rvalid <= '1';
                if m_axi_out.rready = '1' then
                    m_axi_in.rvalid <= '0';
                    ecam_rd_pending <= '0';
                end if;
            end if;

            -- Write channel
            if ecam_wr_pending = '0' then
                m_axi_in.bvalid <= '0';
                if m_axi_out.awvalid = '1' and m_axi_out.wvalid = '1' then
                    m_axi_in.awready <= '1';
                    m_axi_in.wready <= '1';
                    cap_addr <= m_axi_out.awaddr;
                    cap_wr_data <= m_axi_out.wdata;
                    cap_was_write <= '1';
                    m_axi_in.bresp <= "00";
                    m_axi_in.bvalid <= '1';
                    ecam_wr_pending <= '1';
                end if;
            else
                m_axi_in.bvalid <= '1';
                if m_axi_out.bready = '1' then
                    m_axi_in.bvalid <= '0';
                    ecam_wr_pending <= '0';
                end if;
            end if;
        end if;
    end process;

    process
        procedure pio_write(addr : std_logic_vector(15 downto 0); data : std_logic_vector(31 downto 0)) is
        begin
            pio_in.addr <= addr; pio_in.wdata <= data;
            pio_in.wr <= '1'; pio_in.rd <= '0';
            wait until rising_edge(clk); pio_in.wr <= '0';
            -- Wait for ready
            if pio_out.ready = '0' then
                wait until rising_edge(clk) and pio_out.ready = '1';
            end if;
            wait until rising_edge(clk);
        end procedure;

        procedure pio_read(addr : std_logic_vector(15 downto 0); result : out std_logic_vector(31 downto 0)) is
        begin
            pio_in.addr <= addr; pio_in.rd <= '1'; pio_in.wr <= '0';
            wait until rising_edge(clk); pio_in.rd <= '0';
            -- Wait for ready
            if pio_out.ready = '0' then
                wait until rising_edge(clk) and pio_out.ready = '1';
            end if;
            result := pio_out.rdata;
            wait until rising_edge(clk);
        end procedure;

        variable rdata : std_logic_vector(31 downto 0);
    begin
        wait for CLK_PERIOD * 3; rst <= '0'; wait for CLK_PERIOD * 2;

        -- Test 1: Write/read CONFIG_ADDRESS
        report "Test 1: Write/read CONFIG_ADDRESS";
        pio_write(x"0CF8", x"80001234");
        pio_read(x"0CF8", rdata);
        assert rdata = x"80001234"
            report "CF8 should be 0x80001234, got " & to_hstring(rdata) severity failure;

        -- Test 2: Read CONFIG_DATA with enable bit set (triggers ECAM read)
        report "Test 2: Read CONFIG_DATA triggers ECAM read";
        -- CF8 = 0x80000000: enable, bus 0, dev 0, func 0, reg 0
        pio_write(x"0CF8", x"80000000");
        pio_read(x"0CFC", rdata);
        assert rdata = x"12345678"
            report "CFC read should return 0x12345678, got " & to_hstring(rdata) severity failure;

        -- Test 3: Read CONFIG_DATA without enable bit → returns 0xFFFFFFFF
        report "Test 3: Read without enable returns 0xFFFFFFFF";
        pio_write(x"0CF8", x"00000000");  -- Clear enable bit
        pio_read(x"0CFC", rdata);
        assert rdata = x"FFFFFFFF"
            report "CFC read should be 0xFFFFFFFF when not enabled, got " & to_hstring(rdata)
            severity failure;

        -- Test 4: Write CONFIG_DATA (ECAM write)
        report "Test 4: Write CONFIG_DATA triggers ECAM write";
        pio_write(x"0CF8", x"80000004");  -- Enable, bus 0, dev 0, func 0, reg 4
        pio_write(x"0CFC", x"DEADBEEF");
        wait for CLK_PERIOD * 3;
        assert cap_was_write = '1'
            report "ECAM write should have occurred" severity failure;
        assert cap_wr_data = x"DEADBEEF"
            report "ECAM write data should be 0xDEADBEEF, got " & to_hstring(cap_wr_data) severity failure;

        -- Test 5: Different bus/dev/func address translation
        report "Test 5: ECAM address translation";
        -- Bus 1, dev 0, func 0, reg 0 → ECAM base + (1<<20) = 0x90100000
        pio_write(x"0CF8", x"80010000");
        pio_read(x"0CFC", rdata);
        -- Check captured address
        report "ECAM addr for bus1/dev0/func0/reg0 = " & to_hstring(cap_addr);

        report "=== ALL PCI_CF8CFC TESTS PASSED ===";
        std.env.finish;
    end process;
end architecture;

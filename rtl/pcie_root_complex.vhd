-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: pcie_root_complex.vhd
-- Standard: VHDL-2008
-- PCIe Root Complex for CoreTensor SoC
--
-- This is NOT real PCIe - no TLPs, no LTSSM, no physical layer.
-- It provides:
--   - ECAM-compatible config space for Linux pci-host-ecam-generic driver
--   - Parameterized BAR-based MMIO routing to devices via AXI-Lite array
--   - Integration of config space and BAR router

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;
use work.ecam_pkg.all;

entity pcie_root_complex is
    generic (
        ECAM_BASE  : std_logic_vector(31 downto 0) := x"90000000";
        G_NUM_BARS : positive := 4
    );
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;

        -- AXI4-Lite slave interface (from crossbar)
        s_axi_in  : in  axi4lite_slave_in_t;
        s_axi_out : out axi4lite_slave_out_t;

        -- BAR decode input (base/size/enabled from device config spaces)
        bar_info : in bar_info_array_t(0 to G_NUM_BARS - 1);

        -- BAR AXI-Lite master outputs (one per BAR)
        bar_m_axil_out : out axi4lite_master_out_array_t(0 to G_NUM_BARS - 1);
        bar_m_axil_in  : in  axi4lite_slave_out_array_t(0 to G_NUM_BARS - 1);

        -- GPU config passthrough (ECAM → gpu_top embedded pci_gpu_cfg)
        gpu_cfg_addr_o   : out std_logic_vector(7 downto 0);
        gpu_cfg_wdata_o  : out std_logic_vector(31 downto 0);
        gpu_cfg_wen_o    : out std_logic;
        gpu_cfg_be_o     : out std_logic_vector(3 downto 0);
        gpu_cfg_rdata_i  : in  std_logic_vector(31 downto 0);
        gpu_cfg_ren_o    : out std_logic;

        -- Ethernet config passthrough (ECAM → eth_top embedded pci_eth_cfg)
        eth_cfg_addr_o   : out std_logic_vector(7 downto 0);
        eth_cfg_wdata_o  : out std_logic_vector(31 downto 0);
        eth_cfg_wen_o    : out std_logic;
        eth_cfg_be_o     : out std_logic_vector(3 downto 0);
        eth_cfg_rdata_i  : in  std_logic_vector(31 downto 0);
        eth_cfg_ren_o    : out std_logic;

        -- xHCI config outputs (from local config space)
        xhci_bar0_base : out std_logic_vector(31 downto 0);
        xhci_cmd_mem_en: out std_logic
    );
end entity pcie_root_complex;

architecture rtl of pcie_root_complex is

    -- ECAM decoder signals
    signal ecam_valid : std_logic;
    signal ecam_write : std_logic;
    signal ecam_addr  : std_logic_vector(31 downto 0);
    signal ecam_wdata : std_logic_vector(31 downto 0);
    signal ecam_wstrb : std_logic_vector(3 downto 0);
    signal ecam_rdata : std_logic_vector(31 downto 0);
    signal ecam_ready : std_logic;

    -- ECAM config bus arrays (0=xHCI, 1=GPU, 2=ISA, 3=Ethernet)
    constant NUM_PCI_DEVICES : positive := 4;
    signal ecam_cfg_out : ecam_cfg_out_array_t(0 to NUM_PCI_DEVICES - 1);
    signal ecam_cfg_in  : ecam_cfg_in_array_t(0 to NUM_PCI_DEVICES - 1);

    -- Config rdata from local devices (xHCI, ISA) written into ecam_cfg_in
    signal xhci_cfg_rdata : std_logic_vector(31 downto 0);
    signal isa_cfg_rdata  : std_logic_vector(31 downto 0);

    -- Config outputs
    signal xhci_bar0_base_i : std_logic_vector(31 downto 0);
    signal xhci_cmd_mem_en_i: std_logic;

    -- xHCI MSI-X config (exposed for external MSI-X engine)
    signal xhci_msix_enable    : std_logic;
    signal xhci_msix_func_mask : std_logic;

    signal xhci_bar0_base_64 : std_logic_vector(63 downto 0);

    -- FSM
    type state_t is (IDLE, ST_ECAM_READ, ST_ECAM_WRITE, BAR_ACCESS, RESPOND);
    signal state : state_t := IDLE;

    -- AXI output
    signal axi_out_r : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- Captured request
    signal captured_addr  : std_logic_vector(31 downto 0);
    signal captured_wdata : std_logic_vector(31 downto 0);
    signal captured_wstrb : std_logic_vector(3 downto 0);
    signal is_read        : boolean;

    -- Target BAR index (G_NUM_BARS = no match)
    signal target : natural range 0 to G_NUM_BARS;

begin

    -- External outputs
    xhci_bar0_base <= xhci_bar0_base_i;
    xhci_cmd_mem_en <= xhci_cmd_mem_en_i;

    -- ECAM config bus routing to ecam_cfg_in (local + external rdata)
    ecam_cfg_in(0).rdata <= xhci_cfg_rdata;       -- xHCI (local)
    ecam_cfg_in(1).rdata <= gpu_cfg_rdata_i;       -- GPU (external)
    ecam_cfg_in(2).rdata <= isa_cfg_rdata;         -- ISA (local)
    ecam_cfg_in(3).rdata <= eth_cfg_rdata_i;       -- Ethernet (external)

    -- GPU config passthrough: ECAM decoder → gpu_top embedded pci_gpu_cfg
    gpu_cfg_addr_o  <= ecam_cfg_out(1).addr(7 downto 0);
    gpu_cfg_wdata_o <= ecam_cfg_out(1).wdata;
    gpu_cfg_wen_o   <= ecam_cfg_out(1).we;
    gpu_cfg_be_o    <= ecam_cfg_out(1).wstrb;
    gpu_cfg_ren_o   <= ecam_cfg_out(1).re;

    -- Ethernet config passthrough: ECAM decoder → eth_top embedded pci_eth_cfg
    eth_cfg_addr_o  <= ecam_cfg_out(3).addr(7 downto 0);
    eth_cfg_wdata_o <= ecam_cfg_out(3).wdata;
    eth_cfg_wen_o   <= ecam_cfg_out(3).we;
    eth_cfg_be_o    <= ecam_cfg_out(3).wstrb;
    eth_cfg_ren_o   <= ecam_cfg_out(3).re;

    -- AXI output
    s_axi_out <= axi_out_r;

    ---------------------------------------------------------------------------
    -- ECAM Decoder
    ---------------------------------------------------------------------------
    u_ecam : entity work.ecam_decoder
        generic map (
            ECAM_BASE     => ECAM_BASE,
            G_NUM_DEVICES => NUM_PCI_DEVICES
        )
        port map (
            clk       => clk,
            rst       => rst,
            cpu_valid => ecam_valid,
            cpu_write => ecam_write,
            cpu_addr  => ecam_addr,
            cpu_wdata => ecam_wdata,
            cpu_wstrb => ecam_wstrb,
            cpu_rdata => ecam_rdata,
            cpu_ready => ecam_ready,
            cfg_out   => ecam_cfg_out,
            cfg_in    => ecam_cfg_in
        );

    ---------------------------------------------------------------------------
    -- xHCI Config Space
    ---------------------------------------------------------------------------
    u_xhci_cfg : entity work.pci_cfg_msix
        generic map (
            G_VENDOR_ID        => x"1234",
            G_DEVICE_ID        => x"0C03",
            G_REVISION         => x"01",
            G_CLASS_CODE       => x"0C0330",
            G_SUBSYS_VENDOR    => x"1234",
            G_SUBSYS_ID        => x"0001",
            G_BAR0_MASK        => x"FFF00000",
            G_NUM_MSIX_VECTORS => 1,
            G_MSIX_CAP_OFFSET  => 16#70#,
            G_MSIX_TABLE_OFFSET => 16#1000#,
            G_MSIX_PBA_OFFSET  => 16#1800#,
            G_CAP_PTR          => 16#70#
        )
        port map (
            clk            => clk,
            rst            => rst,
            cfg_addr       => ecam_cfg_out(0).addr(7 downto 0),
            cfg_wdata      => ecam_cfg_out(0).wdata,
            cfg_wen        => ecam_cfg_out(0).we,
            cfg_ren        => '1',
            cfg_be         => ecam_cfg_out(0).wstrb,
            cfg_rdata      => xhci_cfg_rdata,
            bar0_base      => xhci_bar0_base_64,
            bar0_enabled   => open,
            bar2_base      => open,
            bar2_enabled   => open,
            cmd_mem_en     => xhci_cmd_mem_en_i,
            bus_master_en  => open,
            intx_disable   => open,
            msix_enable    => xhci_msix_enable,
            msix_func_mask => xhci_msix_func_mask,
            irq_pending    => '0'
        );

    xhci_bar0_base_i <= xhci_bar0_base_64(31 downto 0);

    -- GPU Config Space is now embedded in gpu_top (pci_gpu_cfg instantiated
    -- inside gpu_top). Config passthrough ports wire ECAM decoder to gpu_top.

    ---------------------------------------------------------------------------
    -- ISA Bridge Config Space (no BARs, no MSI)
    ---------------------------------------------------------------------------
    u_isa_cfg : entity work.pci_cfg_msix
        generic map (
            G_VENDOR_ID     => x"8086",
            G_DEVICE_ID     => x"7110",
            G_REVISION      => x"01",
            G_CLASS_CODE    => x"060100",
            G_SUBSYS_VENDOR => x"8086",
            G_SUBSYS_ID     => x"7110"
        )
        port map (
            clk            => clk,
            rst            => rst,
            cfg_addr       => ecam_cfg_out(2).addr(7 downto 0),
            cfg_wdata      => ecam_cfg_out(2).wdata,
            cfg_wen        => ecam_cfg_out(2).we,
            cfg_ren        => '1',
            cfg_be         => ecam_cfg_out(2).wstrb,
            cfg_rdata      => isa_cfg_rdata,
            bar0_base      => open,
            bar0_enabled   => open,
            bar2_base      => open,
            bar2_enabled   => open,
            cmd_mem_en     => open,
            bus_master_en  => open,
            intx_disable   => open,
            msix_enable    => open,
            msix_func_mask => open,
            irq_pending    => '0'
        );

    ---------------------------------------------------------------------------
    -- Main State Machine
    ---------------------------------------------------------------------------
    process(clk)
        variable addr_v       : std_logic_vector(31 downto 0);
        variable ecam_match_v : boolean;
        variable bar_found_v  : boolean;
        variable bar_idx_v    : natural range 0 to G_NUM_BARS - 1;
    begin
        if rising_edge(clk) then
            -- Default handshakes
            axi_out_r.awready <= '0';
            axi_out_r.wready  <= '0';
            axi_out_r.bvalid  <= '0';
            axi_out_r.arready <= '0';
            axi_out_r.rvalid  <= '0';

            -- ECAM defaults
            ecam_valid <= '0';
            ecam_write <= '0';

            -- BAR AXI-Lite defaults
            for i in 0 to G_NUM_BARS - 1 loop
                bar_m_axil_out(i) <= AXIL_MASTER_OUT_INIT;
            end loop;

            if rst = '1' then
                state <= IDLE;
                target <= G_NUM_BARS;
            else
                case state is
                    when IDLE =>
                        -- Pre-compute address decode
                        if s_axi_in.arvalid = '1' then
                            addr_v := s_axi_in.araddr;
                        elsif s_axi_in.awvalid = '1' then
                            addr_v := s_axi_in.awaddr;
                        else
                            addr_v := (others => '0');
                        end if;

                        ecam_match_v := unsigned(addr_v) >= unsigned(ECAM_BASE) and
                                        unsigned(addr_v) < unsigned(ECAM_BASE) + x"100000";

                        bar_found_v := false;
                        bar_idx_v := 0;
                        if not ecam_match_v then
                            for i in 0 to G_NUM_BARS - 1 loop
                                if addr_in_bar(addr_v, bar_info(i)) then
                                    bar_found_v := true;
                                    bar_idx_v := i;
                                    exit;
                                end if;
                            end loop;
                        end if;

                        -- Handle read
                        if s_axi_in.arvalid = '1' then
                            axi_out_r.arready <= '1';
                            captured_addr <= s_axi_in.araddr;
                            is_read <= true;

                            if ecam_match_v then
                                state <= ST_ECAM_READ;
                            elsif bar_found_v then
                                target <= bar_idx_v;
                                state <= BAR_ACCESS;
                            else
                                target <= G_NUM_BARS;
                                state <= RESPOND;
                            end if;

                        -- Handle write
                        elsif s_axi_in.awvalid = '1' and s_axi_in.wvalid = '1' then
                            axi_out_r.awready <= '1';
                            axi_out_r.wready  <= '1';
                            captured_addr  <= s_axi_in.awaddr;
                            captured_wdata <= s_axi_in.wdata;
                            captured_wstrb <= s_axi_in.wstrb;
                            is_read <= false;

                            if ecam_match_v then
                                state <= ST_ECAM_WRITE;
                            elsif bar_found_v then
                                target <= bar_idx_v;
                                state <= BAR_ACCESS;
                            else
                                target <= G_NUM_BARS;
                                state <= RESPOND;
                            end if;
                        end if;

                    when ST_ECAM_READ =>
                        ecam_valid <= '1';
                        ecam_write <= '0';
                        ecam_addr  <= captured_addr;

                        if ecam_ready = '1' then
                            axi_out_r.rdata  <= ecam_rdata;
                            axi_out_r.rresp  <= AXIL_RESP_OKAY;
                            state <= RESPOND;
                        end if;

                    when ST_ECAM_WRITE =>
                        ecam_valid <= '1';
                        ecam_write <= '1';
                        ecam_addr  <= captured_addr;
                        ecam_wdata <= captured_wdata;
                        ecam_wstrb <= captured_wstrb;

                        if ecam_ready = '1' then
                            axi_out_r.bresp <= AXIL_RESP_OKAY;
                            state <= RESPOND;
                        end if;

                    when BAR_ACCESS =>
                        if is_read then
                            bar_m_axil_out(target).araddr  <= captured_addr;
                            bar_m_axil_out(target).arprot  <= "000";
                            bar_m_axil_out(target).arvalid <= '1';
                            bar_m_axil_out(target).rready  <= '1';

                            if bar_m_axil_in(target).rvalid = '1' then
                                axi_out_r.rdata <= bar_m_axil_in(target).rdata;
                                axi_out_r.rresp <= bar_m_axil_in(target).rresp;
                                state <= RESPOND;
                            end if;
                        else
                            bar_m_axil_out(target).awaddr  <= captured_addr;
                            bar_m_axil_out(target).awprot  <= "000";
                            bar_m_axil_out(target).awvalid <= '1';
                            bar_m_axil_out(target).wdata   <= captured_wdata;
                            bar_m_axil_out(target).wstrb   <= captured_wstrb;
                            bar_m_axil_out(target).wvalid  <= '1';
                            bar_m_axil_out(target).bready  <= '1';

                            if bar_m_axil_in(target).bvalid = '1' then
                                axi_out_r.bresp <= bar_m_axil_in(target).bresp;
                                state <= RESPOND;
                            end if;
                        end if;

                    when RESPOND =>
                        if is_read then
                            axi_out_r.rvalid <= '1';
                            if target = G_NUM_BARS then
                                axi_out_r.rdata <= (others => '1');
                                axi_out_r.rresp <= AXIL_RESP_DECERR;
                            end if;
                            if s_axi_in.rready = '1' then
                                state <= IDLE;
                            end if;
                        else
                            axi_out_r.bvalid <= '1';
                            if target = G_NUM_BARS then
                                axi_out_r.bresp <= AXIL_RESP_DECERR;
                            end if;
                            if s_axi_in.bready = '1' then
                                state <= IDLE;
                            end if;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: pci_subsystem.vhd
-- Standard: VHDL-2008
-- PCI Subsystem Wrapper
--
-- Encapsulates all PCI-related components for integration into soc_infra:
--   - pcie_root_complex (ECAM + BAR routing)
--   - gpu_top (GPU with DMA)
--   - usb_top (xHCI controller with DMA)
--
-- This module bridges the AXI4 crossbar (128-bit, 64-bit addr) to the
-- AXI4-Lite peripherals, and exports DMA and MSI interfaces.
--
-- Memory Map (handled by pcie_root_complex):
--   0x8000_0000 - 0x8000_FFFF : GPU BAR0 (64KB)
--   0x8020_0000 - 0x8020_FFFF : Eth BAR0 (64KB, registers)
--   0x8021_0000 - 0x8021_FFFF : Eth BAR2 (64KB, mailbox)
--   0x8100_0000 - 0x810F_FFFF : xHCI BAR0 (1MB)
--   0x9000_0000 - 0x900F_FFFF : ECAM config space (1MB)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.axi4lite_pkg.all;
-- GPU DMA now uses unified axi4_pkg (same 64-bit address, 128-bit data)

entity pci_subsystem is
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- AXI4 slave (from crossbar S3, CPU access to ECAM+BARs)
        -- Note: Converted internally to AXI4-Lite for pcie_root_complex
        s_axi_in  : in  axi4_m2s_t;
        s_axi_out : out axi4_s2m_t;

        -- GPU DMA master (to crossbar, accesses DRAM)
        gpu_dma_out : out axi4_m2s_t;
        gpu_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;

        -- USB UPP DMA master (to crossbar, TRB/event traffic)
        usb_upp_dma_out : out axi4_m2s_t;
        usb_upp_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;

        -- USB Shovel DMA master (to crossbar, bulk data)
        usb_shv_dma_out : out axi4_m2s_t;
        usb_shv_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;

        -- Ethernet DMA master (to crossbar, descriptor/packet traffic)
        eth_dma_out : out axi4_m2s_t;
        eth_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;

        -- MSI AXI-Lite masters (to IRQ controller for interrupt delivery)
        gpu_msi_out  : out axi4lite_master_out_t;
        gpu_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
        usb_msi_out  : out axi4lite_master_out_t;
        usb_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
        eth_msi_out  : out axi4lite_master_out_t;
        eth_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

        -- Legacy IRQ outputs (for non-MSI mode)
        gpu_irq : out std_logic;
        usb_irq : out std_logic;
        eth_irq : out std_logic;

        -- PCI CF8/CFC AXI-Lite master (I/O port config access to ECAM)
        cfg_io_axil_in  : in  axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
        cfg_io_axil_out : out axi4lite_slave_out_t
    );
end entity pci_subsystem;

architecture rtl of pci_subsystem is

    -- Internal reset (active high for components that expect it)
    signal rst : std_logic;

    ---------------------------------------------------------------------------
    -- AXI4 to AXI4-Lite Conversion (for pcie_root_complex)
    ---------------------------------------------------------------------------
    signal pcie_axil_out : axi4lite_master_out_t;
    signal pcie_axil_in  : axi4lite_slave_out_t;

    ---------------------------------------------------------------------------
    -- AXI-Lite Arbiter (MMIO crossbar + CF8/CFC → pcie_root_complex)
    ---------------------------------------------------------------------------
    signal arb_to_rc   : axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
    signal rc_to_arb   : axi4lite_slave_out_t;
    signal cfg_io_rsp_r : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    type arb_state_t is (ARB_IDLE,
                         ARB_XBAR_RD, ARB_XBAR_WR, ARB_XBAR_WR_DATA,
                         ARB_CFGIO_RD, ARB_CFGIO_WR_DATA,
                         ARB_WAIT_RD_RESP, ARB_WAIT_WR_RESP);
    signal arb_state : arb_state_t := ARB_IDLE;
    signal arb_src   : std_logic := '0';  -- '0'=xbar, '1'=cfgio

    ---------------------------------------------------------------------------
    -- PCIe Root Complex to GPU interface
    ---------------------------------------------------------------------------
    signal gpu_cfg_axi_out : axi4lite_master_out_t;
    signal gpu_cfg_axi_in  : axi4lite_master_in_t;

    -- GPU config passthrough (ECAM decoder → gpu_top embedded pci_gpu_cfg)
    signal gpu_cfg_addr_s    : std_logic_vector(7 downto 0);
    signal gpu_cfg_wdata_s   : std_logic_vector(31 downto 0);
    signal gpu_cfg_wen_s     : std_logic;
    signal gpu_cfg_be_s      : std_logic_vector(3 downto 0);
    signal gpu_cfg_rdata_s   : std_logic_vector(31 downto 0);
    signal gpu_cfg_ren_s     : std_logic;

    -- GPU BAR0 feedback (from gpu_top's embedded pci_gpu_cfg)
    signal gpu_bar0_base_s     : std_logic_vector(63 downto 0);
    signal gpu_bar0_enabled_s  : std_logic;
    signal gpu_bus_master_s    : std_logic;

    ---------------------------------------------------------------------------
    -- PCIe Root Complex to xHCI interface
    ---------------------------------------------------------------------------
    signal xhci_cfg_axi_out : axi4lite_master_out_t;
    signal xhci_cfg_axi_in  : axi4lite_master_in_t;
    signal xhci_bar0_base   : std_logic_vector(31 downto 0);
    signal xhci_cmd_mem_en  : std_logic;

    ---------------------------------------------------------------------------
    -- BAR routing (parameterized: 0=GPU, 1=xHCI, 2=ETH BAR0, 3=ETH BAR2)
    ---------------------------------------------------------------------------
    signal bar_info_s        : bar_info_array_t(0 to 3);
    signal bar_m_axil_out_s  : axi4lite_master_out_array_t(0 to 3);
    signal eth_bar0_axil_rsp : axi4lite_slave_out_t;
    signal eth_bar2_axil_rsp : axi4lite_slave_out_t;

    ---------------------------------------------------------------------------
    -- GPU AXI4 64-bit DMA interface
    ---------------------------------------------------------------------------
    signal gpu_axi_m_out : axi4_m2s_t;
    signal gpu_axi_m_in  : axi4_s2m_t;

    -- (USB DMA flat signals removed: usb_top now uses axi4_m2s_t/axi4_s2m_t records)

    ---------------------------------------------------------------------------
    -- USB FIFO interface (stub - not connected externally for now)
    ---------------------------------------------------------------------------
    signal usb_fifo_rd_en    : std_logic;
    signal usb_fifo_rd_data  : std_logic_vector(127 downto 0) := (others => '0');
    signal usb_fifo_rd_empty : std_logic := '1';
    signal usb_fifo_wr_en    : std_logic;
    signal usb_fifo_wr_data  : std_logic_vector(127 downto 0);
    signal usb_fifo_wr_full  : std_logic := '0';

    ---------------------------------------------------------------------------
    -- USB PIPE interface (stub - not connected externally for now)
    ---------------------------------------------------------------------------
    signal pipe_tx_data  : std_logic_vector(31 downto 0);
    signal pipe_tx_datak : std_logic_vector(3 downto 0);
    signal pipe_tx_valid : std_logic;
    signal pipe_tx_ready : std_logic := '1';
    signal pipe_rx_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal pipe_rx_datak : std_logic_vector(3 downto 0) := (others => '0');
    signal pipe_rx_valid : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Ethernet config passthrough (ECAM decoder → eth_top embedded pci_eth_cfg)
    ---------------------------------------------------------------------------
    signal eth_cfg_addr_s    : std_logic_vector(7 downto 0);
    signal eth_cfg_wdata_s   : std_logic_vector(31 downto 0);
    signal eth_cfg_wen_s     : std_logic;
    signal eth_cfg_be_s      : std_logic_vector(3 downto 0);
    signal eth_cfg_rdata_s   : std_logic_vector(31 downto 0);
    signal eth_cfg_ren_s     : std_logic;

    -- Ethernet BAR0 flat register bus
    signal eth_bar0_addr_s   : std_logic_vector(15 downto 0);
    signal eth_bar0_wdata_s  : std_logic_vector(31 downto 0);
    signal eth_bar0_wen_s    : std_logic;
    signal eth_bar0_ren_s    : std_logic;
    signal eth_bar0_rdata_s  : std_logic_vector(31 downto 0);

    -- Ethernet BAR2 flat register bus
    signal eth_bar2_addr_s   : std_logic_vector(15 downto 0);
    signal eth_bar2_wdata_s  : std_logic_vector(31 downto 0);
    signal eth_bar2_wen_s    : std_logic;
    signal eth_bar2_ren_s    : std_logic;
    signal eth_bar2_rdata_s  : std_logic_vector(31 downto 0);

    -- Ethernet BAR feedback
    signal eth_bar0_base_s     : std_logic_vector(63 downto 0);
    signal eth_bar0_enabled_s  : std_logic;
    signal eth_bar2_base_s     : std_logic_vector(63 downto 0);
    signal eth_bar2_enabled_s  : std_logic;

    -- (ETH DMA/MSI flat signals removed: eth_top now uses axi4_m2s_t/axi4_s2m_t
    --  and axi4lite_master_out_t/axi4lite_master_in_t records)

begin

    rst <= not rst_n;

    ---------------------------------------------------------------------------
    -- AXI4 (128-bit) to AXI4-Lite (32-bit) Converter
    ---------------------------------------------------------------------------
    u_axi4_to_axilite : entity work.axi4_to_axilite
        port map (
            clk      => clk,
            rst_n    => rst_n,
            axi4_in  => s_axi_in,
            axi4_out => s_axi_out,
            axil_out => pcie_axil_out,
            axil_in  => pcie_axil_in
        );

    ---------------------------------------------------------------------------
    -- AXI-Lite Arbiter: Merges MMIO (xbar) + CF8/CFC paths to root complex
    ---------------------------------------------------------------------------
    cfg_io_axil_out <= cfg_io_rsp_r;

    arb_proc : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                arb_state   <= ARB_IDLE;
                arb_to_rc   <= AXIL_MASTER_OUT_INIT;
                pcie_axil_in <= AXIL_SLAVE_OUT_INIT;
                cfg_io_rsp_r <= AXIL_SLAVE_OUT_INIT;
                arb_src     <= '0';
            else
                -- Default: clear one-shot handshakes
                pcie_axil_in.arready <= '0';
                pcie_axil_in.awready <= '0';
                pcie_axil_in.wready  <= '0';
                pcie_axil_in.rvalid  <= '0';
                pcie_axil_in.bvalid  <= '0';
                cfg_io_rsp_r.arready <= '0';
                cfg_io_rsp_r.awready <= '0';
                cfg_io_rsp_r.wready  <= '0';
                cfg_io_rsp_r.rvalid  <= '0';
                cfg_io_rsp_r.bvalid  <= '0';

                case arb_state is
                    when ARB_IDLE =>
                        arb_to_rc <= AXIL_MASTER_OUT_INIT;
                        -- MMIO (xbar) has priority
                        if pcie_axil_out.arvalid = '1' then
                            arb_src <= '0';
                            pcie_axil_in.arready <= '1';
                            arb_to_rc.araddr  <= pcie_axil_out.araddr;
                            arb_to_rc.arprot  <= pcie_axil_out.arprot;
                            arb_to_rc.arvalid <= '1';
                            arb_state <= ARB_XBAR_RD;
                        elsif pcie_axil_out.awvalid = '1' then
                            arb_src <= '0';
                            pcie_axil_in.awready <= '1';
                            arb_to_rc.awaddr  <= pcie_axil_out.awaddr;
                            arb_to_rc.awprot  <= pcie_axil_out.awprot;
                            arb_to_rc.awvalid <= '1';
                            arb_state <= ARB_XBAR_WR;
                        elsif cfg_io_axil_in.arvalid = '1' then
                            arb_src <= '1';
                            cfg_io_rsp_r.arready <= '1';
                            arb_to_rc.araddr  <= cfg_io_axil_in.araddr;
                            arb_to_rc.arprot  <= cfg_io_axil_in.arprot;
                            arb_to_rc.arvalid <= '1';
                            arb_state <= ARB_CFGIO_RD;
                        elsif cfg_io_axil_in.awvalid = '1' and cfg_io_axil_in.wvalid = '1' then
                            arb_src <= '1';
                            cfg_io_rsp_r.awready <= '1';
                            cfg_io_rsp_r.wready  <= '1';
                            arb_to_rc.awaddr  <= cfg_io_axil_in.awaddr;
                            arb_to_rc.awprot  <= cfg_io_axil_in.awprot;
                            arb_to_rc.awvalid <= '1';
                            arb_to_rc.wdata   <= cfg_io_axil_in.wdata;
                            arb_to_rc.wstrb   <= cfg_io_axil_in.wstrb;
                            arb_to_rc.wvalid  <= '1';
                            arb_state <= ARB_CFGIO_WR_DATA;
                        end if;

                    -- XBAR read: wait for RC to accept arvalid
                    when ARB_XBAR_RD =>
                        if rc_to_arb.arready = '1' then
                            arb_to_rc.arvalid <= '0';
                            arb_to_rc.rready  <= '1';
                            arb_state <= ARB_WAIT_RD_RESP;
                        end if;

                    -- XBAR write: wait for wdata from xbar converter
                    when ARB_XBAR_WR =>
                        if pcie_axil_out.wvalid = '1' then
                            pcie_axil_in.wready <= '1';
                            arb_to_rc.wdata  <= pcie_axil_out.wdata;
                            arb_to_rc.wstrb  <= pcie_axil_out.wstrb;
                            arb_to_rc.wvalid <= '1';
                            arb_state <= ARB_XBAR_WR_DATA;
                        end if;
                        -- Keep awvalid asserted
                        if rc_to_arb.awready = '1' then
                            arb_to_rc.awvalid <= '0';
                        end if;

                    when ARB_XBAR_WR_DATA =>
                        if rc_to_arb.awready = '1' then
                            arb_to_rc.awvalid <= '0';
                        end if;
                        if rc_to_arb.wready = '1' then
                            arb_to_rc.wvalid <= '0';
                        end if;
                        if arb_to_rc.awvalid = '0' and arb_to_rc.wvalid = '0' then
                            arb_to_rc.bready <= '1';
                            arb_state <= ARB_WAIT_WR_RESP;
                        end if;

                    -- CFGIO read: wait for RC to accept
                    when ARB_CFGIO_RD =>
                        if rc_to_arb.arready = '1' then
                            arb_to_rc.arvalid <= '0';
                            arb_to_rc.rready  <= '1';
                            arb_state <= ARB_WAIT_RD_RESP;
                        end if;

                    -- CFGIO write: aw+w already sent
                    when ARB_CFGIO_WR_DATA =>
                        if rc_to_arb.awready = '1' then
                            arb_to_rc.awvalid <= '0';
                        end if;
                        if rc_to_arb.wready = '1' then
                            arb_to_rc.wvalid <= '0';
                        end if;
                        if arb_to_rc.awvalid = '0' and arb_to_rc.wvalid = '0' then
                            arb_to_rc.bready <= '1';
                            arb_state <= ARB_WAIT_WR_RESP;
                        end if;

                    -- Wait for read response from RC
                    when ARB_WAIT_RD_RESP =>
                        arb_to_rc.rready <= '1';
                        if rc_to_arb.rvalid = '1' then
                            arb_to_rc.rready <= '0';
                            if arb_src = '0' then
                                pcie_axil_in.rdata  <= rc_to_arb.rdata;
                                pcie_axil_in.rresp  <= rc_to_arb.rresp;
                                pcie_axil_in.rvalid <= '1';
                            else
                                cfg_io_rsp_r.rdata  <= rc_to_arb.rdata;
                                cfg_io_rsp_r.rresp  <= rc_to_arb.rresp;
                                cfg_io_rsp_r.rvalid <= '1';
                            end if;
                            arb_state <= ARB_IDLE;
                        end if;

                    -- Wait for write response from RC
                    when ARB_WAIT_WR_RESP =>
                        arb_to_rc.bready <= '1';
                        if rc_to_arb.bvalid = '1' then
                            arb_to_rc.bready <= '0';
                            if arb_src = '0' then
                                pcie_axil_in.bresp  <= rc_to_arb.bresp;
                                pcie_axil_in.bvalid <= '1';
                            else
                                cfg_io_rsp_r.bresp  <= rc_to_arb.bresp;
                                cfg_io_rsp_r.bvalid <= '1';
                            end if;
                            arb_state <= ARB_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process arb_proc;

    ---------------------------------------------------------------------------
    -- BAR routing: construct bar_info from device config feedback
    ---------------------------------------------------------------------------
    bar_info_s(0) <= (base => gpu_bar0_base_s(31 downto 0),
                      size => 65536,
                      enabled => gpu_bar0_enabled_s);
    bar_info_s(1) <= (base => xhci_bar0_base,
                      size => 1048576,
                      enabled => xhci_cmd_mem_en);
    bar_info_s(2) <= (base => eth_bar0_base_s(31 downto 0),
                      size => 65536,
                      enabled => eth_bar0_enabled_s);
    bar_info_s(3) <= (base => eth_bar2_base_s(31 downto 0),
                      size => 65536,
                      enabled => eth_bar2_enabled_s);

    -- BAR 0 → GPU (direct AXI-Lite)
    gpu_cfg_axi_out <= bar_m_axil_out_s(0);

    -- BAR 1 → xHCI (direct AXI-Lite)
    xhci_cfg_axi_out <= bar_m_axil_out_s(1);

    ---------------------------------------------------------------------------
    -- PCIe Root Complex (ECAM + parameterized BAR routing)
    ---------------------------------------------------------------------------
    u_pcie_rc : entity work.pcie_root_complex
        generic map (
            ECAM_BASE  => x"90000000",
            G_NUM_BARS => 4
        )
        port map (
            clk   => clk,
            rst   => rst,

            -- CPU access (AXI-Lite from arbiter)
            s_axi_in  => arb_to_rc,
            s_axi_out => rc_to_arb,

            -- BAR routing (parameterized)
            bar_info       => bar_info_s,
            bar_m_axil_out => bar_m_axil_out_s,
            bar_m_axil_in  => (0 => gpu_cfg_axi_in,
                               1 => xhci_cfg_axi_in,
                               2 => eth_bar0_axil_rsp,
                               3 => eth_bar2_axil_rsp),

            -- GPU config passthrough
            gpu_cfg_addr_o    => gpu_cfg_addr_s,
            gpu_cfg_wdata_o   => gpu_cfg_wdata_s,
            gpu_cfg_wen_o     => gpu_cfg_wen_s,
            gpu_cfg_be_o      => gpu_cfg_be_s,
            gpu_cfg_rdata_i   => gpu_cfg_rdata_s,
            gpu_cfg_ren_o     => gpu_cfg_ren_s,

            -- Ethernet config passthrough
            eth_cfg_addr_o    => eth_cfg_addr_s,
            eth_cfg_wdata_o   => eth_cfg_wdata_s,
            eth_cfg_wen_o     => eth_cfg_wen_s,
            eth_cfg_be_o      => eth_cfg_be_s,
            eth_cfg_rdata_i   => eth_cfg_rdata_s,
            eth_cfg_ren_o     => eth_cfg_ren_s,

            -- xHCI config outputs
            xhci_bar0_base  => xhci_bar0_base,
            xhci_cmd_mem_en => xhci_cmd_mem_en
        );

    ---------------------------------------------------------------------------
    -- ETH BAR AXI-Lite → flat register bus adapters
    ---------------------------------------------------------------------------
    u_eth_bar0_adapter : entity work.axil_to_regbus
        generic map (G_ADDR_WIDTH => 16)
        port map (
            clk        => clk,
            rst        => rst,
            s_axil_in  => bar_m_axil_out_s(2),
            s_axil_out => eth_bar0_axil_rsp,
            reg_addr   => eth_bar0_addr_s,
            reg_wdata  => eth_bar0_wdata_s,
            reg_be     => open,
            reg_wen    => eth_bar0_wen_s,
            reg_ren    => eth_bar0_ren_s,
            reg_rdata  => eth_bar0_rdata_s
        );

    u_eth_bar2_adapter : entity work.axil_to_regbus
        generic map (G_ADDR_WIDTH => 16)
        port map (
            clk        => clk,
            rst        => rst,
            s_axil_in  => bar_m_axil_out_s(3),
            s_axil_out => eth_bar2_axil_rsp,
            reg_addr   => eth_bar2_addr_s,
            reg_wdata  => eth_bar2_wdata_s,
            reg_be     => open,
            reg_wen    => eth_bar2_wen_s,
            reg_ren    => eth_bar2_ren_s,
            reg_rdata  => eth_bar2_rdata_s
        );

    ---------------------------------------------------------------------------
    -- GPU Top
    ---------------------------------------------------------------------------
    u_gpu_top : entity work.gpu_top
        port map (
            clk           => clk,
            rst           => rst,

            -- AXI-Lite slave for BAR0 MMIO (from pcie_root_complex)
            s_axi_in      => gpu_cfg_axi_out,
            s_axi_out     => gpu_cfg_axi_in,

            -- AXI4 64-bit DMA master (flat records)
            m_axi_out     => gpu_axi_m_out,
            m_axi_in      => gpu_axi_m_in,

            -- MSI-X AXI-Lite master
            msi_axi_out   => gpu_msi_out,
            msi_axi_in    => gpu_msi_in,

            -- PCIe config passthrough (ECAM → embedded pci_gpu_cfg)
            cfg_addr      => gpu_cfg_addr_s,
            cfg_wdata     => gpu_cfg_wdata_s,
            cfg_wen       => gpu_cfg_wen_s,
            cfg_be        => gpu_cfg_be_s,
            cfg_rdata     => gpu_cfg_rdata_s,
            cfg_ren       => gpu_cfg_ren_s,

            -- BAR0 decode feedback
            bar0_base     => gpu_bar0_base_s,
            bar0_enabled  => gpu_bar0_enabled_s,
            bus_master_en => gpu_bus_master_s,

            -- Legacy IRQ
            irq           => gpu_irq
        );

    -- GPU DMA: direct record passthrough
    gpu_dma_out  <= gpu_axi_m_out;
    gpu_axi_m_in <= gpu_dma_in;

    ---------------------------------------------------------------------------
    -- USB Top (xHCI Controller)
    ---------------------------------------------------------------------------
    u_usb_top : entity work.usb_top
        port map (
            clk => clk,
            rst => rst,

            -- AXI-Lite slave for xHCI MMIO (from pcie_root_complex)
            s_axi_in.awaddr  => xhci_cfg_axi_out.awaddr,
            s_axi_in.awvalid => xhci_cfg_axi_out.awvalid,
            s_axi_in.awprot  => xhci_cfg_axi_out.awprot,
            s_axi_in.wdata   => xhci_cfg_axi_out.wdata,
            s_axi_in.wstrb   => xhci_cfg_axi_out.wstrb,
            s_axi_in.wvalid  => xhci_cfg_axi_out.wvalid,
            s_axi_in.bready  => xhci_cfg_axi_out.bready,
            s_axi_in.araddr  => xhci_cfg_axi_out.araddr,
            s_axi_in.arvalid => xhci_cfg_axi_out.arvalid,
            s_axi_in.arprot  => xhci_cfg_axi_out.arprot,
            s_axi_in.rready  => xhci_cfg_axi_out.rready,

            s_axi_out.awready => xhci_cfg_axi_in.awready,
            s_axi_out.wready  => xhci_cfg_axi_in.wready,
            s_axi_out.bresp   => xhci_cfg_axi_in.bresp,
            s_axi_out.bvalid  => xhci_cfg_axi_in.bvalid,
            s_axi_out.arready => xhci_cfg_axi_in.arready,
            s_axi_out.rdata   => xhci_cfg_axi_in.rdata,
            s_axi_out.rresp   => xhci_cfg_axi_in.rresp,
            s_axi_out.rvalid  => xhci_cfg_axi_in.rvalid,

            -- Core status/debug
            upp_halt      => open,
            upp_dbg_pc    => open,
            upp_dbg_instr => open,

            -- DMA arbiter AXI master (record)
            m_axi_out     => usb_upp_dma_out,
            m_axi_in      => usb_upp_dma_in,

            -- Shovel DMA AXI master (record)
            dma_axi_out   => usb_shv_dma_out,
            dma_axi_in    => usb_shv_dma_in,

            -- USB FIFO (stub)
            usb_fifo_rd_en    => usb_fifo_rd_en,
            usb_fifo_rd_data  => usb_fifo_rd_data,
            usb_fifo_rd_empty => usb_fifo_rd_empty,
            usb_fifo_wr_en    => usb_fifo_wr_en,
            usb_fifo_wr_data  => usb_fifo_wr_data,
            usb_fifo_wr_full  => usb_fifo_wr_full,

            -- PIPE interface (stub)
            pipe_tx_data  => pipe_tx_data,
            pipe_tx_datak => pipe_tx_datak,
            pipe_tx_valid => pipe_tx_valid,
            pipe_tx_ready => pipe_tx_ready,
            pipe_rx_data  => pipe_rx_data,
            pipe_rx_datak => pipe_rx_datak,
            pipe_rx_valid => pipe_rx_valid,

            -- PIPE control (stub)
            pipe_rx_status    => "000",
            pipe_phy_status   => '0',
            pipe_power_down   => open,
            pipe_tx_elec_idle => open,

            -- Status
            link_state    => open,
            interrupt_req => usb_irq,

            -- PCIe command gating
            cmd_bus_master => '1',  -- Always enabled for now

            -- MSI-X configuration
            msix_enable    => '0',  -- TODO: wire from config space
            msix_func_mask => '0',

            -- MSI-X table/PBA MMIO (not wired yet)
            msix_tbl_addr    => (others => '0'),
            msix_tbl_wr_en   => '0',
            msix_tbl_wr_data => (others => '0'),
            msix_tbl_rd_data => open,
            msix_pba_rd_data => open,

            -- MSI-X AXI-Lite master
            msi_axi_out => usb_msi_out,
            msi_axi_in  => usb_msi_in
        );

    ---------------------------------------------------------------------------
    -- Ethernet NIC Top
    ---------------------------------------------------------------------------
    u_eth_top : entity work.eth_top
        generic map (
            G_PHY_TYPE => "RGMII"
        )
        port map (
            clk  => clk,
            rst  => rst,

            -- PCI config passthrough (ECAM → embedded pci_eth_cfg)
            cfg_addr  => eth_cfg_addr_s,
            cfg_wdata => eth_cfg_wdata_s,
            cfg_wen   => eth_cfg_wen_s,
            cfg_ren   => eth_cfg_ren_s,
            cfg_rdata => eth_cfg_rdata_s,

            -- BAR0 register bus (from pcie_root_complex)
            reg_addr  => eth_bar0_addr_s,
            reg_wdata => eth_bar0_wdata_s,
            reg_wen   => eth_bar0_wen_s,
            reg_ren   => eth_bar0_ren_s,
            reg_rdata => eth_bar0_rdata_s,

            -- BAR2 mailbox bus (from pcie_root_complex)
            bar2_addr  => eth_bar2_addr_s,
            bar2_wdata => eth_bar2_wdata_s,
            bar2_wen   => eth_bar2_wen_s,
            bar2_ren   => eth_bar2_ren_s,
            bar2_rdata => eth_bar2_rdata_s,

            -- AXI4 DMA master (record)
            m_axi_out     => eth_dma_out,
            m_axi_in      => eth_dma_in,

            -- MSI-X AXI-Lite master (record)
            msi_axi_out   => eth_msi_out,
            msi_axi_in    => eth_msi_in,

            -- BAR feedback
            bar0_base    => eth_bar0_base_s,
            bar0_enabled => eth_bar0_enabled_s,
            bar2_base    => eth_bar2_base_s,
            bar2_enabled => eth_bar2_enabled_s,

            -- Legacy interrupt
            intx_irq => eth_irq,

            -- RGMII PHY (stub - not connected)
            rgmii_rxc    => '0',
            rgmii_rxd    => "0000",
            rgmii_rx_ctl => '0',
            rgmii_txc    => open,
            rgmii_txd    => open,
            rgmii_tx_ctl => open,

            -- SGMII PHY (stub)
            sgmii_rxp => '0',
            sgmii_txp => open,

            -- MDIO (stub)
            mdc     => open,
            mdio_i  => '0',
            mdio_o  => open,
            mdio_oe => open
        );

end architecture rtl;

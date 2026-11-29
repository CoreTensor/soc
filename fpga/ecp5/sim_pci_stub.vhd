-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- Simulation-only stub for pci_subsystem
-- Provides the entity signature so soc_infra can be analyzed/elaborated
-- with G_ENABLE_PCI=false. No logic — the generate block is inactive.

library ieee;
use ieee.std_logic_1164.all;
use work.axi4_pkg.all;
use work.axi4lite_pkg.all;

entity pci_subsystem is
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;
        s_axi_in  : in  axi4_m2s_t;
        s_axi_out : out axi4_s2m_t;
        gpu_dma_out : out axi4_m2s_t;
        gpu_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;
        usb_upp_dma_out : out axi4_m2s_t;
        usb_upp_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;
        usb_shv_dma_out : out axi4_m2s_t;
        usb_shv_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;
        eth_dma_out : out axi4_m2s_t;
        eth_dma_in  : in  axi4_s2m_t := AXI4_S2M_INIT;
        gpu_msi_out  : out axi4lite_master_out_t;
        gpu_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
        usb_msi_out  : out axi4lite_master_out_t;
        usb_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
        eth_msi_out  : out axi4lite_master_out_t;
        eth_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
        gpu_irq : out std_logic;
        usb_irq : out std_logic;
        eth_irq : out std_logic;
        cfg_io_axil_in  : in  axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
        cfg_io_axil_out : out axi4lite_slave_out_t
    );
end entity pci_subsystem;

architecture stub of pci_subsystem is
begin
    s_axi_out <= AXI4_S2M_INIT;
    gpu_dma_out <= AXI4_M2S_INIT;
    usb_upp_dma_out <= AXI4_M2S_INIT;
    usb_shv_dma_out <= AXI4_M2S_INIT;
    eth_dma_out <= AXI4_M2S_INIT;
    gpu_msi_out <= AXIL_MASTER_OUT_INIT;
    usb_msi_out <= AXIL_MASTER_OUT_INIT;
    eth_msi_out <= AXIL_MASTER_OUT_INIT;
    gpu_irq <= '0';
    usb_irq <= '0';
    eth_irq <= '0';
    cfg_io_axil_out <= AXIL_SLAVE_OUT_INIT;
end architecture stub;

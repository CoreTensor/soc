# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SoC shared components
ifndef SOC_SOURCES_MK
SOC_SOURCES_MK := 1
# Self-locating: paths below are relative to this file's directory,
# so an integration repo can include it from a submodule.
SOC_DIR := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))

SOC_RTL := $(SOC_DIR)/rtl/axi4_bram.vhd \
           $(SOC_DIR)/rtl/ecam_pkg.vhd \
           $(SOC_DIR)/rtl/ecam_decoder.vhd \
           $(SOC_DIR)/rtl/axi4_xbar_pkg.vhd \
           $(SOC_DIR)/rtl/axi4_xbar.vhd \
           $(SOC_DIR)/rtl/lapic.vhd \
           $(SOC_DIR)/rtl/plic.vhd \
           $(SOC_DIR)/rtl/clint.vhd \
           $(SOC_DIR)/rtl/axil_addr_demux.vhd \
           $(SOC_DIR)/rtl/pcie_root_complex.vhd \
           $(SOC_DIR)/rtl/axi4_to_axilite.vhd \
           $(SOC_DIR)/rtl/msi_router.vhd \
           $(SOC_DIR)/rtl/axil_arbiter_2to1.vhd \
           $(SOC_DIR)/rtl/irq_mmio_mux.vhd

# irq_mmio_mux (crossbar -> LAPIC/IOAPIC/HPET MMIO sub-decoder) was
# rtl/pc/irq_mmio_mux.vhd in g6; it needs soc_infra_pkg, so compile
# SOC_INFRA_PKG before SOC_RTL.

# PCI-to-ISA bridge function IDs (used by tb_pci_isa_bridge_cfg)
SOC_PCI_PKGS := $(SOC_DIR)/rtl/pci_isa_bridge_pkg.vhd

# ===========================================================================
# Homogeneous Multi-Core SoC Infrastructure (Phase 2+)
# ===========================================================================

# Shared infrastructure (used by both i686 and RISC-V SoC configs)
SOC_INFRA_PKG := $(SOC_DIR)/rtl/soc_infra_pkg.vhd

SOC_INFRA_RTL := $(SOC_DIR)/rtl/soc_ctrl_ncore.vhd \
                 $(SOC_DIR)/rtl/boot_rom.vhd \
                 $(SOC_DIR)/rtl/pci_subsystem.vhd \
                 $(SOC_DIR)/rtl/soc_infra.vhd

SOC_INFRA_ALL := $(SOC_INFRA_PKG) $(SOC_INFRA_RTL)

# i686 PC platform (pci_cf8cfc stays here; the legacy peripherals are in the pc repository)
I686_SOC_PERIPH := $(SOC_DIR)/rtl/pci_cf8cfc.vhd

# i686 SoC-specific files
I686_SOC_RTL := $(JG86_SOC_RTL) \
                $(SOC_DIR)/rtl/snoop_ctrl.vhd \
                $(I686_SOC_PERIPH) \
                $(SOC_DIR)/rtl/i686_soc_top.vhd

# (The SPIRIT multi-core wrapper moved to the spirit repository.)
endif

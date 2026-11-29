# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SoC integration build and test rules

CT_GROUP := soc

-include $(COMMON)/sources.mk
-include $(PC)/sources.mk
-include $(FLASH)/sources.mk
-include $(JG86)/sources.mk
-include $(ETH)/sources.mk
-include $(USB)/sources.mk
-include $(GPU)/sources.mk
include sources.mk
include tests/skip.mk
include tests/tests.mk

# SoC component unit tests (crossbar, BRAM, LAPIC, CLINT, ECAM, MSI router,
# CF8/CFC, irq_mmio_mux, PCI-ISA bridge config)
SOC_VHDL_ALL := $(COMMON_PKGS) \
               $(SOC_INFRA_PKG) \
               $(PCI_PKGS) $(PCI_RTL) $(SOC_PCI_PKGS) $(SOC_RTL) \
               $(PC_PKGS) $(PC_RTL) \
               $(I686_SOC_PERIPH)

$(eval $(call GROUP_RULES,soc,SOC,tests))

# i686 multi-core SoC integration (jg86 + soc + pc + gpu + usb + eth + flash)
include tests/i686_soc/i686_soc.mk

check: check-soc _check-i686-soc-integ
lint: lint-soc lint-i686-soc

clean: clean-work
	rm -f rtl/boot_code.bin rtl/boot_code.hex

help::
	@echo "soc targets:"
	@echo "  check                SoC unit tests + i686 SoC integration test"
	@echo "  check-soc            SoC component unit tests"
	@echo "  i686-soc-tests       i686 SoC integration testbench"
	@echo "  lint                 Lint SoC components and the full i686 SoC source set"
	@echo "  check-pins           Warn when submodules pin different versions of shared deps"
	@echo ""

.PHONY: check lint clean

# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# i686 Homogeneous SoC integration build and test rules

I686_SOC_VHDL_ALL := $(COMMON_PKGS) $(JG86_PKGS) $(JG86_RTL) \
                     $(SOC_INFRA_PKG) \
                     $(PCI_PKGS) $(PCI_RTL) $(SOC_RTL) \
                     $(PC_PKGS) $(PC_RTL) \
                     $(GPU_PKGS) $(GPU_RTL) \
                     $(USB_PCI_PKGS) $(USB_PKGS) $(USB_RTL) \
                     $(ETH_PKGS) $(ETH_SRCS) \
                     $(FLASH_PKGS) $(FLASH_SRCS) \
                     $(SOC_INFRA_RTL) $(I686_SOC_RTL)

lint-i686-soc: work/i686-soc
	@echo "Linting i686 SoC..."
	@for f in $(I686_SOC_VHDL_ALL); do \
		$(GHDL) -a $(GHDL_STD) --workdir=work/i686-soc $$f || exit 1; \
	done
	@echo "Lint passed."

i686-soc-tests: work/i686-soc
	@echo "======================================"
	@echo "Running i686 SoC tests..."
	@echo "======================================"
	@for f in $(I686_SOC_VHDL_ALL); do \
		$(GHDL) -a $(GHDL_STD) --workdir=work/i686-soc $$f || exit 1; \
	done
	@echo ""
	@echo "--- Testing: i686_soc ---"
	@$(GHDL) -a $(GHDL_STD) --workdir=work/i686-soc tests/i686_soc/vunit/tb_i686_soc.vhd || exit 1
	@$(GHDL) -e $(GHDL_STD) --workdir=work/i686-soc tb_i686_soc || exit 1
	@$(GHDL) -r $(GHDL_STD) --workdir=work/i686-soc tb_i686_soc $(GHDL_SIM) --stop-time=5ms 2>&1 | tee $(LOGDIR)/tb_i686_soc.log
	@if grep -q "TEST FAILED" $(LOGDIR)/tb_i686_soc.log; then \
		echo "--- i686_soc: FAILED ---"; \
		exit 1; \
	fi
	@echo "--- i686_soc: PASSED ---"
	@echo ""
	@echo "======================================"
	@echo "ALL I686 SOC TESTS PASSED"
	@echo "======================================"

_check-i686-soc-integ: work/i686-soc
	@echo ""
	@echo "================================================================"
	@echo "            VALIDATING: i686 Homogeneous SoC (integration)"
	@echo "================================================================"
	@echo ""
	@echo "--- Lint ---"
	@for f in $(I686_SOC_VHDL_ALL); do \
		$(GHDL) -a $(GHDL_STD) --workdir=work/i686-soc $$f || exit 1; \
	done
	@echo "Lint passed."
	@echo ""
	@echo "--- SoC Test ---"
	@$(GHDL) -a $(GHDL_STD) --workdir=work/i686-soc tests/i686_soc/vunit/tb_i686_soc.vhd || exit 1
	@$(GHDL) -e $(GHDL_STD) --workdir=work/i686-soc tb_i686_soc || exit 1
	@$(GHDL) -r $(GHDL_STD) --workdir=work/i686-soc tb_i686_soc $(GHDL_SIM) --stop-time=5ms 2>&1 | tee $(LOGDIR)/tb_i686_soc.log
	@if grep -q "TEST FAILED" $(LOGDIR)/tb_i686_soc.log; then \
		echo "--- i686_soc: FAILED ---"; \
		exit 1; \
	fi
	@echo "--- i686_soc: PASSED ---"

# jg86's decode/microcode ROMs are generated (gitignored inside jg86);
# create them in the jg86 checkout before compiling the SoC.
JG86_GEN := $(JG86_DIR)/rtl/decode_rom.vhd $(JG86_DIR)/rtl/uop_rom.vhd \
            $(JG86_DIR)/rtl/fpu_ucode_pkg.vhd $(JG86_DIR)/rtl/fpu_ucode_rom.vhd

$(JG86_DIR)/rtl/decode_rom.vhd $(JG86_DIR)/rtl/uop_rom.vhd: $(JG86_DIR)/rtl/isadata.toml $(JG86_DIR)/tools/gen_isa_rom.py
	python3 $(JG86_DIR)/tools/gen_isa_rom.py $< $(JG86_DIR)/rtl/decode_rom.vhd $(JG86_DIR)/rtl/uop_rom.vhd

$(JG86_DIR)/rtl/fpu_ucode_pkg.vhd $(JG86_DIR)/rtl/fpu_ucode_rom.vhd: $(wildcard $(JG86_DIR)/tools/fpu_ucode/*.py)
	python3 $(JG86_DIR)/tools/fpu_ucode/cli.py gen -o $(JG86_DIR)/rtl/ --builtin

# Boot ROM image for tb_i686_soc: real-mode boot code assembled with nasm,
# converted to one 128-bit word per line (the format boot_rom reads).
I686_BOOT_HEX := work/boot/boot_code.hex

$(I686_BOOT_HEX): rtl/boot_code.asm tools/asm2hex.py
	@mkdir -p $(dir $@)
	nasm -f bin -o $(@:.hex=.bin) $<
	python3 tools/asm2hex.py $(@:.hex=.bin) $@

lint-i686-soc: $(JG86_GEN)
i686-soc-tests _check-i686-soc-integ: $(JG86_GEN) $(I686_BOOT_HEX)

# g6's check-i686-soc also ran every core's own checks; those now run in
# each core's repository.
check-i686-soc: check-soc _check-i686-soc-integ

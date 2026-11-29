# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# soc — SoC integration: i686 multi-core SoC, PCIe root complex, interconnect.  See README.md.
# Project rules: soc.mk; shared rules: rtl-build/mk.
# Dependencies default to the pinned submodules; override any of them
# with a live checkout, e.g. make check RTL_BUILD=../rtl-build
RTL_BUILD ?= rtl-build
COMMON    ?= common
PC        ?= pc
FLASH     ?= flash
JG86      ?= jg86
ETH       ?= eth
USB       ?= usb
GPU       ?= gpu
CT_DEPS   := RTL_BUILD COMMON PC FLASH JG86 ETH USB GPU
ifeq ($(wildcard $(RTL_BUILD)/mk/core.mk),)
.DEFAULT_GOAL := help
setup: ; git submodule update --init
.DEFAULT: ; @echo "rtl-build not found at '$(RTL_BUILD)': run 'make setup' or pass RTL_BUILD=<dir>"; exit 1
else
include $(RTL_BUILD)/mk/core.mk
include soc.mk
endif

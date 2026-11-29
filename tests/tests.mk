# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SOC test discovery
# Auto-discover SOC tests from tests/vunit/

SOC_TESTS_ALL := $(patsubst tests/vunit/tb_%.vhd,%,$(wildcard tests/vunit/tb_*.vhd))
SOC_TESTS_ENABLED := $(filter-out $(BROKEN_SOC) $(QUIRKS_SOC),$(SOC_TESTS_ALL))

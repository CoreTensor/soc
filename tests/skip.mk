# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SOC tests - Skip Lists
#
# BROKEN  = RTL bugs (should be fixed)
# QUIRKS  = Intentionally skipped (tool mismatch, spec ambiguity, etc.)

BROKEN_SOC :=

# soc_top requires full i686 compilation
# Run separately with: make check-i686-soc
QUIRKS_SOC := soc_top

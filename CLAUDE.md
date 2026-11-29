<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# CLAUDE.md

## Project Overview

soc: SoC integration — shared multi-core infrastructure (AXI4 crossbar,
boot ROM, SoC control, snoop broadcast, LAPIC/PLIC/CLINT, PCIe root complex
and device subsystem) and the i686 multi-core SoC. See README.md.

**Language constraint:** VHDL-2008 only.

## Layout

```
rtl/                 SoC sources
tests/vunit/         component testbenches;  tests/i686_soc/ integration test + rules
sources.mk           compile-order manifest; soc.mk project rules; Makefile thin entry point
rtl-build/ common/ pc/ flash/ jg86/ eth/ usb/ gpu/   pinned submodules (flat)
DESIGN.md            architecture, memory map, block briefs;  ROADMAP.md planned work
```

All dependencies are direct, flat submodules; their own nested submodules
are not used. `make setup` is non-recursive. `make check-pins` warns when a
submodule pins a different version of a shared dependency than this
repository does.

## Build

```bash
make check-soc                    # component unit tests
make i686-soc-tests               # i686 SoC integration (needs nasm for the boot ROM image)
make check                        # both
make check GPU=../gpu JG86=../jg86 RTL_BUILD=../rtl-build   # live dependency checkouts
```

## Policies

- Known bugs are listed in BUGS.md. Record a bug you find but do not fix
  there; the commit that fixes a bug deletes its entry.
- Core bugs are fixed in the core's repository, then the pin is updated here
  (child first, parent second).
- If the test is correct, fix the RTL.
- New files carry the SPDX header (copyright CoreTensor Inc.,
  license CERN-OHL-S-2.0).

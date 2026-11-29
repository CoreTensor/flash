<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-P-2.0
-->

# CLAUDE.md

## Project Overview

flash: generic flash subsystem (block-device controller, QSPI NOR and ONFI
NAND back ends, FTL, AXI4 XIP bridge, SPI NOR simulation model). Consumed by
nvme, soc and spirit. See README.md.

**Language constraint:** VHDL-2008 only.

## Layout

```
rtl/ rtl/onfi/  synthesizable sources (+ qspi_flash_model, simulation only)
tests/vunit/    tb_<module>.vhd testbenches + hex data, skip lists in tests/skip.mk
DESIGN.md       design notes
sources.mk      compile-order manifest (FLASH_PKGS, FLASH_SRCS)
flash.mk        project rules; Makefile: thin entry point
rtl-build/ common/   pinned submodules
```

## Build

```bash
make check                           # lint (--warn-error) + unit tests
make unit-test MODULE=qspi_phy       # one testbench
make check RTL_BUILD=../rtl-build COMMON=../common   # live dependency checkouts
```

Testbenches open hex files by paths relative to the repository root
(`tests/vunit/...`); run make from the repository root.

## Policies

- Known bugs are listed in BUGS.md. Record a bug you find but do not fix
  there; the commit that fixes a bug deletes its entry.
- Keep the subsystem controller-agnostic (no NVMe/eMMC specifics here).
- If the test is correct, fix the RTL. Run `make check` before committing.
- New files carry the SPDX header (copyright CoreTensor Inc.,
  license CERN-OHL-P-2.0).

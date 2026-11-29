# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-P-2.0
#
# Flash tests - Skip Lists
#
# BROKEN  = RTL bugs (should be fixed)
# QUIRKS  = Intentionally skipped (tool mismatch, spec ambiguity, etc.)

BROKEN_FLASH :=

QUIRKS_FLASH :=

# CI_SKIP = too large for a GitHub-hosted runner (16 GB RAM, ~14 GB usable).
# Each of these instantiates qspi_flash_model with G_SIZE_BYTES => 5242880;
# GHDL then needs ~13.9 GB per testbench (measured).  Skipped only when
# CI=true (set by GitHub Actions); local 'make check' runs everything.
# Remove an entry once its model is made smaller.
CI_SKIP_FLASH := flash_ctrl_qspi qspi_backend qspi_phy_write
ifeq ($(CI),true)
QUIRKS_FLASH += $(CI_SKIP_FLASH)
endif

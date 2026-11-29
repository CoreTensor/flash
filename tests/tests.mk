# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-P-2.0
#
# Flash test discovery
# Auto-discover Flash tests from tests/vunit/

FLASH_TESTS_ALL := $(patsubst tests/vunit/tb_%.vhd,%,$(wildcard tests/vunit/tb_*.vhd))
FLASH_TESTS_ENABLED := $(filter-out $(BROKEN_FLASH) $(QUIRKS_FLASH),$(FLASH_TESTS_ALL))

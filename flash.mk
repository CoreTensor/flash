# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-P-2.0
#
# Flash build and test rules

CT_GROUP := flash

-include $(COMMON)/sources.mk
include sources.mk
include tests/skip.mk
include tests/tests.mk

FLASH_VHDL_ALL := $(COMMON_PKGS) $(FLASH_PKGS) $(FLASH_SRCS)

# Generate sequential test data (00-FF) for QSPI testbenches
tests/vunit/qspi_test_data.hex:
	@seq 0 255 | xargs printf '%02X\n' > $@

unit-tests-flash: tests/vunit/qspi_test_data.hex
check-flash: tests/vunit/qspi_test_data.hex

$(eval $(call GROUP_RULES,flash,FLASH,tests))

check: check-flash
lint: lint-flash
analyze: analyze-flash
unit-tests: unit-tests-flash

clean: clean-work

help::
	@echo "flash targets:"
	@echo "  check              Lint (--warn-error) + unit tests"
	@echo "  lint               Lint only"
	@echo "  unit-tests         Unit tests only"
	@echo ""

.PHONY: check lint analyze unit-tests clean

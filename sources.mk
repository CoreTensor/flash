# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-P-2.0
#
# Flash RTL sources
# Generic flash subsystem - used by NVMe, future eMMC controllers, etc.

ifndef FLASH_SOURCES_MK
FLASH_SOURCES_MK := 1
# Self-locating: paths below are relative to this file's directory,
# so an integration repo can include it from a submodule.
FLASH_DIR := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))

FLASH_PKGS := $(FLASH_DIR)/rtl/flash_pkg.vhd \
              $(FLASH_DIR)/rtl/flash_ftl_pkg.vhd \
              $(FLASH_DIR)/rtl/onfi/onfi_pkg.vhd \
              $(FLASH_DIR)/rtl/qspi_pkg.vhd

FLASH_SRCS := $(FLASH_DIR)/rtl/onfi/onfi_phy.vhd \
              $(FLASH_DIR)/rtl/onfi/onfi_backend.vhd \
              $(FLASH_DIR)/rtl/qspi_phy.vhd \
              $(FLASH_DIR)/rtl/qspi_backend.vhd \
              $(FLASH_DIR)/rtl/qspi_xip.vhd \
              $(FLASH_DIR)/rtl/flash_ctrl.vhd \
              $(FLASH_DIR)/rtl/flash_ftl.vhd \
              $(FLASH_DIR)/rtl/qspi_flash_model.vhd
endif

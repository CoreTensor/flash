<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-P-2.0
-->

# RTL Group Architecture Inventory: Flash Subsystem

> Scope: the block-device controller and ONFI NAND path. The QSPI NOR
> blocks (`qspi_*`) and the FTL are summarized in the top-level README.md.

## A) RTL Group Overview

- **Group root:** `rtl/`
- **Top-level entity:** `flash_ctrl` (`rtl/flash_ctrl.vhd`)
- **Included shared RTL:**
  - `common/rtl/` -- `safe_numeric_pkg` (metavalue-safe conversions) and `axi4_pkg` (used by `qspi_xip`), via `$(COMMON_PKGS)`.
- **External interfaces:**
  - **Clock/Reset:** Single `clk` + async `rst` (2FF synchronizer inside `flash_ctrl`)
  - **Block device command:** valid/ready handshake, 2-bit opcode, 48-bit LBA, 16-bit count
  - **Block device data:** 128-bit AXI-Stream-style read/write channels (valid/ready)
  - **Block device completion:** 1-cycle pulse with 8-bit status
  - **NAND PHY:** 8-bit async ONFI bus (CE#, WE#, RE#, ALE, CLE, WP#, R/B#, DQ[7:0] with tristate)

## B) Group Block Diagram

```
                        +------------------------------------------+
                        |            flash_ctrl  [flash]           |
  blk_cmd_* ---------->|  +---------+                              |
  blk_wr_*  ---------->|  | LBA     |    [G_PHY_TYPE = PHY_RAM]   |
  blk_rd_*  <----------|  | Range   |--> RAM Array (internal)      |
  blk_cpl_* <----------|  | Check   |                              |
                        |  +---------+   [G_PHY_TYPE = PHY_ONFI]   |
                        |       |                                   |
                        |       v                                   |
                        |  +------------------+                     |
                        |  | onfi_backend     |  [flash/onfi]      |
                        |  |  (cmd translate) |                     |
                        |  +--------+---------+                     |
                        |           |                               |
                        |           v                               |
                        |  +------------------+                     |
                        |  | onfi_phy         |  [flash/onfi]      |
                        |  |  (byte serial,   |                     |
                        |  |   NAND timing)   |                     |
                        |  +--------+---------+                     |
                        |           |                               |
                        +-----------+-------------------------------+
                                    |
                          nand_ce_n, nand_we_n, nand_re_n,
                          nand_ale, nand_cle, nand_wp_n,
                          nand_rb_n, nand_dq_[i/o/t]
                                    |
                                    v
                             [ NAND Flash ]
```

All blocks are project-local (`rtl/`). No shared IP blocks are instantiated.

## C) Major Blocks Table

| Block | Entity | Location | Domain | Interfaces | Notes |
|-------|--------|----------|--------|------------|-------|
| Flash Controller | `flash_ctrl` | `rtl/flash_ctrl.vhd` | `clk`/`rst_sync` | Block device cmd/data/cpl (128b); NAND pins | Top-level; PHY_RAM or PHY_ONFI via generic |
| ONFI Backend | `onfi_backend` | `rtl/onfi/onfi_backend.vhd` | `clk`/`rst` | 4-bit PHY opcodes in, NAND cmds out; 128b data passthrough | Command translation + status mapping |
| ONFI PHY | `onfi_phy` | `rtl/onfi/onfi_phy.vhd` | `clk`/`rst` | 8-bit NAND cmd in; 128b data stream; raw NAND bus | Byte serialization, ONFI timing, R/B# CDC |
| Flash Package | `flash_pkg` | `rtl/flash_pkg.vhd` | -- | -- | Block opcodes, status codes, PHY types |
| ONFI Package | `onfi_pkg` | `rtl/onfi/onfi_pkg.vhd` | -- | -- | NAND commands, timing records (modes 0-5) |

## D) Per-Block Briefs

### flash_ctrl

Top-level flash controller providing a generic block device interface with 128-bit AXI-Stream-style data channels. Accepts READ, WRITE, ERASE, and FLUSH commands with 48-bit LBA addressing. The `G_PHY_TYPE` generic selects between an internal RAM array backend (for simulation) and the ONFI backend (for real NAND hardware). Contains a 2FF async-assert/sync-deassert reset synchronizer. The 13-state FSM handles LBA range validation, multi-page ONFI operations with page-boundary looping (`ST_ONFI_NEXT_PAGE`), and a registered read handshake using the `rd_presenting` pattern (3-cycle-per-word: present, handshake, wait). Completion is a 1-cycle pulse on `blk_cpl_valid`.

### onfi_backend

Bridges the controller's 4-bit PHY opcodes (`PHY_OP_READ_PAGE`, `PHY_OP_PROG_PAGE`, etc.) to 8-bit NAND command bytes (`NAND_CMD_READ1`, `NAND_CMD_PROGRAM1`, etc.). Decomposes 48-bit addresses into ONFI row/column format using `clog2(G_PAGES_PER_BLOCK)` for address decomposition. Sets transfer length based on operation type (page size for read/write, fixed lengths for status/ID). Data path is pure passthrough with no buffering. Maps PHY completion status to `BLK_STATUS_*` codes based on the latched opcode.

### onfi_phy

Low-level ONFI 3.0 async mode PHY implementing the NAND bus protocol. Serializes 128-bit words to/from 8-bit DQ bus using a shift register with `shift_cnt` (0..15). Manages command/address cycle timing per the selected ONFI mode (0-5, controlled by `G_MODE`). R/B# wait uses a two-phase protocol: phase 1 waits for R/B# LOW with timeout (handles fast devices), phase 2 waits for HIGH (device ready) with `2*tBERS` timeout for stuck-busy detection. CDC protection includes a 3FF synchronizer on `nand_rb_n` and qualified capture of `nand_dq_i` gated by `dq_capture_en`. Write data ready (`data_wr_ready`) pulses for exactly 1 cycle at each 16-byte boundary.

### flash_pkg

Controller-agnostic block device package defining opcodes (READ/WRITE/ERASE/FLUSH), status codes (`BLK_STATUS_OK` through `BLK_STATUS_ERR_ABORT`), 4-bit PHY opcodes, the `flash_phy_type_t` enumeration (PHY_ONFI, PHY_EMMC, PHY_RAM), and the `blk_cmd_t`/`blk_cpl_t` record types. Used by both the flash group and the NVMe group (`nvme_media_adapter.vhd`, `nvme_top.vhd`).

### onfi_pkg

ONFI 3.0 protocol constants including NAND command bytes (READ1/READ2, PROGRAM1/PROGRAM2, ERASE1/ERASE2, RESET, READ_STATUS, READ_ID, etc.), status register bit definitions, and timing parameter records for modes 0-5. The `get_onfi_timing()` function returns the appropriate `onfi_timing_t` record. Address helper functions (`get_block_addr`, `get_page_addr`, `make_row_addr`) handle row address decomposition.

## E) Navigation Appendix

### Start Here

| What | File |
|------|------|
| Top-level entity | `rtl/flash_ctrl.vhd` |
| Block device types & opcodes | `rtl/flash_pkg.vhd` |
| ONFI protocol constants & timing | `rtl/onfi/onfi_pkg.vhd` |
| NAND bus command translation | `rtl/onfi/onfi_backend.vhd` |
| NAND bus timing & serialization | `rtl/onfi/onfi_phy.vhd` |

### Build Entrypoints

| What | File |
|------|------|
| Source file list | `sources.mk` |
| Test list | `tests/tests.mk` |
| Build targets | `make lint-flash`, `make flash-tests`, `make check-flash` |

### Testbenches

| Test | File | DUT Config | Tests |
|------|------|------------|-------|
| `flash_ctrl` | `tests/vunit/tb_flash_ctrl.vhd` | PHY_RAM, 4 blocks | 7: write/read/verify, multi-sector, invalid LBA, flush, boundary |
| `onfi_phy` | `tests/vunit/tb_onfi_phy.vhd` | Mode 4 | 6: reset, status, CE# idle, read page, R/B# fast-device, write page |
| `onfi_integration` | `tests/vunit/tb_onfi_integration.vhd` | PHY_ONFI, 4 blocks | 10: single/multi-page, erase, partial-page, back-to-back, backpressure |
| `nvme_flash_e2e` | `nvme/tests/vunit/tb_nvme_flash_e2e.vhd` | nvme_top + PHY_RAM | 9: full NVMe I/O command path (cross-group) |

### Integration Generics

| Generic | Default | Integration Impact |
|---------|---------|-------------------|
| `G_PHY_TYPE` | `PHY_RAM` | PHY_RAM for sim (internal BRAM), PHY_ONFI for hardware (NAND bus active) |
| `G_PAGE_SIZE` | 4096 | Must match NAND device; affects transfer lengths and RAM depth |
| `G_PAGES_PER_BLOCK` | 64 | Affects erase geometry and address decomposition |
| `G_BLOCKS` | 4096 | Total capacity: `G_BLOCKS * 64 * 8` sectors; use small values (4) for sim |
| `G_SECTOR_SIZE` | 512 | Logical sector size; affects LBA-to-page translation |
| `G_ONFI_MODE` | 4 | ONFI async timing mode 0-5; only used with PHY_ONFI |

### External Consumers

| Consumer | File | Dependency |
|----------|------|------------|
| NVMe media adapter | `nvme/rtl/nvme_media_adapter.vhd` | `use work.flash_pkg.all` |
| NVMe top-level | `nvme/rtl/nvme_top.vhd` | `use work.flash_pkg.all`; instantiates `flash_ctrl` |

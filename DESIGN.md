<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-P-2.0
-->

# Flash subsystem design

## A) Overview

- **Source root:** `rtl/` (ONFI blocks in `rtl/onfi/`)
- **Top-level entity:** `flash_ctrl` (`rtl/flash_ctrl.vhd`)
- **Other top-level entities:** `flash_ftl` (block-interface FTL placed
  in front of `flash_ctrl` by the integrator), `qspi_xip` (AXI4 XIP
  bridge, used independently of `flash_ctrl`)
- **Shared RTL:** `common/rtl/` -- `safe_numeric_pkg` (metavalue-safe
  conversions) and `axi4_pkg` (used by `qspi_xip`), via `$(COMMON_PKGS)`.
- **External interfaces of `flash_ctrl`:**
  - **Clock/Reset:** Single `clk` + async `rst` (2FF synchronizer inside `flash_ctrl`)
  - **Block device command:** valid/ready handshake, 2-bit opcode, 48-bit LBA, 16-bit count
  - **Block device data:** 128-bit AXI-Stream-style read/write channels (valid/ready)
  - **Block device completion:** 1-cycle pulse with 8-bit status
  - **NAND PHY:** 8-bit async ONFI bus (CE#, WE#, RE#, ALE, CLE, WP#, R/B#, DQ[7:0] with tristate)
  - **SPI NOR:** SCLK, CS#, IO[3:0] with per-bit tristate

## B) Block Diagram

```
                        +------------------------------------------+
                        |                flash_ctrl                |
  blk_cmd_* ---------->|  +---------+                              |
  blk_wr_*  ---------->|  | LBA     |    [G_PHY_TYPE = PHY_RAM]   |
  blk_rd_*  <----------|  | Range   |--> RAM Array (internal)      |
  blk_cpl_* <----------|  | Check   |                              |
                        |  +---------+                              |
                        |       |   page-level PHY_OP_* handshake   |
                        |       +-------------------+               |
                        |       v                   v               |
                        |  [PHY_ONFI]           [PHY_QSPI]          |
                        |  onfi_backend         qspi_backend        |
                        |       |                   |               |
                        |  onfi_phy             qspi_phy            |
                        +-------+-------------------+---------------+
                                |                   |
                         nand_* (ONFI bus)    spi_sclk, spi_cs_n,
                                |             spi_io_[i/o/t]
                                v                   v
                          [ NAND Flash ]      [ SPI NOR Flash ]

  Standalone:  flash_ftl  (blk_master_t/blk_slave_t on both sides)
               qspi_xip   (AXI4 slave -> qspi_phy, read-only)
```

All blocks are project-local (`rtl/`). No shared IP blocks are instantiated.

## C) Major Blocks Table

| Block | Entity | Location | Interfaces | Notes |
|-------|--------|----------|------------|-------|
| Flash Controller | `flash_ctrl` | `rtl/flash_ctrl.vhd` | Block device cmd/data/cpl (128b); NAND pins; SPI pins | Top-level; PHY_RAM, PHY_ONFI or PHY_QSPI via generic |
| ONFI Backend | `onfi_backend` | `rtl/onfi/onfi_backend.vhd` | 4-bit PHY opcodes in, NAND cmds out; 128b data passthrough | Command translation + status mapping |
| ONFI PHY | `onfi_phy` | `rtl/onfi/onfi_phy.vhd` | 8-bit NAND cmd in; 128b data stream; raw NAND bus | Byte serialization, ONFI timing, R/B# CDC |
| QSPI Backend | `qspi_backend` | `rtl/qspi_backend.vhd` | 4-bit PHY opcodes in; `qspi_phy` requests out | Page ops on SPI NOR; implicit sector erase on program |
| QSPI PHY | `qspi_phy` | `rtl/qspi_phy.vhd` | `qspi_phy_req_t`/`qspi_phy_rsp_t`; SPI pins | SPI mode 0, x1/x2/x4, clock divider |
| XIP Bridge | `qspi_xip` | `rtl/qspi_xip.vhd` | AXI4 slave; SPI pins | Read-only; writes return SLVERR |
| FTL | `flash_ftl` | `rtl/flash_ftl.vhd` | `blk_master_t`/`blk_slave_t` (logical and physical side) | Page map, out-of-place writes, GC |
| SPI NOR model | `qspi_flash_model` | `rtl/qspi_flash_model.vhd` | SPI pins | Simulation only; hex-file initialized |
| Flash Package | `flash_pkg` | `rtl/flash_pkg.vhd` | -- | Block opcodes, status codes, PHY opcodes/types, block-interface records |
| FTL Package | `flash_ftl_pkg` | `rtl/flash_ftl_pkg.vhd` | -- | FTL map/count array types |
| ONFI Package | `onfi_pkg` | `rtl/onfi/onfi_pkg.vhd` | -- | NAND commands, timing records (modes 0-5) |
| QSPI Package | `qspi_pkg` | `rtl/qspi_pkg.vhd` | -- | SPI opcodes, PHY request/response records |

## D) Per-Block Briefs

### flash_ctrl

Top-level flash controller providing a generic block device interface with 128-bit AXI-Stream-style data channels. Accepts READ, WRITE, ERASE, and FLUSH commands with 48-bit LBA addressing. The `G_PHY_TYPE` generic selects an internal RAM array backend (for simulation), the ONFI backend (NAND), or the QSPI backend (SPI NOR). Both media backends share one page-level handshake (`PHY_OP_*` command, 128-bit write/read streams, completion status); the FSM drives the `onfi_phy_*` signals and a generate block bridges them to `qspi_backend` when `G_PHY_TYPE = PHY_QSPI`. Contains a 2FF async-assert/sync-deassert reset synchronizer. The 13-state FSM handles LBA range validation, multi-page media operations with page-boundary looping (`ST_ONFI_NEXT_PAGE`), and a registered read handshake using the `rd_presenting` pattern (3-cycle-per-word: present, handshake, wait). Completion is a 1-cycle pulse on `blk_cpl_valid`.

### onfi_backend

Bridges the controller's 4-bit PHY opcodes (`PHY_OP_READ_PAGE`, `PHY_OP_PROG_PAGE`, etc.) to 8-bit NAND command bytes (`NAND_CMD_READ1`, `NAND_CMD_PROGRAM1`, etc.). Decomposes 48-bit addresses into ONFI row/column format using `clog2(G_PAGES_PER_BLOCK)` for address decomposition. Sets transfer length based on operation type (page size for read/write, fixed lengths for status/ID). Data path is pure passthrough with no buffering. Maps PHY completion status to `BLK_STATUS_*` codes based on the latched opcode.

### onfi_phy

Low-level ONFI 3.0 async mode PHY implementing the NAND bus protocol. Serializes 128-bit words to/from 8-bit DQ bus using a shift register with `shift_cnt` (0..15). Manages command/address cycle timing per the selected ONFI mode (0-5, controlled by `G_MODE`). R/B# wait uses a two-phase protocol: phase 1 waits for R/B# LOW with timeout (handles fast devices), phase 2 waits for HIGH (device ready) with `2*tBERS` timeout for stuck-busy detection. CDC protection includes a 3FF synchronizer on `nand_rb_n` and qualified capture of `nand_dq_i` gated by `dq_capture_en`. Write data ready (`data_wr_ready`) pulses for exactly 1 cycle at each 16-byte boundary.

### qspi_backend

Implements the same page-level PHY opcodes as `onfi_backend` on SPI NOR through `qspi_phy`: READ_PAGE, PROG_PAGE, ERASE_BLK, READ_STATUS, READ_ID, RESET. PROG_PAGE issues an implicit SECTOR_ERASE before the first program, then writes the page in 256-byte PAGE_PROGRAM chunks, each preceded by WRITE_ENABLE and followed by WIP polling. All flash addresses are offset by `G_FLASH_OFFSET` (default 4 MB, above an FPGA bitstream); `G_CLK_DIV` sets the SPI clock.

### qspi_phy

SPI bit-level PHY, mode 0 (CPOL=0, CPHA=0). FSM: IDLE -> CMD -> ADDR -> DUMMY -> DATA_RD/DATA_WR -> CS_DEASSERT. Per-request data width (x1/x2/x4) and 3- or 4-byte addressing; `sclk = clk / (2 * G_CLK_DIV)`.

### qspi_xip

AXI4 slave for execute-in-place: each AXI read drives a `qspi_phy` read (default FAST_READ_QUAD, 8 dummy cycles; command, dummy cycles, address bytes, data width and flash base offset are generics). AXI writes are answered with SLVERR. `dbg_rd_toggle` toggles on each completed read for board-level observation.

### flash_ftl

Page-level flash translation layer with out-of-place writes and garbage collection (`G_RESERVE_BLOCKS` spare blocks). Presents the block interface (`blk_master_t`/`blk_slave_t`) on both its logical and physical sides, so it sits between a block-device client and `flash_ctrl`. ERASE on the logical side invalidates the mapping (TRIM); reads of unmapped LBAs return zeros. In nvme, `nvme_top` places it between `nvme_media_adapter` and `flash_ctrl`.

### qspi_flash_model

Behavioral SPI NOR model for testbenches: READ (0x03), FAST_READ_QUAD (0x6B), FAST_READ_QUAD_4B (0x6C), READ_ID, WRITE_ENABLE/DISABLE, READ/WRITE_STATUS, PAGE_PROGRAM, SECTOR_ERASE. Contents load from `G_HEX_FILE` or start erased (0xFF). It is listed in `FLASH_SRCS` so consumers' testbenches can use it; it is not synthesizable.

### flash_pkg

Controller-agnostic block device package defining opcodes (READ/WRITE/ERASE/FLUSH), status codes (`BLK_STATUS_OK` through `BLK_STATUS_ERR_ABORT`), 4-bit PHY opcodes, the `flash_phy_type_t` enumeration (PHY_ONFI, PHY_EMMC, PHY_QSPI, PHY_RAM; PHY_EMMC has no backend), the `blk_cmd_t`/`blk_cpl_t` and `blk_master_t`/`blk_slave_t` record types, and string helpers for opcodes and status.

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
| SPI NOR backend / PHY | `rtl/qspi_backend.vhd`, `rtl/qspi_phy.vhd` |

### Build Entrypoints

| What | File / target |
|------|------|
| Source file list | `sources.mk` (`FLASH_PKGS`, `FLASH_SRCS`) |
| Test list / skip lists | `tests/tests.mk`, `tests/skip.mk` |
| Build targets | `make lint`, `make check`, `make unit-test MODULE=<tb name without tb_>` |

Testbenches open hex files by paths relative to the repository root
(`tests/vunit/...`); `tests/vunit/qspi_test_data.hex` is generated by
`flash.mk`.

### Testbenches (`tests/vunit/`)

| Test | DUT Config | Coverage |
|------|------------|----------|
| `tb_flash_ctrl` | PHY_RAM, 4 blocks | write/read/verify, multi-sector, invalid LBA, flush, max-LBA boundary |
| `tb_onfi_phy` | `onfi_phy`, mode 4 | reset, status, CE# idle, read page, R/B# fast-device, write page |
| `tb_onfi_integration` | PHY_ONFI, 4 blocks | single/multi-page, erase, partial-page, back-to-back, backpressure |
| `tb_flash_ctrl_qspi` | PHY_QSPI, 4 blocks + `qspi_flash_model` | erase, write, read verify, cross-LBA isolation |
| `tb_qspi_backend` | `qspi_backend` + model | READ_ID, ERASE_BLK, PROG_PAGE 4 KB, READ_PAGE verify |
| `tb_qspi_phy`, `tb_qspi_phy_write` | `qspi_phy` + model | READ_ID, FAST_READ_QUAD, x1 READ; WRITE_ENABLE, SECTOR_ERASE, PAGE_PROGRAM, read-back |
| `tb_qspi_xip`, `tb_qspi_xip_offset` | `qspi_xip` + model | AXI4 reads and ID echo, write rejection; flash base offset, `dbg_rd_toggle` |
| `tb_flash_ftl` | `flash_ftl` over `flash_ctrl` | write/read, overwrite, multi-sector, unwritten read, TRIM, flush |

### Integration Generics (`flash_ctrl`)

| Generic | Default | Integration Impact |
|---------|---------|-------------------|
| `G_PHY_TYPE` | `PHY_RAM` | PHY_RAM for sim (internal BRAM), PHY_ONFI (NAND bus active), PHY_QSPI (SPI bus active) |
| `G_PAGE_SIZE` | 4096 | Must match the device; affects transfer lengths and RAM depth |
| `G_PAGES_PER_BLOCK` | 64 | Affects erase geometry and address decomposition |
| `G_BLOCKS` | 4096 | Total capacity: `G_BLOCKS * G_PAGES_PER_BLOCK * (G_PAGE_SIZE / G_SECTOR_SIZE)` sectors; use small values (4) for sim |
| `G_SECTOR_SIZE` | 512 | Logical sector size; affects LBA-to-page translation |
| `G_ONFI_MODE` | 4 | ONFI async timing mode 0-5; only used with PHY_ONFI |
| `G_QSPI_CLK_DIV` | 6 | SPI clock divider; only used with PHY_QSPI |
| `G_FLASH_OFFSET` | 0x400000 | Byte offset of the block store in SPI NOR; only used with PHY_QSPI |

### External Consumers

| Consumer | Dependency |
|----------|------------|
| nvme (`rtl/nvme_media_adapter.vhd`) | `use work.flash_pkg.all` |
| nvme (`rtl/nvme_top.vhd`) | instantiates `flash_ftl` and `flash_ctrl` |
| soc, spirit | `qspi_xip` boot flash |

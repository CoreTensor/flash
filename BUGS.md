<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-P-2.0
-->

# Known bugs

Open bugs only. The commit that fixes a bug deletes its entry; git history
records the fix.

## onfi_phy page reads pack 15 bytes per 128-bit word

A 32-byte READ1 returns three words (`0000..0E`, `0E0F..1D`, `0E0F..1D`)
in place of two, and a 4 KB page returns about 274 words. Existing tests
use uniform byte patterns and stop counting at 256 words, so they do not
catch it.

**Cause:** `rtl/onfi/onfi_phy.vhd` `ST_DATA_READ` (line 396 on): `shift_cnt`
is incremented at the sample point, so the `shift_cnt = NAND_WORD_BYTES - 1`
test at line 420 fires after the 15th byte. It emits
`data_shift(119 downto 0) & nand_dq_i_sync`, which repeats the 15th byte.
The partial-word flush at completion re-emits the stale `data_shift`.

## flash_ctrl media path duplicates or drops words under backpressure

With PHY_QSPI, a 1-sector read with `blk_rd_ready` low 2 of every 5 cycles
delivers word 0 three times (34 words accepted for 32). With PHY_ONFI
(mode 4), a page write puts host word 0 into bytes 0-31 and drops the
last host word.

**Cause:** `rtl/flash_ctrl.vhd` `ST_ONFI_READ_STREAM` / `ST_ONFI_WRITE_STREAM`
(lines 536-582) register valid/data in one direction (lines 538, 562) and
ready in the other (lines 540, 564), so the two sides never see the same
handshake. On ONFI writes, `rtl/onfi/onfi_phy.vhd` line 446 also captures
`data_wr` whenever `shift_cnt = 0` and `data_wr_valid = '1'`, without
waiting for a ready handshake. On ONFI reads, `onfi_phy` ignores
`data_rd_ready` completely (it is never read), so a word is lost whenever
the consumer is not ready in its single valid cycle.

## flash_ctrl media path ignores the sector offset within a page

On PHY_ONFI/PHY_QSPI, LBA 9 and LBA 8 (8 sectors per page) both address
the start of page 1. A write to a non-page-aligned LBA overwrites the
start of the page. ERASE ignores `count` and erases the whole erase unit
that holds `lba`: an ONFI block, or one 4 KB sector on QSPI.

**Cause:** `rtl/flash_ctrl.vhd` lines 400, 410 and 592 compute
`page_addr := lba(23 downto 0) / SECTORS_PER_PAGE` and send only the page
number to the backend, which always transfers from column 0.

## flash_ftl handles only the first logical page of a command

Writing 16 sectors at LBA 64 (2 pages), then 8 sectors at LBA 200, then
reading LBA 72 returns zeros: the second page was never mapped.

**Cause:** `rtl/flash_ftl.vhd` `FTL_WRITE_ALLOC` (line 341) maps only
`lat_lba / SECTORS_PER_PAGE`, but `FTL_WRITE_ISSUE` (lines 371-376) sends
all `sectors_total` sectors starting at that physical page. The data spills
into following physical pages that are later handed to other LBAs.
`FTL_READ_LOOKUP` / `FTL_READ_ISSUE` (lines 268-303) likewise look up only
the first page and read the rest from consecutive physical pages.

## flash_ftl sub-page writes lose the other sectors of the page

Write LBA 0 (0xAA), write LBA 1 (0xBB), read LBA 0: the read returns 0xBB.

**Cause:** `rtl/flash_ftl.vhd` `FTL_WRITE_ALLOC` remaps the whole logical
page to a fresh physical page without a read-modify-write, and
`FTL_WRITE_ISSUE` / `FTL_READ_ISSUE` (lines 372, 299) address
`cur_phy_page * SECTORS_PER_PAGE`, dropping the sector offset.

## flash_ftl free-page accounting ignores overwrites

**Cause:** `rtl/flash_ftl.vhd` line 352 decrements `free_pages` only when the
logical page was unmapped, but every write consumes a physical page at
`next_free_ptr`. That pointer wraps to 0 (lines 363, 476) whether or not
the target pages were erased or still hold valid data. Repeatedly
overwriting one LBA never triggers GC, and after `TOTAL_PAGES` writes it
programs over live pages of other LBAs. `FTL_GC_SELECT` (line 455) can
also pick a never-written block (valid count 0), erase it and add
`G_PAGES_PER_BLOCK` to `free_pages` again (line 597).

## onfi_phy rejects READ_ID

`PHY_OP_READ_ID` on the ONFI backend completes with `BLK_STATUS_ERR_MEDIA`.

**Cause:** `rtl/onfi/onfi_phy.vhd` `ST_CMD1` (lines 227-250) dispatches only
RESET, READ_STATUS, READ1, PROGRAM1 and ERASE1. `NAND_CMD_READ_ID` falls
into the unknown-opcode branch, which sets `fail = '1'`.

## ONFI modes 1-3 run with mode 4 timing

**Cause:** `rtl/onfi/onfi_pkg.vhd` line 174 returns `ONFI_MODE4_TIMING` for
modes 1, 2 and 3. Mode 4 timing is faster than those modes allow, so
`G_ONFI_MODE` 1-3 violates the device timing.

## qspi_xip can drop the write response

**Cause:** `rtl/qspi_xip.vhd` `WR_ST_RESP` (lines 238-245) checks
`axi_in.bready` in its first cycle, while `bvalid` is still '0'. If `bready`
is already high, the FSM returns to `WR_ST_IDLE`, which clears `bvalid`
after one cycle. A master that lowers `bready` in that cycle (legal in
AXI) never sees the response.

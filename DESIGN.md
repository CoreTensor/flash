<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-P-2.0
-->

# Flash subsystem design

The block and boot paths solve different interface problems. Block clients
submit LBAs and consume status, with an optional logical-to-physical
translation layer. An XIP client issues memory reads and receives one
aligned data beat from a separate bridge. Both NOR paths use the QSPI PHY
but instantiate their own control logic.

```mermaid
flowchart TB
    CLIENT["Storage client"] <--> FTL["Optional page mapping"]
    FTL <--> CTRL["Block controller"]
    CTRL <--> RAM["RAM model"]
    CTRL <--> NANDPATH["ONFI backend and PHY"]
    CTRL <--> NORPATH["NOR backend and QSPI PHY"]
    NANDPATH <--> NAND["Parallel NAND"]
    NORPATH <--> NOR["SPI NOR"]
    HOST["Boot AXI fabric"] <--> XIP["XIP bridge and QSPI PHY"]
    XIP <--> BOOT["SPI NOR"]
```

## Block transaction contract

[flash_pkg](rtl/flash_pkg.vhd) defines the logical block command and
response records. The initiator presents a two-bit operation, 48-bit LBA
and 16-bit zero-based count and holds them until command ready. The data
channels use 128-bit valid/ready beats. The device returns a one-cycle
completion pulse with an eight-bit status. The block controller accepts
a new request after the active operation completes.

| Unit | Role |
| --- | --- |
| Sector | Host LBA unit, configured by `G_SECTOR_SIZE`. |
| Page | Program/read unit for media backends, configured by `G_PAGE_SIZE`. |
| Erase block | `G_PAGES_PER_BLOCK` pages at the controller boundary. NOR issues a 4 KiB sector erase. |
| Capacity | `G_BLOCKS * G_PAGES_PER_BLOCK * (G_PAGE_SIZE / G_SECTOR_SIZE)` sectors. The range check uses `lba + count + 1`. |

The media paths derive a 24-bit row from LBA and sectors per page and
transfer full pages. The sector offset within a page is currently lost.
An erase targets the block containing the starting page. The controller
returns immediate success for flush. The RAM backend indexes its internal
array by sector and acknowledges erase without modifying the array.
See [block controller](rtl/flash_ctrl.vhd) and [known defects](BUGS.md).

## Physical media

| Backend | Command and timing behavior |
| --- | --- |
| ONFI NAND | The backend translates logical page operations to NAND command bytes. The mode-timed PHY presents two column and three row address bytes, serializes data on DQ[7:0], and synchronizes R/B#. It first waits for busy with a short timeout for fast devices, then waits for ready with a stuck-busy timeout. |
| QSPI NOR | The backend issues x1 FAST_READ and uses a 4 KiB erase before programming a page in up-to-256-byte chunks. It issues WRITE_ENABLE before programming and polls WIP. The address is the configured flash offset plus the low 16 row bits times page size. |
| QSPI PHY | SPI mode 0 with x1/x2/x4 reads, x1 writes and per-request address and dummy-cycle configuration. `SCLK = clk / (2 * G_CLK_DIV)`. |
| RAM | Internal data array and no external media pins. It permits functional block and FTL tests without media timing. |

ONFI read words are pulses and the PHY ignores read-ready. The known
media handshake and packing defects are important when the recipient
can stall. READ_ID is decoded by the backend but rejected by the PHY.
The raw NAND interface exposes control and split DQ input/output/tristate.
NOR similarly exposes split IO[3:0], SCLK and chip select. The block
controller uses an asynchronous-assert, synchronous-release reset.
See [ONFI PHY](rtl/onfi/onfi_phy.vhd), [NOR backend](rtl/qspi_backend.vhd),
and [QSPI PHY](rtl/qspi_phy.vhd).

## Translation and persistence

Place [flash_ftl](rtl/flash_ftl.vhd) between the client and the controller
when the client needs logical page mapping. A write allocates a new page
and replaces the map entry for the old one. Reads of unmapped pages
return zeros; ERASE on the logical side invalidates mappings. Garbage
collection runs at the reserve threshold of `G_RESERVE_BLOCKS *
G_PAGES_PER_BLOCK` free pages and chooses the block with the fewest
valid pages, relocating live pages before erase.

The metadata lives in RTL memory. The current design has no on-media
metadata or power-loss reconstruction. Current READ/WRITE mapping covers
only the starting logical page of a command, and sub-page writes can
lose the other sectors. Free-page accounting on overwrite is also
incomplete. These constraints are independent of the downstream
controller's own page-addressing defects. See [BUGS.md](BUGS.md).

## Execute in place

[qspi_xip](rtl/qspi_xip.vhd) bypasses the block and FTL paths. On a read,
it aligns the host address to 16 bytes, adds the configured flash offset,
and issues a PHY operation. Defaults are three-byte addressing,
FAST_READ_QUAD, eight dummy cycles and a divider of two. The AXI response
has one beat with RLAST asserted. Integrators must keep requests
single-beat. Writes are rejected with SLVERR, with a known response-hold
defect under backpressure.

The Spirit FPGA boot path and optional SoC XIP path use this block.
If a platform combines boot and block functions on one physical NOR,
it must arrange pin ownership and ensure writable regions exclude the
boot image.

## Verification and integration

`make check` exercises ten GHDL testbenches, including
[QSPI block I/O](tests/vunit/tb_flash_ctrl_qspi.vhd),
[ONFI integration](tests/vunit/tb_onfi_integration.vhd), and
[FTL remapping](tests/vunit/tb_flash_ftl.vhd). The SPI NOR model starts
erased or loads a hex image. The downstream NVMe ECP5 harness exercises
NOR with one 4 KiB LBA per flash sector and page. That geometry leaves
partial-page behavior outside the harness coverage.

[sources.mk](sources.mk) exports `FLASH_PKGS` and `FLASH_SRCS`.
The block controller is in [flash_ctrl](rtl/flash_ctrl.vhd), and the two
external consumers of its interface are the integrator-supplied block
client and the optional FTL.

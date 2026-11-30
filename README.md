<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-P-2.0
-->

# Flash media controller and execute-in-place bridge

This repository supplies two ways to use flash in the CoreTensor
open-source PC. Storage controllers such as NVMe can issue block commands
to RAM, SPI NOR or parallel NAND, optionally through a flash translation
layer (FTL). A boot fabric can instead map SPI NOR into its read address
space for execute in place (XIP).

```mermaid
flowchart TB
    subgraph BLOCK["Storage path"]
    direction LR
    CLIENT["Block client"] --> FTL["Optional FTL"] --> CTRL["Block controller"]
    CTRL --> MEDIA["RAM, QSPI NOR or ONFI NAND"]
    end
    subgraph XIP["Boot path"]
    direction LR
    CPU["AXI4 reader"] --> BRIDGE["XIP bridge"] --> NOR["SPI NOR"]
    end
    BLOCK ~~~ XIP
```

| Feature | Current RTL |
| --- | --- |
| Block interface | Read, write, erase and flush commands with 48-bit LBA, 128-bit data streams and completion status. |
| Media selection | RAM for simulation, SPI NOR or asynchronous ONFI NAND. The integrator selects geometry and supplies the media I/O buffers. |
| Logical mapping | Optional page mapping, out-of-place writes, trim and garbage collection. Mapping is volatile. |
| Mapped boot reads | Separate AXI4 slave issues one 16-byte read at a time via the QSPI PHY. |

The media and translation paths have known partial-page, cross-page and
backpressure defects. [BUGS.md](BUGS.md) identifies the affected geometry
and handshakes.

## Build and verify

```sh
git clone https://github.com/CoreTensor/flash.git
cd flash
make setup
make check
make unit-test MODULE=qspi_xip
```

The ten GHDL benches cover block controller, FTL, ONFI, QSPI and XIP
behavior with modeled media. Hardware integrations include the board SPI
NOR in downstream NVMe and Spirit harnesses. See [DESIGN.md](DESIGN.md)
for the boundary between those tests and general-purpose storage.

See [DESIGN.md](DESIGN.md) for integration and implementation details and [CONTRIBUTING.md](CONTRIBUTING.md) for the development workflow.

## License

Copyright 2026 CoreTensor Inc.

This source describes Open Hardware and is licensed under the CERN-OHL-P v2
(CERN Open Hardware Licence Version 2 - Permissive). You may redistribute
and modify this documentation and make products using it under the terms of
the CERN-OHL-P v2 (https://cern.ch/cern-ohl). This documentation is
distributed WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF
MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A PARTICULAR PURPOSE.
Please see the CERN-OHL-P v2 for applicable conditions.

Source location: https://github.com/CoreTensor/flash

See [LICENSE](LICENSE).

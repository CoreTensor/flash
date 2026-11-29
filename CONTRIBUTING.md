<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-P-2.0
-->

# Contributing to flash

## Where issues and pull requests go

| Topic | Repository |
|---|---|
| RTL behavior, testbenches, flash-specific tools and FPGA harnesses | **flash** (here) |
| Generic make rules, GHDL/yosys/nextpnr invocation, board files, Docker image | **rtl-build** |
| Shared packages and components (AXI, DMA, MSI-X, PCI config space) | **common** |

## Workflow

1. Fork and create a branch.
2. `make setup` (pinned submodules), make the change, and run `make check`.
   It must pass before a pull request is reviewed.
3. If the change needs a change in a dependency (for example rtl-build or
   common), edit both working trees and test locally with the submodule
   checkout or an override (`make check RTL_BUILD=../rtl-build`). Open the
   dependency's pull request first; after it merges, pin the merged commit
   here (child first, parent second). Do not point `.gitmodules` at a fork.
   Details: `rtl-build/docs/workflow.md`.
4. Keep commits focused, with descriptive messages, and signed off
   (`git commit -s`, see below).

New files carry the SPDX header used throughout the repository
(copyright CoreTensor Inc., license CERN-OHL-P-2.0).

## Contribution terms

Sign off every commit (`git commit -s`). The `Signed-off-by:` line
certifies the [Developer Certificate of Origin 1.1](https://developercertificate.org/)
for your contribution: that you wrote it, or otherwise have the right to
submit it under this repository's license. Pull requests containing
commits without a sign-off are not merged.

This repository is licensed under CERN-OHL-P-2.0. Contributions are licensed
under the same terms.

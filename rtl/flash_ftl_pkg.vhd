-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- flash_ftl_pkg.vhd
-- Standard: VHDL-2008
-- Flash Translation Layer types and constants

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package flash_ftl_pkg is

    -- Invalid physical page marker (unmapped logical page)
    constant FTL_INVALID_PAGE : unsigned(23 downto 0) := x"FFFFFF";

    -- Default reserve blocks for GC headroom
    constant FTL_RESERVE_BLOCKS : natural := 4;

    -- Page map: logical page index -> physical page address (24-bit)
    type page_map_t is array(natural range <>) of unsigned(23 downto 0);

    -- Block valid count: per physical block, number of valid pages
    type block_valid_cnt_t is array(natural range <>) of unsigned(15 downto 0);

    -- Erase count per block (for wear leveling statistics)
    type erase_cnt_t is array(natural range <>) of unsigned(15 downto 0);

    -- Reverse map: physical page -> logical page (for GC relocation)
    type rev_map_t is array(natural range <>) of unsigned(23 downto 0);

end package flash_ftl_pkg;

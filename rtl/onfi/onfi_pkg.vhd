-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- onfi_pkg.vhd
-- Standard: VHDL-2008
-- ONFI NAND Flash protocol constants and timing parameters
-- Reference: Open NAND Flash Interface Specification 3.0
-- NOTE: Geometry (page size, blocks) is NOT defined here - use generics at instantiation

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package onfi_pkg is

    ---------------------------------------------------------------------------
    -- ONFI Command Codes
    ---------------------------------------------------------------------------
    constant NAND_CMD_READ1         : std_logic_vector(7 downto 0) := x"00";
    constant NAND_CMD_READ2         : std_logic_vector(7 downto 0) := x"30";
    constant NAND_CMD_PROGRAM1      : std_logic_vector(7 downto 0) := x"80";
    constant NAND_CMD_PROGRAM2      : std_logic_vector(7 downto 0) := x"10";
    constant NAND_CMD_ERASE1        : std_logic_vector(7 downto 0) := x"60";
    constant NAND_CMD_ERASE2        : std_logic_vector(7 downto 0) := x"D0";
    constant NAND_CMD_RESET         : std_logic_vector(7 downto 0) := x"FF";
    constant NAND_CMD_READ_ID       : std_logic_vector(7 downto 0) := x"90";
    constant NAND_CMD_READ_STATUS   : std_logic_vector(7 downto 0) := x"70";
    constant NAND_CMD_READ_PARAM    : std_logic_vector(7 downto 0) := x"EC";
    constant NAND_CMD_SET_FEATURES  : std_logic_vector(7 downto 0) := x"EF";
    constant NAND_CMD_GET_FEATURES  : std_logic_vector(7 downto 0) := x"EE";

    ---------------------------------------------------------------------------
    -- NAND Status Register Bits
    ---------------------------------------------------------------------------
    constant NAND_STATUS_FAIL       : natural := 0;  -- Program/Erase fail
    constant NAND_STATUS_FAILC      : natural := 1;  -- Cache program fail
    constant NAND_STATUS_ARDY       : natural := 5;  -- Array operation ready
    constant NAND_STATUS_RDY        : natural := 6;  -- Ready
    constant NAND_STATUS_WP         : natural := 7;  -- Write protect (1=unprotected)

    ---------------------------------------------------------------------------
    -- ONFI Timing Record
    -- All values in clock cycles at the instantiating clock frequency
    ---------------------------------------------------------------------------
    type onfi_timing_t is record
        tRC     : natural;  -- Read cycle time
        tWC     : natural;  -- Write cycle time
        tREA    : natural;  -- Read enable to data valid
        tWP     : natural;  -- Write enable pulse width
        tWH     : natural;  -- Write enable high hold
        tRP     : natural;  -- Read enable pulse width
        tRH     : natural;  -- Read enable high hold
        tADL    : natural;  -- ALE to data loading delay
        tWHR    : natural;  -- WE high to RE low
        tRHW    : natural;  -- RE high to WE low
        tPROG   : natural;  -- Page program time (in us, scaled to cycles)
        tBERS   : natural;  -- Block erase time (in us, scaled to cycles)
        tR      : natural;  -- Data transfer time (in us, scaled to cycles)
    end record onfi_timing_t;

    -- Mode 0 timing (slowest, most compatible) @ 100MHz clock
    constant ONFI_MODE0_TIMING : onfi_timing_t := (
        tRC     => 10,      -- 100ns
        tWC     => 10,      -- 100ns
        tREA    => 4,       -- 40ns
        tWP     => 5,       -- 50ns
        tWH     => 3,       -- 30ns
        tRP     => 5,       -- 50ns
        tRH     => 3,       -- 30ns
        tADL    => 20,      -- 200ns
        tWHR    => 12,      -- 120ns
        tRHW    => 20,      -- 200ns
        tPROG   => 60000,   -- 600us @ 100MHz
        tBERS   => 1000000, -- 10ms @ 100MHz
        tR      => 7500     -- 75us @ 100MHz
    );

    -- Mode 4 timing (25ns cycle, fast async) @ 100MHz clock
    constant ONFI_MODE4_TIMING : onfi_timing_t := (
        tRC     => 3,       -- 25ns (rounded up)
        tWC     => 3,       -- 25ns
        tREA    => 2,       -- 20ns
        tWP     => 2,       -- 15ns (rounded up)
        tWH     => 1,       -- 10ns
        tRP     => 2,       -- 15ns (rounded up)
        tRH     => 1,       -- 10ns
        tADL    => 7,       -- 70ns
        tWHR    => 8,       -- 80ns
        tRHW    => 10,      -- 100ns
        tPROG   => 60000,   -- 600us @ 100MHz
        tBERS   => 1000000, -- 10ms @ 100MHz
        tR      => 7500     -- 75us @ 100MHz
    );

    -- Mode 5 timing (20ns cycle, fastest async) @ 100MHz clock
    constant ONFI_MODE5_TIMING : onfi_timing_t := (
        tRC     => 2,       -- 20ns
        tWC     => 2,       -- 20ns
        tREA    => 2,       -- 16ns (rounded up)
        tWP     => 2,       -- 12ns (rounded up)
        tWH     => 1,       -- 10ns
        tRP     => 2,       -- 12ns (rounded up)
        tRH     => 1,       -- 10ns
        tADL    => 7,       -- 70ns
        tWHR    => 6,       -- 60ns
        tRHW    => 10,      -- 100ns
        tPROG   => 60000,   -- 600us @ 100MHz
        tBERS   => 1000000, -- 10ms @ 100MHz
        tR      => 7500     -- 75us @ 100MHz
    );

    ---------------------------------------------------------------------------
    -- Address Cycle Configuration
    ---------------------------------------------------------------------------
    constant NAND_COL_CYCLES        : natural := 2;  -- Column address cycles (typical)
    constant NAND_ROW_CYCLES        : natural := 3;  -- Row address cycles (typical)
    constant NAND_ADDR_CYCLES       : natural := NAND_COL_CYCLES + NAND_ROW_CYCLES;

    ---------------------------------------------------------------------------
    -- NAND Data Interface Sizing
    ---------------------------------------------------------------------------
    constant NAND_WORD_BYTES        : natural := 16;  -- 128-bit = 16 bytes per word

    -- NAND Status Register initial value (RDY=1, WP=1)
    constant NAND_STATUS_INIT       : std_logic_vector(7 downto 0) := x"60";

    -- Command-specific transfer lengths
    constant NAND_STATUS_XFER_LEN   : natural := 1;   -- READ_STATUS: 1 byte
    constant NAND_ID_XFER_LEN       : natural := 5;   -- READ_ID: 5 bytes

    -- R/B# timeout (cycles before assuming fast device or missed pulse)
    constant NAND_RB_TIMEOUT        : natural := 100;

    ---------------------------------------------------------------------------
    -- PHY Status Record
    ---------------------------------------------------------------------------
    type onfi_status_t is record
        ready       : std_logic;
        fail        : std_logic;
        write_prot  : std_logic;
    end record onfi_status_t;

    constant ONFI_STATUS_INIT : onfi_status_t := (
        ready       => '0',
        fail        => '0',
        write_prot  => '0'
    );

    ---------------------------------------------------------------------------
    -- Helper Functions
    ---------------------------------------------------------------------------
    -- Get timing for a given mode number (0-5)
    function get_onfi_timing(mode : natural) return onfi_timing_t;

    -- Extract block/page from row address (assuming 64 pages/block = 6 bits)
    function get_block_addr(row : std_logic_vector(23 downto 0);
                            pages_per_block_log2 : natural) return natural;
    function get_page_addr(row : std_logic_vector(23 downto 0);
                           pages_per_block_log2 : natural) return natural;

    -- Build row address from block and page numbers
    function make_row_addr(blk_num : natural;
                           page_num : natural;
                           pages_per_block_log2 : natural) return std_logic_vector;

end package onfi_pkg;

package body onfi_pkg is

    function get_onfi_timing(mode : natural) return onfi_timing_t is
    begin
        case mode is
            when 0      => return ONFI_MODE0_TIMING;
            when 1 | 2 | 3 => return ONFI_MODE4_TIMING;  -- Use mode 4 as fallback
            when 4      => return ONFI_MODE4_TIMING;
            when others => return ONFI_MODE5_TIMING;
        end case;
    end function;

    function get_block_addr(row : std_logic_vector(23 downto 0);
                            pages_per_block_log2 : natural) return natural is
    begin
        return to_integer(unsigned(row(23 downto pages_per_block_log2)));
    end function;

    function get_page_addr(row : std_logic_vector(23 downto 0);
                           pages_per_block_log2 : natural) return natural is
    begin
        return to_integer(unsigned(row(pages_per_block_log2-1 downto 0)));
    end function;

    function make_row_addr(blk_num : natural;
                           page_num : natural;
                           pages_per_block_log2 : natural) return std_logic_vector is
        variable row : std_logic_vector(23 downto 0);
    begin
        row := std_logic_vector(to_unsigned(blk_num, 24 - pages_per_block_log2)) &
               std_logic_vector(to_unsigned(page_num, pages_per_block_log2));
        return row;
    end function;

end package body onfi_pkg;

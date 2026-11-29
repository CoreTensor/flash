-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- flash_pkg.vhd
-- Standard: VHDL-2008
-- Generic block device types and constants for flash subsystem
-- Controller-agnostic (no NVMe, ONFI, or eMMC dependencies)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package flash_pkg is

    ---------------------------------------------------------------------------
    -- Block Device Opcodes
    ---------------------------------------------------------------------------
    constant BLK_OP_READ  : std_logic_vector(1 downto 0) := "00";
    constant BLK_OP_WRITE : std_logic_vector(1 downto 0) := "01";
    constant BLK_OP_ERASE : std_logic_vector(1 downto 0) := "10";
    constant BLK_OP_FLUSH : std_logic_vector(1 downto 0) := "11";

    ---------------------------------------------------------------------------
    -- Generic Status Codes
    -- Can be mapped to NVMe/SATA/eMMC-specific status by adapters
    ---------------------------------------------------------------------------
    constant BLK_STATUS_OK        : std_logic_vector(7 downto 0) := x"00";
    constant BLK_STATUS_ERR_LBA   : std_logic_vector(7 downto 0) := x"01";  -- Invalid LBA
    constant BLK_STATUS_ERR_MEDIA : std_logic_vector(7 downto 0) := x"02";  -- Media error
    constant BLK_STATUS_ERR_PROG  : std_logic_vector(7 downto 0) := x"03";  -- Program failed
    constant BLK_STATUS_ERR_ERASE : std_logic_vector(7 downto 0) := x"04";  -- Erase failed
    constant BLK_STATUS_ERR_BAD   : std_logic_vector(7 downto 0) := x"05";  -- Bad block
    constant BLK_STATUS_ERR_BUSY  : std_logic_vector(7 downto 0) := x"06";  -- Device busy
    constant BLK_STATUS_ERR_ABORT : std_logic_vector(7 downto 0) := x"07";  -- Command aborted

    ---------------------------------------------------------------------------
    -- PHY Backend Types
    ---------------------------------------------------------------------------
    type flash_phy_type_t is (
        PHY_ONFI,       -- ONFI NAND flash
        PHY_EMMC,       -- eMMC (future)
        PHY_QSPI,       -- QSPI NOR flash
        PHY_RAM         -- RAM-backed (for testing)
    );

    ---------------------------------------------------------------------------
    -- PHY Command Interface (internal, between flash_ctrl and backends)
    ---------------------------------------------------------------------------
    -- PHY-level opcodes (more granular than block opcodes)
    constant PHY_OP_READ_PAGE   : std_logic_vector(3 downto 0) := x"0";
    constant PHY_OP_PROG_PAGE   : std_logic_vector(3 downto 0) := x"1";
    constant PHY_OP_ERASE_BLK   : std_logic_vector(3 downto 0) := x"2";
    constant PHY_OP_READ_STATUS : std_logic_vector(3 downto 0) := x"3";
    constant PHY_OP_READ_ID     : std_logic_vector(3 downto 0) := x"4";
    constant PHY_OP_RESET       : std_logic_vector(3 downto 0) := x"F";

    ---------------------------------------------------------------------------
    -- Block Command Record (for internal pipelines)
    ---------------------------------------------------------------------------
    type blk_cmd_t is record
        valid   : std_logic;
        opcode  : std_logic_vector(1 downto 0);
        lba     : std_logic_vector(47 downto 0);
        count   : std_logic_vector(15 downto 0);
    end record blk_cmd_t;

    constant BLK_CMD_INIT : blk_cmd_t := (
        valid   => '0',
        opcode  => (others => '0'),
        lba     => (others => '0'),
        count   => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Block Completion Record
    ---------------------------------------------------------------------------
    type blk_cpl_t is record
        valid   : std_logic;
        status  : std_logic_vector(7 downto 0);
    end record blk_cpl_t;

    constant BLK_CPL_INIT : blk_cpl_t := (
        valid   => '0',
        status  => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Block Device Interface Records (for record-typed port maps)
    ---------------------------------------------------------------------------
    -- Master-view record: signals driven by the requester (upstream)
    type blk_master_t is record
        cmd_valid   : std_logic;
        cmd_opcode  : std_logic_vector(1 downto 0);
        cmd_lba     : std_logic_vector(47 downto 0);
        cmd_count   : std_logic_vector(15 downto 0);
        wr_data     : std_logic_vector(127 downto 0);
        wr_valid    : std_logic;
        rd_ready    : std_logic;
    end record blk_master_t;

    constant BLK_MASTER_INIT : blk_master_t := (
        cmd_valid   => '0',
        cmd_opcode  => (others => '0'),
        cmd_lba     => (others => '0'),
        cmd_count   => (others => '0'),
        wr_data     => (others => '0'),
        wr_valid    => '0',
        rd_ready    => '0'
    );

    -- Slave-view record: signals driven by the responder (downstream)
    type blk_slave_t is record
        cmd_ready   : std_logic;
        cpl_valid   : std_logic;
        cpl_status  : std_logic_vector(7 downto 0);
        wr_ready    : std_logic;
        rd_data     : std_logic_vector(127 downto 0);
        rd_valid    : std_logic;
    end record blk_slave_t;

    constant BLK_SLAVE_INIT : blk_slave_t := (
        cmd_ready   => '0',
        cpl_valid   => '0',
        cpl_status  => (others => '0'),
        wr_ready    => '0',
        rd_data     => (others => '0'),
        rd_valid    => '0'
    );

    ---------------------------------------------------------------------------
    -- Helper Functions
    ---------------------------------------------------------------------------
    -- Convert block opcode to string (for simulation/debug)
    function blk_op_to_string(op : std_logic_vector(1 downto 0)) return string;

    -- Convert status to string (for simulation/debug)
    function blk_status_to_string(status : std_logic_vector(7 downto 0)) return string;

end package flash_pkg;

package body flash_pkg is

    function blk_op_to_string(op : std_logic_vector(1 downto 0)) return string is
    begin
        case op is
            when BLK_OP_READ  => return "READ";
            when BLK_OP_WRITE => return "WRITE";
            when BLK_OP_ERASE => return "ERASE";
            when BLK_OP_FLUSH => return "FLUSH";
            when others       => return "UNKNOWN";
        end case;
    end function;

    function blk_status_to_string(status : std_logic_vector(7 downto 0)) return string is
    begin
        case status is
            when BLK_STATUS_OK        => return "OK";
            when BLK_STATUS_ERR_LBA   => return "ERR_LBA";
            when BLK_STATUS_ERR_MEDIA => return "ERR_MEDIA";
            when BLK_STATUS_ERR_PROG  => return "ERR_PROG";
            when BLK_STATUS_ERR_ERASE => return "ERR_ERASE";
            when BLK_STATUS_ERR_BAD   => return "ERR_BAD";
            when BLK_STATUS_ERR_BUSY  => return "ERR_BUSY";
            when BLK_STATUS_ERR_ABORT => return "ERR_ABORT";
            when others               => return "UNKNOWN";
        end case;
    end function;

end package body flash_pkg;

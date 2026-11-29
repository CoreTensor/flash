-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- qspi_pkg.vhd
-- Standard: VHDL-2008
-- QSPI NOR flash types and constants for XIP flash controller
-- SPI opcodes, PHY request/response records, data width enumeration

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package qspi_pkg is

    ---------------------------------------------------------------------------
    -- SPI NOR Flash Opcodes
    ---------------------------------------------------------------------------
    constant SPI_CMD_READ            : std_logic_vector(7 downto 0) := x"03";  -- Read (1-1-1)
    constant SPI_CMD_FAST_READ       : std_logic_vector(7 downto 0) := x"0B";  -- Fast Read (1-1-1, 8 dummy)
    constant SPI_CMD_FAST_READ_QUAD  : std_logic_vector(7 downto 0) := x"6B";  -- Fast Read Quad (1-1-4, 8 dummy)
    constant SPI_CMD_FAST_READ_QUAD_4B : std_logic_vector(7 downto 0) := x"6C";  -- Fast Read Quad 4B addr (1-1-4, 8 dummy)
    constant SPI_CMD_READ_ID         : std_logic_vector(7 downto 0) := x"9F";  -- Read JEDEC ID (1-1-1)
    constant SPI_CMD_WRITE_ENABLE    : std_logic_vector(7 downto 0) := x"06";  -- Write Enable
    constant SPI_CMD_WRITE_DISABLE   : std_logic_vector(7 downto 0) := x"04";  -- Write Disable
    constant SPI_CMD_READ_STATUS     : std_logic_vector(7 downto 0) := x"05";  -- Read Status Register-1
    constant SPI_CMD_WRITE_STATUS    : std_logic_vector(7 downto 0) := x"01";  -- Write Status Register-1
    constant SPI_CMD_PAGE_PROGRAM    : std_logic_vector(7 downto 0) := x"02";  -- Page Program (256B)
    constant SPI_CMD_SECTOR_ERASE    : std_logic_vector(7 downto 0) := x"20";  -- Sector Erase (4KB)

    ---------------------------------------------------------------------------
    -- Data Width Selection
    ---------------------------------------------------------------------------
    type qspi_data_width_t is (SPI_X1, SPI_X2, SPI_X4);

    ---------------------------------------------------------------------------
    -- PHY Request Record (controller → PHY)
    ---------------------------------------------------------------------------
    type qspi_phy_req_t is record
        valid        : std_logic;
        cmd          : std_logic_vector(7 downto 0);
        addr         : std_logic_vector(31 downto 0);
        addr_bytes   : std_logic_vector(1 downto 0);   -- 0=no addr, 1=1B, 2=unused, 3=3B addr, but encoded: "11"=3, "00"=4
        dummy_cycles : std_logic_vector(3 downto 0);
        rd_bytes     : std_logic_vector(15 downto 0);
        wr_bytes     : std_logic_vector(15 downto 0);  -- 0=read-only
        data_width   : qspi_data_width_t;
    end record qspi_phy_req_t;

    constant QSPI_PHY_REQ_INIT : qspi_phy_req_t := (
        valid        => '0',
        cmd          => (others => '0'),
        addr         => (others => '0'),
        addr_bytes   => "11",
        dummy_cycles => (others => '0'),
        rd_bytes     => (others => '0'),
        wr_bytes     => (others => '0'),
        data_width   => SPI_X1
    );

    -- addr_bytes encoding: number of address bytes to send
    constant QSPI_ADDR_NONE : std_logic_vector(1 downto 0) := "00";
    constant QSPI_ADDR_3B   : std_logic_vector(1 downto 0) := "11";
    constant QSPI_ADDR_4B   : std_logic_vector(1 downto 0) := "10";

    ---------------------------------------------------------------------------
    -- PHY Response Record (PHY → controller)
    ---------------------------------------------------------------------------
    type qspi_phy_rsp_t is record
        valid    : std_logic;
        rd_data  : std_logic_vector(127 downto 0);
    end record qspi_phy_rsp_t;

    constant QSPI_PHY_RSP_INIT : qspi_phy_rsp_t := (
        valid    => '0',
        rd_data  => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- JEDEC ID for simulation model (Winbond W25Q128JV)
    ---------------------------------------------------------------------------
    constant SIM_JEDEC_MFR   : std_logic_vector(7 downto 0) := x"EF";
    constant SIM_JEDEC_TYPE  : std_logic_vector(7 downto 0) := x"40";
    constant SIM_JEDEC_CAP   : std_logic_vector(7 downto 0) := x"18";

end package qspi_pkg;

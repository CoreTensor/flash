-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- onfi_backend.vhd
-- Standard: VHDL-2008
-- ONFI NAND backend - bridges flash_ctrl interface to onfi_phy
-- Handles page-level operations and command sequencing

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.onfi_pkg.all;

entity onfi_backend is
    generic (
        -- Geometry
        G_PAGE_SIZE         : natural := 4096;
        G_PAGES_PER_BLOCK   : natural := 64;
        G_BLOCKS            : natural := 4096;

        -- ONFI mode
        G_ONFI_MODE         : natural := 4
    );
    port (
        clk                 : in  std_logic;
        rst                 : in  std_logic;

        -----------------------------------------------------------------------
        -- PHY Command Interface (from flash_ctrl)
        -----------------------------------------------------------------------
        phy_cmd_valid       : in  std_logic;
        phy_cmd_opcode      : in  std_logic_vector(3 downto 0);
        phy_cmd_addr        : in  std_logic_vector(47 downto 0);  -- Page address
        phy_cmd_ready       : out std_logic;

        -- PHY data interface (128-bit)
        phy_wr_data         : in  std_logic_vector(127 downto 0);
        phy_wr_valid        : in  std_logic;
        phy_wr_ready        : out std_logic;

        phy_rd_data         : out std_logic_vector(127 downto 0);
        phy_rd_valid        : out std_logic;
        phy_rd_ready        : in  std_logic;

        -- PHY completion
        phy_cpl_valid       : out std_logic;
        phy_cpl_status      : out std_logic_vector(7 downto 0);

        -----------------------------------------------------------------------
        -- NAND Flash Signals
        -----------------------------------------------------------------------
        nand_ce_n           : out std_logic;
        nand_we_n           : out std_logic;
        nand_re_n           : out std_logic;
        nand_ale            : out std_logic;
        nand_cle            : out std_logic;
        nand_wp_n           : out std_logic;
        nand_rb_n           : in  std_logic;
        nand_dq_i           : in  std_logic_vector(7 downto 0);
        nand_dq_o           : out std_logic_vector(7 downto 0);
        nand_dq_t           : out std_logic
    );
end entity onfi_backend;

architecture rtl of onfi_backend is

    -- Calculate pages_per_block log2 for address calculations
    function clog2(n : natural) return natural is
        variable result : natural := 0;
        variable val    : natural := n - 1;
    begin
        while val > 0 loop
            val := val / 2;
            result := result + 1;
        end loop;
        return result;
    end function;

    constant PAGES_LOG2 : natural := clog2(G_PAGES_PER_BLOCK);

    -- State machine
    type state_t is (
        ST_IDLE,
        ST_SEND_CMD,
        ST_WAIT_CPL,
        ST_COMPLETE
    );
    signal state            : state_t := ST_IDLE;

    -- PHY interface signals
    signal phy_int_cmd_valid    : std_logic := '0';
    signal phy_int_cmd_opcode   : std_logic_vector(7 downto 0);
    signal phy_int_cmd_row      : std_logic_vector(23 downto 0);
    signal phy_int_cmd_col      : std_logic_vector(15 downto 0);
    signal phy_int_cmd_is_read  : std_logic;
    signal phy_int_cmd_ready    : std_logic;
    signal phy_int_xfer_len     : std_logic_vector(12 downto 0);

    signal phy_int_data_wr_valid : std_logic;
    signal phy_int_data_wr       : std_logic_vector(127 downto 0);
    signal phy_int_data_wr_ready : std_logic;

    signal phy_int_data_rd_valid : std_logic;
    signal phy_int_data_rd       : std_logic_vector(127 downto 0);
    signal phy_int_data_rd_ready : std_logic;

    signal phy_int_cpl_valid     : std_logic;
    signal phy_int_cpl_status    : onfi_status_t;

    -- Latched command
    signal lat_opcode       : std_logic_vector(3 downto 0);
    signal lat_addr         : std_logic_vector(47 downto 0);

begin

    ---------------------------------------------------------------------------
    -- ONFI PHY Instance
    ---------------------------------------------------------------------------
    u_phy : entity work.onfi_phy
        generic map (
            G_MODE              => G_ONFI_MODE,
            G_PAGE_SIZE         => G_PAGE_SIZE,
            G_PAGES_PER_BLOCK   => G_PAGES_PER_BLOCK
        )
        port map (
            clk                 => clk,
            rst                 => rst,
            cmd_valid           => phy_int_cmd_valid,
            cmd_opcode          => phy_int_cmd_opcode,
            cmd_row_addr        => phy_int_cmd_row,
            cmd_col_addr        => phy_int_cmd_col,
            cmd_is_read         => phy_int_cmd_is_read,
            cmd_ready           => phy_int_cmd_ready,
            data_wr_valid       => phy_int_data_wr_valid,
            data_wr             => phy_int_data_wr,
            data_wr_ready       => phy_int_data_wr_ready,
            data_rd_valid       => phy_int_data_rd_valid,
            data_rd             => phy_int_data_rd,
            data_rd_ready       => phy_int_data_rd_ready,
            xfer_len            => phy_int_xfer_len,
            cpl_valid           => phy_int_cpl_valid,
            cpl_status          => phy_int_cpl_status,
            nand_ce_n           => nand_ce_n,
            nand_we_n           => nand_we_n,
            nand_re_n           => nand_re_n,
            nand_ale            => nand_ale,
            nand_cle            => nand_cle,
            nand_wp_n           => nand_wp_n,
            nand_rb_n           => nand_rb_n,
            nand_dq_i           => nand_dq_i,
            nand_dq_o           => nand_dq_o,
            nand_dq_t           => nand_dq_t
        );

    -- Data path passthrough
    phy_int_data_wr_valid <= phy_wr_valid;
    phy_int_data_wr <= phy_wr_data;
    phy_wr_ready <= phy_int_data_wr_ready;

    phy_rd_data <= phy_int_data_rd;
    phy_rd_valid <= phy_int_data_rd_valid;
    phy_int_data_rd_ready <= phy_rd_ready;

    ---------------------------------------------------------------------------
    -- Command Translation State Machine
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state <= ST_IDLE;
                phy_cmd_ready <= '0';
                phy_cpl_valid <= '0';
                phy_cpl_status <= (others => '0');
                phy_int_cmd_valid <= '0';
            else
                -- Defaults
                phy_cpl_valid <= '0';
                phy_int_cmd_valid <= '0';

                case state is
                    when ST_IDLE =>
                        phy_cmd_ready <= '1';

                        if phy_cmd_valid = '1' then
                            phy_cmd_ready <= '0';
                            lat_opcode <= phy_cmd_opcode;
                            lat_addr <= phy_cmd_addr;

                            -- Translate PHY opcode to ONFI command
                            case phy_cmd_opcode is
                                when PHY_OP_READ_PAGE =>
                                    phy_int_cmd_opcode <= NAND_CMD_READ1;
                                    phy_int_cmd_is_read <= '1';
                                    phy_int_xfer_len <= std_logic_vector(to_unsigned(G_PAGE_SIZE, 13));

                                when PHY_OP_PROG_PAGE =>
                                    phy_int_cmd_opcode <= NAND_CMD_PROGRAM1;
                                    phy_int_cmd_is_read <= '0';
                                    phy_int_xfer_len <= std_logic_vector(to_unsigned(G_PAGE_SIZE, 13));

                                when PHY_OP_ERASE_BLK =>
                                    phy_int_cmd_opcode <= NAND_CMD_ERASE1;
                                    phy_int_cmd_is_read <= '0';
                                    phy_int_xfer_len <= (others => '0');

                                when PHY_OP_READ_STATUS =>
                                    phy_int_cmd_opcode <= NAND_CMD_READ_STATUS;
                                    phy_int_cmd_is_read <= '1';
                                    phy_int_xfer_len <= std_logic_vector(to_unsigned(NAND_STATUS_XFER_LEN, 13));

                                when PHY_OP_READ_ID =>
                                    phy_int_cmd_opcode <= NAND_CMD_READ_ID;
                                    phy_int_cmd_is_read <= '1';
                                    phy_int_xfer_len <= std_logic_vector(to_unsigned(NAND_ID_XFER_LEN, 13));

                                when PHY_OP_RESET =>
                                    phy_int_cmd_opcode <= NAND_CMD_RESET;
                                    phy_int_cmd_is_read <= '0';
                                    phy_int_xfer_len <= (others => '0');

                                when others =>
                                    phy_int_cmd_opcode <= NAND_CMD_RESET;
                                    phy_int_cmd_is_read <= '0';
                                    phy_int_xfer_len <= (others => '0');
                            end case;

                            -- Extract row and column addresses from page address
                            -- Page address format: [block][page] -> row address
                            phy_int_cmd_row <= phy_cmd_addr(23 downto 0);
                            phy_int_cmd_col <= (others => '0');  -- Start of page

                            state <= ST_SEND_CMD;
                        end if;

                    when ST_SEND_CMD =>
                        phy_int_cmd_valid <= '1';

                        if phy_int_cmd_valid = '1' and phy_int_cmd_ready = '1' then
                            phy_int_cmd_valid <= '0';
                            state <= ST_WAIT_CPL;
                        end if;

                    when ST_WAIT_CPL =>
                        if phy_int_cpl_valid = '1' then
                            -- Translate status
                            if phy_int_cpl_status.fail = '1' then
                                if lat_opcode = PHY_OP_PROG_PAGE then
                                    phy_cpl_status <= BLK_STATUS_ERR_PROG;
                                elsif lat_opcode = PHY_OP_ERASE_BLK then
                                    phy_cpl_status <= BLK_STATUS_ERR_ERASE;
                                else
                                    phy_cpl_status <= BLK_STATUS_ERR_MEDIA;
                                end if;
                            else
                                phy_cpl_status <= BLK_STATUS_OK;
                            end if;
                            state <= ST_COMPLETE;
                        end if;

                    when ST_COMPLETE =>
                        phy_cpl_valid <= '1';
                        state <= ST_IDLE;

                    when others =>
                        state <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

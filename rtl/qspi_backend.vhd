-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- qspi_backend.vhd
-- Standard: VHDL-2008
-- QSPI NOR flash backend - bridges flash_ctrl interface to qspi_phy
-- Handles page-level operations: READ_PAGE, PROG_PAGE (with implicit
-- sector erase), ERASE_BLK, READ_STATUS, READ_ID, RESET
-- PROG_PAGE writes in 256B PP chunks with WREN+poll WIP per chunk.
-- Implicit SECTOR_ERASE before first PP in a PROG_PAGE operation.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.qspi_pkg.all;

entity qspi_backend is
    generic (
        G_PAGE_SIZE       : natural := 4096;
        G_PAGES_PER_BLOCK : natural := 64;
        G_BLOCKS          : natural := 4096;
        G_CLK_DIV         : natural := 6;       -- SPI clock divider (2MHz at 12MHz sys)
        G_FLASH_OFFSET    : natural := 16#400000#  -- 4MB offset (above bitstream)
    );
    port (
        clk               : in  std_logic;
        rst               : in  std_logic;

        -- PHY Command Interface (from flash_ctrl)
        phy_cmd_valid     : in  std_logic;
        phy_cmd_opcode    : in  std_logic_vector(3 downto 0);
        phy_cmd_addr      : in  std_logic_vector(47 downto 0);  -- Page address
        phy_cmd_ready     : out std_logic;

        -- PHY data interface (128-bit)
        phy_wr_data       : in  std_logic_vector(127 downto 0);
        phy_wr_valid      : in  std_logic;
        phy_wr_ready      : out std_logic;

        phy_rd_data       : out std_logic_vector(127 downto 0);
        phy_rd_valid      : out std_logic;
        phy_rd_ready      : in  std_logic;

        -- PHY completion
        phy_cpl_valid     : out std_logic;
        phy_cpl_status    : out std_logic_vector(7 downto 0);

        -- SPI flash signals
        spi_sclk          : out std_logic;
        spi_cs_n          : out std_logic;
        spi_io_o          : out std_logic_vector(3 downto 0);
        spi_io_i          : in  std_logic_vector(3 downto 0);
        spi_io_t          : out std_logic_vector(3 downto 0)
    );
end entity qspi_backend;

architecture rtl of qspi_backend is

    constant WORDS_PER_PAGE : natural := G_PAGE_SIZE / 16;  -- 128-bit = 16 bytes
    constant PP_SIZE        : natural := 256;  -- NOR page program size
    constant PP_CHUNKS      : natural := G_PAGE_SIZE / PP_SIZE;  -- 16 for 4KB page

    -- Main FSM
    type state_t is (
        ST_IDLE,
        -- Read page path
        ST_READ_ISSUE,          -- Issue FAST_READ to PHY
        ST_READ_WAIT,           -- Wait for PHY response (16B at a time)
        ST_READ_OUTPUT,         -- Present 128-bit word to upstream
        -- Program page path (implicit erase + multiple 256B PP)
        ST_PROG_ERASE_WREN,    -- WREN before sector erase
        ST_PROG_ERASE_WREN_WAIT,
        ST_PROG_ERASE_CMD,     -- Issue SECTOR_ERASE
        ST_PROG_ERASE_WAIT,    -- Wait for erase completion
        ST_PROG_POLL_STATUS,   -- Issue READ_STATUS
        ST_PROG_POLL_WAIT,     -- Wait for status response, check WIP
        ST_PROG_WREN,          -- WREN before each PP
        ST_PROG_WREN_WAIT,     -- Wait for WREN completion
        ST_PROG_PP_ISSUE,      -- Issue PAGE_PROGRAM to PHY
        ST_PROG_PP_FEED,       -- Feed 256 bytes from upstream 128-bit words
        ST_PROG_PP_WAIT,       -- Wait for PP PHY completion
        ST_PROG_PP_POLL_STATUS, -- Issue READ_STATUS after PP
        ST_PROG_PP_POLL_WAIT,  -- Check WIP after PP
        ST_PROG_PP_NEXT,       -- Advance to next 256B chunk
        -- Erase block path
        ST_ERASE_WREN,
        ST_ERASE_WREN_WAIT,
        ST_ERASE_CMD,
        ST_ERASE_WAIT,
        ST_ERASE_POLL_STATUS,
        ST_ERASE_POLL_WAIT,
        -- Simple commands
        ST_SIMPLE_ISSUE,       -- READ_STATUS, READ_ID, RESET
        ST_SIMPLE_WAIT,
        -- Completion
        ST_COMPLETE
    );
    signal state : state_t := ST_IDLE;

    -- QSPI PHY interface
    signal phy_req : qspi_phy_req_t := QSPI_PHY_REQ_INIT;
    signal phy_rsp : qspi_phy_rsp_t;

    -- Write byte streaming to PHY
    signal wr_byte_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal wr_byte_valid : std_logic := '0';
    signal wr_byte_ready : std_logic;

    -- Latched command
    signal lat_opcode    : std_logic_vector(3 downto 0);
    signal lat_flash_addr : unsigned(31 downto 0);  -- Byte address in flash

    -- Page program tracking
    signal pp_chunk      : natural range 0 to PP_CHUNKS := 0;
    signal pp_byte_cnt   : natural range 0 to PP_SIZE := 0;

    -- 128-bit to byte serializer for write data
    signal wr_word_buf   : std_logic_vector(127 downto 0) := (others => '0');
    signal wr_byte_idx   : natural range 0 to 15 := 0;
    signal wr_word_valid : std_logic := '0';

    -- Read page: word counter
    signal rd_word_cnt   : natural range 0 to WORDS_PER_PAGE := 0;
    signal rd_offset     : unsigned(31 downto 0) := (others => '0');

    -- Completion status
    signal cpl_status_r  : std_logic_vector(7 downto 0) := (others => '0');

begin

    ---------------------------------------------------------------------------
    -- QSPI PHY Instance
    ---------------------------------------------------------------------------
    u_phy : entity work.qspi_phy
        generic map (
            G_CLK_DIV    => G_CLK_DIV,
            G_ADDR_BYTES => 3,
            G_DATA_WIDTH => 1
        )
        port map (
            clk           => clk,
            rst_n         => not rst,
            req           => phy_req,
            rsp           => phy_rsp,
            wr_byte_data  => wr_byte_data,
            wr_byte_valid => wr_byte_valid,
            wr_byte_ready => wr_byte_ready,
            spi_sclk      => spi_sclk,
            spi_cs_n      => spi_cs_n,
            spi_io_o      => spi_io_o,
            spi_io_i      => spi_io_i,
            spi_io_t      => spi_io_t
        );

    ---------------------------------------------------------------------------
    -- Main FSM
    ---------------------------------------------------------------------------
    process(clk)
        variable flash_addr_v : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state <= ST_IDLE;
                phy_cmd_ready <= '0';
                phy_cpl_valid <= '0';
                phy_cpl_status <= (others => '0');
                phy_rd_data <= (others => '0');
                phy_rd_valid <= '0';
                phy_wr_ready <= '0';
                phy_req <= QSPI_PHY_REQ_INIT;
                wr_byte_valid <= '0';
                wr_byte_data <= (others => '0');
                cpl_status_r <= (others => '0');
            else
                -- Defaults
                phy_cpl_valid <= '0';
                phy_req.valid <= '0';
                phy_rd_valid <= '0';

                case state is
                    when ST_IDLE =>
                        phy_cmd_ready <= '1';
                        phy_wr_ready <= '0';
                        wr_byte_valid <= '0';

                        if phy_cmd_valid = '1' then
                            phy_cmd_ready <= '0';
                            lat_opcode <= phy_cmd_opcode;
                            -- Flash address = offset + page_number * page_size
                            flash_addr_v := to_unsigned(G_FLASH_OFFSET, 32) +
                                unsigned(phy_cmd_addr(15 downto 0)) * G_PAGE_SIZE;
                            lat_flash_addr <= flash_addr_v;

                            case phy_cmd_opcode is
                                when PHY_OP_READ_PAGE =>
                                    rd_word_cnt <= 0;
                                    rd_offset <= (others => '0');
                                    state <= ST_READ_ISSUE;

                                when PHY_OP_PROG_PAGE =>
                                    pp_chunk <= 0;
                                    state <= ST_PROG_ERASE_WREN;

                                when PHY_OP_ERASE_BLK =>
                                    state <= ST_ERASE_WREN;

                                when PHY_OP_READ_STATUS | PHY_OP_READ_ID | PHY_OP_RESET =>
                                    state <= ST_SIMPLE_ISSUE;

                                when others =>
                                    cpl_status_r <= BLK_STATUS_OK;
                                    state <= ST_COMPLETE;
                            end case;
                        end if;

                    -----------------------------------------------------------
                    -- READ_PAGE: FAST_READ 16B at a time, stream to upstream
                    -----------------------------------------------------------
                    when ST_READ_ISSUE =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_FAST_READ;
                        phy_req.addr <= std_logic_vector(lat_flash_addr + rd_offset);
                        phy_req.addr_bytes <= QSPI_ADDR_3B;
                        phy_req.dummy_cycles <= x"8";
                        phy_req.rd_bytes <= std_logic_vector(to_unsigned(16, 16));
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_READ_WAIT;

                    when ST_READ_WAIT =>
                        if phy_rsp.valid = '1' then
                            -- PHY returns data MSB-first in shift_reg; byte-reverse
                            -- for little-endian 128-bit word
                            for i in 0 to 15 loop
                                phy_rd_data(i*8+7 downto i*8) <=
                                    phy_rsp.rd_data((15-i)*8+7 downto (15-i)*8);
                            end loop;
                            phy_rd_valid <= '1';
                            state <= ST_READ_OUTPUT;
                        end if;

                    when ST_READ_OUTPUT =>
                        phy_rd_valid <= '1';
                        if phy_rd_ready = '1' then
                            phy_rd_valid <= '0';
                            rd_word_cnt <= rd_word_cnt + 1;
                            rd_offset <= rd_offset + 16;
                            if rd_word_cnt + 1 >= WORDS_PER_PAGE then
                                cpl_status_r <= BLK_STATUS_OK;
                                state <= ST_COMPLETE;
                            else
                                state <= ST_READ_ISSUE;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- PROG_PAGE: implicit erase + 256B PP chunks
                    -----------------------------------------------------------
                    -- Step 1: WREN before sector erase
                    when ST_PROG_ERASE_WREN =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_WRITE_ENABLE;
                        phy_req.addr_bytes <= QSPI_ADDR_NONE;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= (others => '0');
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_PROG_ERASE_WREN_WAIT;

                    when ST_PROG_ERASE_WREN_WAIT =>
                        if phy_rsp.valid = '1' then
                            state <= ST_PROG_ERASE_CMD;
                        end if;

                    -- Step 2: Sector erase
                    when ST_PROG_ERASE_CMD =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_SECTOR_ERASE;
                        phy_req.addr <= std_logic_vector(lat_flash_addr);
                        phy_req.addr_bytes <= QSPI_ADDR_3B;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= (others => '0');
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_PROG_ERASE_WAIT;

                    when ST_PROG_ERASE_WAIT =>
                        if phy_rsp.valid = '1' then
                            state <= ST_PROG_POLL_STATUS;
                        end if;

                    -- Step 3: Poll WIP after erase
                    when ST_PROG_POLL_STATUS =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_READ_STATUS;
                        phy_req.addr_bytes <= QSPI_ADDR_NONE;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= std_logic_vector(to_unsigned(1, 16));
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_PROG_POLL_WAIT;

                    when ST_PROG_POLL_WAIT =>
                        if phy_rsp.valid = '1' then
                            -- Status byte is in MSB of rd_data (x1 mode, 1 byte)
                            if phy_rsp.rd_data(0) = '0' then
                                -- WIP clear: proceed to first PP chunk
                                state <= ST_PROG_WREN;
                            else
                                -- Still busy: poll again
                                state <= ST_PROG_POLL_STATUS;
                            end if;
                        end if;

                    -- Step 4: WREN before each PP
                    when ST_PROG_WREN =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_WRITE_ENABLE;
                        phy_req.addr_bytes <= QSPI_ADDR_NONE;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= (others => '0');
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_PROG_WREN_WAIT;

                    when ST_PROG_WREN_WAIT =>
                        if phy_rsp.valid = '1' then
                            -- Issue PP command with 256 write bytes
                            pp_byte_cnt <= 0;
                            wr_byte_idx <= 0;
                            wr_word_valid <= '0';
                            state <= ST_PROG_PP_ISSUE;
                        end if;

                    -- Step 5: Issue PP command
                    when ST_PROG_PP_ISSUE =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_PAGE_PROGRAM;
                        phy_req.addr <= std_logic_vector(
                            lat_flash_addr + to_unsigned(pp_chunk * PP_SIZE, 32));
                        phy_req.addr_bytes <= QSPI_ADDR_3B;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= (others => '0');
                        phy_req.wr_bytes <= std_logic_vector(to_unsigned(PP_SIZE, 16));
                        phy_req.data_width <= SPI_X1;
                        -- Request first word from upstream
                        phy_wr_ready <= '1';
                        state <= ST_PROG_PP_FEED;

                    -- Step 6: Feed 256 bytes (16 x 16-byte words) to PHY
                    when ST_PROG_PP_FEED =>
                        -- Accept upstream 128-bit word
                        if phy_wr_ready = '1' and phy_wr_valid = '1' then
                            wr_word_buf <= phy_wr_data;
                            wr_word_valid <= '1';
                            wr_byte_idx <= 0;
                            phy_wr_ready <= '0';
                        end if;

                        -- Serialize 128-bit word to bytes, feed to PHY
                        if wr_word_valid = '1' then
                            -- Hold valid + data steady until handshake
                            wr_byte_data <= wr_word_buf(wr_byte_idx*8+7 downto wr_byte_idx*8);
                            wr_byte_valid <= '1';

                            -- Advance on handshake (PHY accepted byte)
                            if wr_byte_ready = '1' then
                                pp_byte_cnt <= pp_byte_cnt + 1;
                                if wr_byte_idx = 15 then
                                    -- Word exhausted, need next word
                                    wr_word_valid <= '0';
                                    wr_byte_valid <= '0';
                                    if pp_byte_cnt + 1 < PP_SIZE then
                                        phy_wr_ready <= '1';
                                    end if;
                                else
                                    wr_byte_idx <= wr_byte_idx + 1;
                                end if;
                            end if;
                        else
                            wr_byte_valid <= '0';
                        end if;

                        -- PHY done writing all bytes
                        if phy_rsp.valid = '1' then
                            wr_byte_valid <= '0';
                            wr_word_valid <= '0';
                            phy_wr_ready <= '0';
                            state <= ST_PROG_PP_POLL_STATUS;
                        end if;

                    when ST_PROG_PP_WAIT =>
                        -- Unused (PHY completes in ST_PROG_PP_FEED)
                        state <= ST_PROG_PP_POLL_STATUS;

                    -- Step 7: Poll WIP after PP
                    when ST_PROG_PP_POLL_STATUS =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_READ_STATUS;
                        phy_req.addr_bytes <= QSPI_ADDR_NONE;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= std_logic_vector(to_unsigned(1, 16));
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_PROG_PP_POLL_WAIT;

                    when ST_PROG_PP_POLL_WAIT =>
                        if phy_rsp.valid = '1' then
                            if phy_rsp.rd_data(0) = '0' then
                                -- WIP clear
                                state <= ST_PROG_PP_NEXT;
                            else
                                state <= ST_PROG_PP_POLL_STATUS;
                            end if;
                        end if;

                    -- Step 8: Next PP chunk or done
                    when ST_PROG_PP_NEXT =>
                        pp_chunk <= pp_chunk + 1;
                        if pp_chunk + 1 >= PP_CHUNKS then
                            cpl_status_r <= BLK_STATUS_OK;
                            state <= ST_COMPLETE;
                        else
                            state <= ST_PROG_WREN;
                        end if;

                    -----------------------------------------------------------
                    -- ERASE_BLK: WREN + SECTOR_ERASE + poll WIP
                    -----------------------------------------------------------
                    when ST_ERASE_WREN =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_WRITE_ENABLE;
                        phy_req.addr_bytes <= QSPI_ADDR_NONE;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= (others => '0');
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_ERASE_WREN_WAIT;

                    when ST_ERASE_WREN_WAIT =>
                        if phy_rsp.valid = '1' then
                            state <= ST_ERASE_CMD;
                        end if;

                    when ST_ERASE_CMD =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_SECTOR_ERASE;
                        phy_req.addr <= std_logic_vector(lat_flash_addr);
                        phy_req.addr_bytes <= QSPI_ADDR_3B;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= (others => '0');
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_ERASE_WAIT;

                    when ST_ERASE_WAIT =>
                        if phy_rsp.valid = '1' then
                            state <= ST_ERASE_POLL_STATUS;
                        end if;

                    when ST_ERASE_POLL_STATUS =>
                        phy_req.valid <= '1';
                        phy_req.cmd <= SPI_CMD_READ_STATUS;
                        phy_req.addr_bytes <= QSPI_ADDR_NONE;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.rd_bytes <= std_logic_vector(to_unsigned(1, 16));
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;
                        state <= ST_ERASE_POLL_WAIT;

                    when ST_ERASE_POLL_WAIT =>
                        if phy_rsp.valid = '1' then
                            if phy_rsp.rd_data(0) = '0' then
                                cpl_status_r <= BLK_STATUS_OK;
                                state <= ST_COMPLETE;
                            else
                                state <= ST_ERASE_POLL_STATUS;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- Simple commands: READ_STATUS, READ_ID, RESET
                    -----------------------------------------------------------
                    when ST_SIMPLE_ISSUE =>
                        phy_req.valid <= '1';
                        phy_req.addr_bytes <= QSPI_ADDR_NONE;
                        phy_req.dummy_cycles <= x"0";
                        phy_req.wr_bytes <= (others => '0');
                        phy_req.data_width <= SPI_X1;

                        case lat_opcode is
                            when PHY_OP_READ_STATUS =>
                                phy_req.cmd <= SPI_CMD_READ_STATUS;
                                phy_req.rd_bytes <= std_logic_vector(to_unsigned(1, 16));
                            when PHY_OP_READ_ID =>
                                phy_req.cmd <= SPI_CMD_READ_ID;
                                phy_req.rd_bytes <= std_logic_vector(to_unsigned(3, 16));
                            when others =>  -- RESET: no-op
                                phy_req.valid <= '0';
                                cpl_status_r <= BLK_STATUS_OK;
                                state <= ST_COMPLETE;
                        end case;
                        if lat_opcode = PHY_OP_READ_STATUS or lat_opcode = PHY_OP_READ_ID then
                            state <= ST_SIMPLE_WAIT;
                        end if;

                    when ST_SIMPLE_WAIT =>
                        if phy_rsp.valid = '1' then
                            -- Return read data as completion with OK status
                            -- Data is in phy_rsp.rd_data (shifted MSB-first)
                            phy_rd_data <= phy_rsp.rd_data;
                            phy_rd_valid <= '1';
                            cpl_status_r <= BLK_STATUS_OK;
                            state <= ST_COMPLETE;
                        end if;

                    -----------------------------------------------------------
                    -- Completion
                    -----------------------------------------------------------
                    when ST_COMPLETE =>
                        phy_cpl_valid <= '1';
                        phy_cpl_status <= cpl_status_r;
                        phy_wr_ready <= '0';
                        wr_byte_valid <= '0';
                        state <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

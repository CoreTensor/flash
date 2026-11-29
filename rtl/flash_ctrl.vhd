-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- flash_ctrl.vhd
-- Standard: VHDL-2008
-- Top-level flash controller with parameterized geometry
-- Provides generic block device interface, selects PHY backend

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.safe_numeric_pkg.all;

entity flash_ctrl is
    generic (
        -- PHY type selection
        G_PHY_TYPE          : flash_phy_type_t := PHY_RAM;

        -- Geometry (parameterized, not constants)
        G_PAGE_SIZE         : natural := 4096;      -- Bytes per page
        G_PAGES_PER_BLOCK   : natural := 64;        -- Pages per block
        G_BLOCKS            : natural := 4096;      -- Total blocks

        -- Derived from page size
        G_SECTOR_SIZE       : natural := 512;       -- Logical sector size

        -- ONFI-specific (ignored if G_PHY_TYPE /= PHY_ONFI)
        G_ONFI_MODE         : natural := 4;         -- Async timing mode (0-5)

        -- QSPI-specific (ignored if G_PHY_TYPE /= PHY_QSPI)
        G_QSPI_CLK_DIV     : natural := 6;          -- SPI clock divider
        G_FLASH_OFFSET      : natural := 16#400000#  -- Flash byte offset
    );
    port (
        clk                 : in  std_logic;
        rst                 : in  std_logic;

        -----------------------------------------------------------------------
        -- Block Device Interface (generic, controller-agnostic)
        -----------------------------------------------------------------------
        blk_cmd_valid       : in  std_logic;
        blk_cmd_opcode      : in  std_logic_vector(1 downto 0);
        blk_cmd_lba         : in  std_logic_vector(47 downto 0);
        blk_cmd_count       : in  std_logic_vector(15 downto 0);  -- Sector count (0=1)
        blk_cmd_ready       : out std_logic;

        blk_cpl_valid       : out std_logic;
        blk_cpl_status      : out std_logic_vector(7 downto 0);

        -- Data streaming (AXI-Stream style, 128-bit fixed width)
        blk_wr_data         : in  std_logic_vector(127 downto 0);
        blk_wr_valid        : in  std_logic;
        blk_wr_ready        : out std_logic;

        blk_rd_data         : out std_logic_vector(127 downto 0);
        blk_rd_valid        : out std_logic;
        blk_rd_ready        : in  std_logic;

        -----------------------------------------------------------------------
        -- ONFI NAND PHY Signals (active when G_PHY_TYPE = PHY_ONFI)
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
        nand_dq_t           : out std_logic;  -- Tristate enable (active high = input)

        -----------------------------------------------------------------------
        -- QSPI NOR Flash Signals (active when G_PHY_TYPE = PHY_QSPI)
        -----------------------------------------------------------------------
        spi_sclk            : out std_logic;
        spi_cs_n            : out std_logic;
        spi_io_o            : out std_logic_vector(3 downto 0);
        spi_io_i            : in  std_logic_vector(3 downto 0) := "0000";
        spi_io_t            : out std_logic_vector(3 downto 0)
    );
end entity flash_ctrl;

architecture rtl of flash_ctrl is

    -- Derived constants
    constant SECTORS_PER_PAGE   : natural := G_PAGE_SIZE / G_SECTOR_SIZE;
    constant TOTAL_SECTORS      : natural := G_BLOCKS * G_PAGES_PER_BLOCK * SECTORS_PER_PAGE;
    constant WORDS_PER_SECTOR   : natural := G_SECTOR_SIZE / 16;  -- 128-bit = 16 bytes
    constant WORDS_PER_PAGE     : natural := G_PAGE_SIZE / 16;

    ---------------------------------------------------------------------------
    -- Reset Synchronizer (2FF for metastability protection)
    ---------------------------------------------------------------------------
    signal rst_sync_ff1     : std_logic := '1';
    signal rst_sync_ff2     : std_logic := '1';
    signal rst_sync         : std_logic := '1';

    -- State machine
    type state_t is (
        ST_IDLE,
        ST_READ_START,
        ST_READ_DATA,
        ST_READ_WAIT,       -- Wait 1 cycle for RAM read pipeline after addr advance
        ST_WRITE_START,
        ST_WRITE_DATA,
        ST_ERASE,
        ST_COMPLETE,
        -- ONFI-specific states
        ST_ONFI_CMD,
        ST_ONFI_WAIT_CPL,
        ST_ONFI_READ_STREAM,
        ST_ONFI_WRITE_STREAM,
        ST_ONFI_NEXT_PAGE
    );
    signal state            : state_t := ST_IDLE;

    -- Latched command
    signal lat_opcode       : std_logic_vector(1 downto 0);
    signal lat_lba          : unsigned(47 downto 0);

    -- Transfer counters (widened to handle larger transfers)
    signal word_cnt         : unsigned(19 downto 0);  -- Words transferred
    signal total_words      : unsigned(19 downto 0);  -- Total words to transfer

    -- ONFI page-level tracking
    signal sectors_done     : unsigned(15 downto 0);   -- Sectors completed so far
    signal sectors_total    : unsigned(15 downto 0);   -- Total sectors to process

    -- Read handshake: valid must be visible for 1 cycle before checking ready
    signal rd_presenting    : std_logic := '0';

    -- Completion status
    signal cpl_status_r     : std_logic_vector(7 downto 0);

    ---------------------------------------------------------------------------
    -- RAM Backend (for testing) — signals at arch scope for FSM access
    ---------------------------------------------------------------------------
    constant RAM_DEPTH      : natural := TOTAL_SECTORS * WORDS_PER_SECTOR;

    signal ram_addr         : natural range 0 to RAM_DEPTH-1 := 0;
    signal ram_wdata        : std_logic_vector(127 downto 0);
    signal ram_wen          : std_logic := '0';
    signal ram_rdata        : std_logic_vector(127 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- ONFI Backend Interface Signals
    ---------------------------------------------------------------------------
    signal onfi_phy_cmd_valid   : std_logic := '0';
    signal onfi_phy_cmd_opcode  : std_logic_vector(3 downto 0) := (others => '0');
    signal onfi_phy_cmd_addr    : std_logic_vector(47 downto 0) := (others => '0');
    signal onfi_phy_cmd_ready   : std_logic := '0';

    signal onfi_phy_wr_data     : std_logic_vector(127 downto 0) := (others => '0');
    signal onfi_phy_wr_valid    : std_logic := '0';
    signal onfi_phy_wr_ready    : std_logic := '0';

    signal onfi_phy_rd_data     : std_logic_vector(127 downto 0) := (others => '0');
    signal onfi_phy_rd_valid    : std_logic := '0';
    signal onfi_phy_rd_ready    : std_logic := '0';

    signal onfi_phy_cpl_valid   : std_logic := '0';
    signal onfi_phy_cpl_status  : std_logic_vector(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- QSPI Backend Interface Signals
    ---------------------------------------------------------------------------
    signal qspi_phy_cmd_valid   : std_logic := '0';
    signal qspi_phy_cmd_opcode  : std_logic_vector(3 downto 0) := (others => '0');
    signal qspi_phy_cmd_addr    : std_logic_vector(47 downto 0) := (others => '0');
    signal qspi_phy_cmd_ready   : std_logic := '0';

    signal qspi_phy_wr_data     : std_logic_vector(127 downto 0) := (others => '0');
    signal qspi_phy_wr_valid    : std_logic := '0';
    signal qspi_phy_wr_ready    : std_logic := '0';

    signal qspi_phy_rd_data     : std_logic_vector(127 downto 0) := (others => '0');
    signal qspi_phy_rd_valid    : std_logic := '0';
    signal qspi_phy_rd_ready    : std_logic := '0';

    signal qspi_phy_cpl_valid   : std_logic := '0';
    signal qspi_phy_cpl_status  : std_logic_vector(7 downto 0) := (others => '0');

begin

    ---------------------------------------------------------------------------
    -- Reset Synchronizer Process (async assert, sync deassert)
    ---------------------------------------------------------------------------
    p_rst_sync : process(clk, rst)
    begin
        if rst = '1' then
            rst_sync_ff1 <= '1';
            rst_sync_ff2 <= '1';
            rst_sync     <= '1';
        elsif rising_edge(clk) then
            rst_sync_ff1 <= '0';
            rst_sync_ff2 <= rst_sync_ff1;
            rst_sync     <= rst_sync_ff2;
        end if;
    end process p_rst_sync;

    ---------------------------------------------------------------------------
    -- RAM Backend Implementation (for PHY_RAM)
    ---------------------------------------------------------------------------
    gen_ram_backend : if G_PHY_TYPE = PHY_RAM generate
        type ram_t is array (0 to RAM_DEPTH-1) of std_logic_vector(127 downto 0);
        signal media_ram : ram_t := (others => (others => '0'));
    begin
        -- RAM access (write-first, synchronous read)
        process(clk)
        begin
            if rising_edge(clk) then
                if ram_wen = '1' and ram_addr < RAM_DEPTH then
                    media_ram(ram_addr) <= ram_wdata;
                end if;
                if ram_addr < RAM_DEPTH then
                    ram_rdata <= media_ram(ram_addr);
                else
                    ram_rdata <= (others => '0');
                end if;
            end if;
        end process;
    end generate;

    ---------------------------------------------------------------------------
    -- ONFI Backend (for PHY_ONFI)
    ---------------------------------------------------------------------------
    gen_onfi_backend : if G_PHY_TYPE = PHY_ONFI generate
        u_onfi : entity work.onfi_backend
            generic map (
                G_PAGE_SIZE         => G_PAGE_SIZE,
                G_PAGES_PER_BLOCK   => G_PAGES_PER_BLOCK,
                G_BLOCKS            => G_BLOCKS,
                G_ONFI_MODE         => G_ONFI_MODE
            )
            port map (
                clk                 => clk,
                rst                 => rst_sync,
                phy_cmd_valid       => onfi_phy_cmd_valid,
                phy_cmd_opcode      => onfi_phy_cmd_opcode,
                phy_cmd_addr        => onfi_phy_cmd_addr,
                phy_cmd_ready       => onfi_phy_cmd_ready,
                phy_wr_data         => onfi_phy_wr_data,
                phy_wr_valid        => onfi_phy_wr_valid,
                phy_wr_ready        => onfi_phy_wr_ready,
                phy_rd_data         => onfi_phy_rd_data,
                phy_rd_valid        => onfi_phy_rd_valid,
                phy_rd_ready        => onfi_phy_rd_ready,
                phy_cpl_valid       => onfi_phy_cpl_valid,
                phy_cpl_status      => onfi_phy_cpl_status,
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
    end generate;

    gen_no_onfi : if G_PHY_TYPE /= PHY_ONFI generate
        nand_ce_n <= '1';
        nand_we_n <= '1';
        nand_re_n <= '1';
        nand_ale  <= '0';
        nand_cle  <= '0';
        nand_wp_n <= '1';
        nand_dq_o <= (others => '0');
        nand_dq_t <= '1';
    end generate;

    ---------------------------------------------------------------------------
    -- QSPI Backend (for PHY_QSPI)
    ---------------------------------------------------------------------------
    gen_qspi_backend : if G_PHY_TYPE = PHY_QSPI generate
        u_qspi : entity work.qspi_backend
            generic map (
                G_PAGE_SIZE       => G_PAGE_SIZE,
                G_PAGES_PER_BLOCK => G_PAGES_PER_BLOCK,
                G_BLOCKS          => G_BLOCKS,
                G_CLK_DIV         => G_QSPI_CLK_DIV,
                G_FLASH_OFFSET    => G_FLASH_OFFSET
            )
            port map (
                clk               => clk,
                rst               => rst_sync,
                phy_cmd_valid     => qspi_phy_cmd_valid,
                phy_cmd_opcode    => qspi_phy_cmd_opcode,
                phy_cmd_addr      => qspi_phy_cmd_addr,
                phy_cmd_ready     => qspi_phy_cmd_ready,
                phy_wr_data       => qspi_phy_wr_data,
                phy_wr_valid      => qspi_phy_wr_valid,
                phy_wr_ready      => qspi_phy_wr_ready,
                phy_rd_data       => qspi_phy_rd_data,
                phy_rd_valid      => qspi_phy_rd_valid,
                phy_rd_ready      => qspi_phy_rd_ready,
                phy_cpl_valid     => qspi_phy_cpl_valid,
                phy_cpl_status    => qspi_phy_cpl_status,
                spi_sclk          => spi_sclk,
                spi_cs_n          => spi_cs_n,
                spi_io_o          => spi_io_o,
                spi_io_i          => spi_io_i,
                spi_io_t          => spi_io_t
            );

        -- Bridge FSM signals (onfi_phy_*) to QSPI backend
        -- FSM reuses the same onfi_phy_* signal names for both ONFI and QSPI
        qspi_phy_cmd_valid  <= onfi_phy_cmd_valid;
        qspi_phy_cmd_opcode <= onfi_phy_cmd_opcode;
        qspi_phy_cmd_addr   <= onfi_phy_cmd_addr;
        onfi_phy_cmd_ready  <= qspi_phy_cmd_ready;

        qspi_phy_wr_data    <= onfi_phy_wr_data;
        qspi_phy_wr_valid   <= onfi_phy_wr_valid;
        onfi_phy_wr_ready   <= qspi_phy_wr_ready;

        onfi_phy_rd_data    <= qspi_phy_rd_data;
        onfi_phy_rd_valid   <= qspi_phy_rd_valid;
        qspi_phy_rd_ready   <= onfi_phy_rd_ready;

        onfi_phy_cpl_valid  <= qspi_phy_cpl_valid;
        onfi_phy_cpl_status <= qspi_phy_cpl_status;
    end generate;

    gen_no_qspi : if G_PHY_TYPE /= PHY_QSPI generate
        spi_sclk <= '0';
        spi_cs_n <= '1';
        spi_io_o <= (others => '0');
        spi_io_t <= "1111";
    end generate;

    ---------------------------------------------------------------------------
    -- Main State Machine
    ---------------------------------------------------------------------------
    process(clk)
        variable next_addr  : natural;
        variable lba_addr   : natural;
        variable page_addr  : unsigned(23 downto 0);
        variable cur_lba    : unsigned(47 downto 0);
    begin
        if rising_edge(clk) then
            if rst_sync = '1' then
                state <= ST_IDLE;
                blk_cmd_ready <= '0';
                blk_cpl_valid <= '0';
                blk_cpl_status <= (others => '0');
                blk_rd_data <= (others => '0');
                blk_rd_valid <= '0';
                blk_wr_ready <= '0';
                cpl_status_r <= (others => '0');
                rd_presenting <= '0';
                ram_wen <= '0';
                ram_addr <= 0;
                word_cnt <= (others => '0');
                total_words <= (others => '0');
                onfi_phy_cmd_valid <= '0';
                onfi_phy_cmd_opcode <= (others => '0');
                onfi_phy_cmd_addr <= (others => '0');
                onfi_phy_wr_valid <= '0';
                onfi_phy_wr_data <= (others => '0');
                onfi_phy_rd_ready <= '0';
                sectors_done <= (others => '0');
                sectors_total <= (others => '0');
            else
                -- Defaults
                ram_wen <= '0';
                blk_cpl_valid <= '0';
                blk_rd_valid <= '0';

                case state is
                    when ST_IDLE =>
                        blk_cmd_ready <= '1';
                        blk_wr_ready <= '0';
                        onfi_phy_cmd_valid <= '0';

                        if blk_cmd_valid = '1' then
                            lat_opcode <= blk_cmd_opcode;
                            lat_lba <= unsigned(blk_cmd_lba);
                            blk_cmd_ready <= '0';
                            word_cnt <= (others => '0');
                            -- Total words = (count+1) * words_per_sector (widened to 20-bit)
                            total_words <= resize((unsigned(blk_cmd_count) + 1) * WORDS_PER_SECTOR, 20);
                            sectors_done <= (others => '0');
                            sectors_total <= unsigned(blk_cmd_count) + 1;

                            -- LBA range check
                            if unsigned(blk_cmd_lba) + unsigned(blk_cmd_count) + 1 > TOTAL_SECTORS then
                                cpl_status_r <= BLK_STATUS_ERR_LBA;
                                state <= ST_COMPLETE;
                            elsif G_PHY_TYPE = PHY_ONFI or G_PHY_TYPE = PHY_QSPI then
                                -- ONFI path: translate to page-level operations
                                if blk_cmd_opcode = BLK_OP_READ or blk_cmd_opcode = BLK_OP_WRITE then
                                    -- Calculate first page address from LBA
                                    -- page_addr = LBA / SECTORS_PER_PAGE
                                    page_addr := resize(unsigned(blk_cmd_lba(23 downto 0)) / SECTORS_PER_PAGE, 24);
                                    onfi_phy_cmd_addr <= x"000000" & std_logic_vector(page_addr);
                                    if blk_cmd_opcode = BLK_OP_READ then
                                        onfi_phy_cmd_opcode <= PHY_OP_READ_PAGE;
                                    else
                                        onfi_phy_cmd_opcode <= PHY_OP_PROG_PAGE;
                                    end if;
                                    state <= ST_ONFI_CMD;
                                elsif blk_cmd_opcode = BLK_OP_ERASE then
                                    -- Erase: calculate block address
                                    page_addr := resize(unsigned(blk_cmd_lba(23 downto 0)) / SECTORS_PER_PAGE, 24);
                                    onfi_phy_cmd_addr <= x"000000" & std_logic_vector(page_addr);
                                    onfi_phy_cmd_opcode <= PHY_OP_ERASE_BLK;
                                    state <= ST_ONFI_CMD;
                                elsif blk_cmd_opcode = BLK_OP_FLUSH then
                                    cpl_status_r <= BLK_STATUS_OK;
                                    state <= ST_COMPLETE;
                                else
                                    cpl_status_r <= BLK_STATUS_ERR_ABORT;
                                    state <= ST_COMPLETE;
                                end if;
                            elsif blk_cmd_opcode = BLK_OP_READ then
                                -- RAM path: Truncate 48-bit LBA to needed width (range-checked above)
                                lba_addr := safe_to_nat(blk_cmd_lba(19 downto 0));
                                ram_addr <= lba_addr * WORDS_PER_SECTOR;
                                state <= ST_READ_START;
                            elsif blk_cmd_opcode = BLK_OP_WRITE then
                                lba_addr := safe_to_nat(blk_cmd_lba(19 downto 0));
                                ram_addr <= lba_addr * WORDS_PER_SECTOR;
                                state <= ST_WRITE_START;
                            elsif blk_cmd_opcode = BLK_OP_ERASE then
                                -- Erase is a no-op for RAM backend
                                cpl_status_r <= BLK_STATUS_OK;
                                state <= ST_COMPLETE;
                            elsif blk_cmd_opcode = BLK_OP_FLUSH then
                                -- Flush is immediate for RAM backend
                                cpl_status_r <= BLK_STATUS_OK;
                                state <= ST_COMPLETE;
                            else
                                cpl_status_r <= BLK_STATUS_ERR_ABORT;
                                state <= ST_COMPLETE;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- RAM backend states (unchanged)
                    -----------------------------------------------------------
                    when ST_READ_START =>
                        -- Wait one cycle for RAM data to be valid
                        rd_presenting <= '0';
                        state <= ST_READ_DATA;

                    when ST_READ_DATA =>
                        -- Stream data from RAM
                        blk_rd_valid <= '1';
                        blk_rd_data <= ram_rdata;

                        -- First cycle: present valid, skip ready check so
                        -- consumer can observe valid='1' before we act on
                        -- a stale ready from a previous state.
                        if rd_presenting = '0' then
                            rd_presenting <= '1';
                        elsif blk_rd_ready = '1' then
                            blk_rd_valid <= '0';  -- Kill stale valid (last-assignment-wins)
                            rd_presenting <= '0';
                            word_cnt <= word_cnt + 1;

                            if word_cnt = total_words - 1 then
                                cpl_status_r <= BLK_STATUS_OK;
                                state <= ST_COMPLETE;
                            else
                                -- Advance address; wait 1 cycle for
                                -- synchronous RAM read pipeline to settle
                                next_addr := ram_addr + 1;
                                ram_addr <= next_addr;
                                state <= ST_READ_WAIT;
                            end if;
                        end if;

                    when ST_READ_WAIT =>
                        -- Wait 1 cycle for ram_rdata to reflect new ram_addr
                        state <= ST_READ_DATA;

                    when ST_WRITE_START =>
                        blk_wr_ready <= '1';
                        state <= ST_WRITE_DATA;

                    when ST_WRITE_DATA =>
                        blk_wr_ready <= '1';

                        -- Advance address from PREVIOUS write (pipelined)
                        if ram_wen = '1' then
                            ram_addr <= ram_addr + 1;
                        end if;

                        if blk_wr_valid = '1' then
                            ram_wdata <= blk_wr_data;
                            ram_wen <= '1';
                            word_cnt <= word_cnt + 1;

                            if word_cnt = total_words - 1 then
                                blk_wr_ready <= '0';
                                cpl_status_r <= BLK_STATUS_OK;
                                state <= ST_COMPLETE;
                            end if;
                        else
                            ram_wen <= '0';
                        end if;

                    when ST_ERASE =>
                        cpl_status_r <= BLK_STATUS_OK;
                        state <= ST_COMPLETE;

                    -----------------------------------------------------------
                    -- ONFI backend states
                    -----------------------------------------------------------
                    when ST_ONFI_CMD =>
                        -- Issue PHY command and wait for handshake
                        onfi_phy_cmd_valid <= '1';

                        if onfi_phy_cmd_valid = '1' and onfi_phy_cmd_ready = '1' then
                            onfi_phy_cmd_valid <= '0';

                            if lat_opcode = BLK_OP_READ then
                                -- Prepare to stream read data from backend to host
                                onfi_phy_rd_ready <= '1';
                                state <= ST_ONFI_READ_STREAM;
                            elsif lat_opcode = BLK_OP_WRITE then
                                -- Prepare to stream write data from host to backend
                                state <= ST_ONFI_WRITE_STREAM;
                            else
                                -- Erase/other: wait for completion
                                state <= ST_ONFI_WAIT_CPL;
                            end if;
                        end if;

                    when ST_ONFI_READ_STREAM =>
                        -- Transparent bridge: pass data from PHY backend to host
                        blk_rd_valid <= onfi_phy_rd_valid;
                        blk_rd_data <= onfi_phy_rd_data;
                        onfi_phy_rd_ready <= blk_rd_ready;

                        -- Count accepted words
                        if onfi_phy_rd_valid = '1' and blk_rd_ready = '1' then
                            word_cnt <= word_cnt + 1;
                        end if;

                        -- Check for PHY completion (page done)
                        if onfi_phy_cpl_valid = '1' then
                            onfi_phy_rd_ready <= '0';
                            if onfi_phy_cpl_status /= BLK_STATUS_OK then
                                cpl_status_r <= onfi_phy_cpl_status;
                                state <= ST_COMPLETE;
                            else
                                -- Count completed sectors
                                sectors_done <= sectors_done + SECTORS_PER_PAGE;
                                state <= ST_ONFI_NEXT_PAGE;
                            end if;
                        end if;

                    when ST_ONFI_WRITE_STREAM =>
                        -- Transparent bridge: pass data from host to PHY backend
                        onfi_phy_wr_valid <= blk_wr_valid;
                        onfi_phy_wr_data <= blk_wr_data;
                        blk_wr_ready <= onfi_phy_wr_ready;

                        -- Count accepted words
                        if blk_wr_valid = '1' and onfi_phy_wr_ready = '1' then
                            word_cnt <= word_cnt + 1;
                        end if;

                        -- Check for PHY completion (page programmed)
                        if onfi_phy_cpl_valid = '1' then
                            blk_wr_ready <= '0';
                            onfi_phy_wr_valid <= '0';
                            if onfi_phy_cpl_status /= BLK_STATUS_OK then
                                cpl_status_r <= onfi_phy_cpl_status;
                                state <= ST_COMPLETE;
                            else
                                sectors_done <= sectors_done + SECTORS_PER_PAGE;
                                state <= ST_ONFI_NEXT_PAGE;
                            end if;
                        end if;

                    when ST_ONFI_NEXT_PAGE =>
                        -- Check if more pages needed
                        if sectors_done >= sectors_total then
                            cpl_status_r <= BLK_STATUS_OK;
                            state <= ST_COMPLETE;
                        else
                            -- Calculate next page address
                            cur_lba := lat_lba + sectors_done;
                            page_addr := resize(cur_lba(23 downto 0) / SECTORS_PER_PAGE, 24);
                            onfi_phy_cmd_addr <= x"000000" & std_logic_vector(page_addr);
                            state <= ST_ONFI_CMD;
                        end if;

                    when ST_ONFI_WAIT_CPL =>
                        -- Wait for erase/other completion
                        if onfi_phy_cpl_valid = '1' then
                            cpl_status_r <= onfi_phy_cpl_status;
                            state <= ST_COMPLETE;
                        end if;

                    -----------------------------------------------------------
                    -- Common completion
                    -----------------------------------------------------------
                    when ST_COMPLETE =>
                        blk_cpl_valid <= '1';
                        blk_cpl_status <= cpl_status_r;
                        blk_wr_ready <= '0';
                        onfi_phy_rd_ready <= '0';
                        onfi_phy_wr_valid <= '0';
                        state <= ST_IDLE;

                    when others =>
                        state <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

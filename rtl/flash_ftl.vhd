-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- flash_ftl.vhd
-- Standard: VHDL-2008
-- Flash Translation Layer: page-level mapping with out-of-place writes and GC
-- Sits between nvme_media_adapter and flash_ctrl, same blk_* interface on both sides.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.flash_ftl_pkg.all;
use work.safe_numeric_pkg.all;

entity flash_ftl is
    generic (
        G_PAGE_SIZE       : natural := 4096;
        G_PAGES_PER_BLOCK : natural := 64;
        G_BLOCKS          : natural := 4096;
        G_SECTOR_SIZE     : natural := 512;
        G_RESERVE_BLOCKS  : natural := 4
    );
    port (
        clk               : in  std_logic;
        rst               : in  std_logic;
        -- Upstream (logical) -- from nvme_media_adapter
        log_m             : in  blk_master_t;
        log_s             : out blk_slave_t;
        -- Downstream (physical) -- to flash_ctrl
        phy_m             : out blk_master_t;
        phy_s             : in  blk_slave_t
    );
end entity flash_ftl;

architecture rtl of flash_ftl is

    -- Derived constants
    constant SECTORS_PER_PAGE : natural := G_PAGE_SIZE / G_SECTOR_SIZE;
    constant TOTAL_PAGES      : natural := G_BLOCKS * G_PAGES_PER_BLOCK;
    constant WORDS_PER_PAGE   : natural := G_PAGE_SIZE / 16;  -- 128-bit words
    constant WORDS_PER_SECTOR : natural := G_SECTOR_SIZE / 16;
    -- GC trigger threshold
    constant GC_THRESHOLD     : natural := G_RESERVE_BLOCKS * G_PAGES_PER_BLOCK;

    -- FSM states
    type state_t is (
        FTL_IDLE,
        -- Read path
        FTL_READ_LOOKUP,
        FTL_READ_ZERO,
        FTL_READ_ISSUE,
        FTL_READ_STREAM,
        FTL_READ_CPL,
        -- Write path
        FTL_WRITE_ALLOC,
        FTL_WRITE_ISSUE,
        FTL_WRITE_STREAM,
        FTL_WRITE_CPL,
        -- Erase/TRIM path
        FTL_ERASE_INVAL,
        FTL_ERASE_CPL,
        -- Flush path
        FTL_FLUSH_ISSUE,
        FTL_FLUSH_CPL,
        -- GC path
        FTL_GC_SELECT,
        FTL_GC_SCAN,
        FTL_GC_READ_ISSUE,
        FTL_GC_READ_STREAM,
        FTL_GC_READ_CPL,
        FTL_GC_WRITE_ISSUE,
        FTL_GC_WRITE_STREAM,
        FTL_GC_WRITE_CPL,
        FTL_GC_UPDATE_MAP,
        FTL_GC_ERASE_ISSUE,
        FTL_GC_ERASE_CPL,
        FTL_GC_DONE
    );
    signal state : state_t := FTL_IDLE;

    -- Page map: logical page -> physical page
    signal page_map : page_map_t(0 to TOTAL_PAGES-1) := (others => FTL_INVALID_PAGE);

    -- Reverse map: physical page -> logical page (for GC)
    signal rev_map  : rev_map_t(0 to TOTAL_PAGES-1) := (others => FTL_INVALID_PAGE);

    -- Block valid count
    signal blk_valid : block_valid_cnt_t(0 to G_BLOCKS-1) := (others => (others => '0'));

    -- Free page tracking
    signal free_pages    : unsigned(23 downto 0) := to_unsigned(TOTAL_PAGES, 24);
    signal next_free_ptr : unsigned(23 downto 0) := (others => '0');

    -- Latched command
    signal lat_opcode  : std_logic_vector(1 downto 0);
    signal lat_lba     : unsigned(47 downto 0);
    signal lat_count   : unsigned(15 downto 0);

    -- Current physical page for the operation
    signal cur_log_page  : unsigned(23 downto 0);
    signal cur_phy_page  : unsigned(23 downto 0);

    -- Transfer counters
    signal sectors_done  : unsigned(15 downto 0);
    signal sectors_total : unsigned(15 downto 0);
    signal word_cnt      : unsigned(19 downto 0);
    signal total_words   : unsigned(19 downto 0);

    -- Read-zero counter
    signal zero_words_left : unsigned(19 downto 0);

    -- GC state
    signal gc_victim_blk      : unsigned(15 downto 0);
    signal gc_scan_page       : unsigned(15 downto 0);
    signal gc_log_page        : unsigned(23 downto 0);
    signal gc_new_phy         : unsigned(23 downto 0);
    signal gc_buf_idx         : unsigned(7 downto 0);
    signal gc_return_to_write : std_logic := '0';

    -- Page buffer for GC copy (inferred as BRAM via synchronous read)
    type page_buf_t is array(0 to WORDS_PER_PAGE-1) of std_logic_vector(127 downto 0);
    signal gc_page_buf : page_buf_t := (others => (others => '0'));

    -- Registered read output from gc_page_buf (enables BRAM inference)
    signal gc_buf_rdata      : std_logic_vector(127 downto 0) := (others => '0');
    signal gc_buf_data_valid : std_logic := '0';

    -- Registered outputs for non-streaming signals
    signal cmd_ready_r   : std_logic := '0';
    signal cpl_valid_r   : std_logic := '0';
    signal cpl_status_r  : std_logic_vector(7 downto 0) := (others => '0');

    signal phy_cmd_valid_r  : std_logic := '0';
    signal phy_cmd_opcode_r : std_logic_vector(1 downto 0) := (others => '0');
    signal phy_cmd_lba_r    : std_logic_vector(47 downto 0) := (others => '0');
    signal phy_cmd_count_r  : std_logic_vector(15 downto 0) := (others => '0');

    -- Read-zero registered outputs
    signal zero_rd_valid_r : std_logic := '0';

begin

    ---------------------------------------------------------------------------
    -- Combinational data bridge (same-cycle visibility for handshakes)
    -- These MUST be concurrent assignments, not in the clocked process.
    ---------------------------------------------------------------------------

    -- Read bridge: flash_ctrl rd -> upstream rd (only in FTL_READ_STREAM)
    log_s.rd_valid <= phy_s.rd_valid when state = FTL_READ_STREAM else
                      zero_rd_valid_r when state = FTL_READ_ZERO else
                      '0';
    log_s.rd_data  <= phy_s.rd_data when state = FTL_READ_STREAM else
                      (others => '0');
    phy_m.rd_ready <= log_m.rd_ready when state = FTL_READ_STREAM else
                      '1' when state = FTL_GC_READ_STREAM else
                      '0';

    -- Write bridge: upstream wr -> flash_ctrl wr (only in FTL_WRITE_STREAM)
    phy_m.wr_valid <= log_m.wr_valid when state = FTL_WRITE_STREAM else
                      gc_buf_data_valid when state = FTL_GC_WRITE_STREAM else
                      '0';
    phy_m.wr_data  <= log_m.wr_data when state = FTL_WRITE_STREAM else
                      gc_buf_rdata when state = FTL_GC_WRITE_STREAM else
                      (others => '0');
    log_s.wr_ready <= phy_s.wr_ready when state = FTL_WRITE_STREAM else '0';

    -- Command interface (registered)
    log_s.cmd_ready <= cmd_ready_r;
    log_s.cpl_valid <= cpl_valid_r;
    log_s.cpl_status <= cpl_status_r;

    phy_m.cmd_valid  <= phy_cmd_valid_r;
    phy_m.cmd_opcode <= phy_cmd_opcode_r;
    phy_m.cmd_lba    <= phy_cmd_lba_r;
    phy_m.cmd_count  <= phy_cmd_count_r;

    ---------------------------------------------------------------------------
    -- Main FSM (clocked)
    ---------------------------------------------------------------------------
    process(clk)
        variable v_log_page  : unsigned(23 downto 0);
        variable v_phy_page  : unsigned(23 downto 0);
        variable v_old_phy   : unsigned(23 downto 0);
        variable v_old_blk   : unsigned(15 downto 0);
        variable v_new_blk   : unsigned(15 downto 0);
        variable v_phy_lba   : unsigned(47 downto 0);
        variable v_best_blk  : unsigned(15 downto 0);
        variable v_best_cnt  : unsigned(15 downto 0);
        variable v_phy_abs   : unsigned(23 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state <= FTL_IDLE;
                cmd_ready_r <= '0';
                cpl_valid_r <= '0';
                cpl_status_r <= (others => '0');
                phy_cmd_valid_r <= '0';
                phy_cmd_opcode_r <= (others => '0');
                phy_cmd_lba_r <= (others => '0');
                phy_cmd_count_r <= (others => '0');
                zero_rd_valid_r <= '0';
                free_pages <= to_unsigned(TOTAL_PAGES, 24);
                next_free_ptr <= (others => '0');
                sectors_done <= (others => '0');
                sectors_total <= (others => '0');
                word_cnt <= (others => '0');
                total_words <= (others => '0');
                zero_words_left <= (others => '0');
                gc_return_to_write <= '0';
                gc_buf_idx <= (others => '0');
                gc_buf_data_valid <= '0';
            else
                -- Synchronous read from gc_page_buf (enables BRAM inference)
                gc_buf_rdata <= gc_page_buf(safe_to_nat(gc_buf_idx));

                -- Default: pulse-clear completion to upstream
                cpl_valid_r <= '0';
                -- NOTE: phy_cmd_valid_r is NOT defaulted to '0'.
                -- Each _ISSUE state explicitly manages it using the
                -- registered-valid handshake pattern: only check ready
                -- when phy_cmd_valid_r is already '1' from a previous
                -- clock edge (guaranteeing downstream saw valid).

                case state is

                ---------------------------------------------------------------
                -- IDLE
                ---------------------------------------------------------------
                when FTL_IDLE =>
                    cmd_ready_r <= '1';
                    zero_rd_valid_r <= '0';
                    phy_cmd_valid_r <= '0';

                    if log_m.cmd_valid = '1' then
                        cmd_ready_r <= '0';
                        lat_opcode <= log_m.cmd_opcode;
                        lat_lba <= unsigned(log_m.cmd_lba);
                        lat_count <= unsigned(log_m.cmd_count);
                        sectors_done <= (others => '0');
                        sectors_total <= unsigned(log_m.cmd_count) + 1;
                        word_cnt <= (others => '0');
                        total_words <= resize(
                            (unsigned(log_m.cmd_count) + 1) * WORDS_PER_SECTOR, 20);

                        if log_m.cmd_opcode = BLK_OP_READ then
                            state <= FTL_READ_LOOKUP;
                        elsif log_m.cmd_opcode = BLK_OP_WRITE then
                            if free_pages <= GC_THRESHOLD then
                                gc_return_to_write <= '1';
                                state <= FTL_GC_SELECT;
                            else
                                state <= FTL_WRITE_ALLOC;
                            end if;
                        elsif log_m.cmd_opcode = BLK_OP_ERASE then
                            state <= FTL_ERASE_INVAL;
                        elsif log_m.cmd_opcode = BLK_OP_FLUSH then
                            state <= FTL_FLUSH_ISSUE;
                        else
                            state <= FTL_FLUSH_ISSUE;
                        end if;
                    end if;

                ---------------------------------------------------------------
                -- READ PATH
                ---------------------------------------------------------------
                when FTL_READ_LOOKUP =>
                    v_log_page := resize(
                        (lat_lba + sectors_done) / SECTORS_PER_PAGE, 24);
                    cur_log_page <= v_log_page;
                    v_phy_page := page_map(safe_to_nat(v_log_page));
                    cur_phy_page <= v_phy_page;

                    if v_phy_page = FTL_INVALID_PAGE then
                        zero_words_left <= resize(
                            (sectors_total - sectors_done) * WORDS_PER_SECTOR, 20);
                        zero_rd_valid_r <= '1';
                        state <= FTL_READ_ZERO;
                    else
                        state <= FTL_READ_ISSUE;
                    end if;

                when FTL_READ_ZERO =>
                    -- rd_valid/rd_data driven by concurrent assignments
                    -- Count handshakes
                    if log_m.rd_ready = '1' and zero_rd_valid_r = '1' then
                        word_cnt <= word_cnt + 1;
                        zero_words_left <= zero_words_left - 1;

                        if zero_words_left = 1 then
                            zero_rd_valid_r <= '0';
                            sectors_done <= sectors_total;
                            state <= FTL_READ_CPL;
                        end if;
                    end if;

                when FTL_READ_ISSUE =>
                    v_phy_lba := resize(cur_phy_page * SECTORS_PER_PAGE, 48);
                    phy_cmd_valid_r <= '1';
                    phy_cmd_opcode_r <= BLK_OP_READ;
                    phy_cmd_lba_r <= std_logic_vector(v_phy_lba);
                    phy_cmd_count_r <= std_logic_vector(sectors_total - sectors_done - 1);

                    if phy_cmd_valid_r = '1' and phy_s.cmd_ready = '1' then
                        phy_cmd_valid_r <= '0';
                        state <= FTL_READ_STREAM;
                    end if;

                when FTL_READ_STREAM =>
                    -- Data bridge is combinational (concurrent assignments above)
                    -- Just count handshakes here
                    if phy_s.rd_valid = '1' and log_m.rd_ready = '1' then
                        word_cnt <= word_cnt + 1;

                        if word_cnt = total_words - 1 then
                            state <= FTL_READ_CPL;
                        end if;
                    end if;

                    -- Check for downstream completion
                    if phy_s.cpl_valid = '1' then
                        if phy_s.cpl_status /= BLK_STATUS_OK then
                            cpl_valid_r <= '1';
                            cpl_status_r <= phy_s.cpl_status;
                            state <= FTL_IDLE;
                        else
                            sectors_done <= sectors_total;
                            state <= FTL_READ_CPL;
                        end if;
                    end if;

                when FTL_READ_CPL =>
                    cpl_valid_r <= '1';
                    cpl_status_r <= BLK_STATUS_OK;
                    state <= FTL_IDLE;

                ---------------------------------------------------------------
                -- WRITE PATH
                ---------------------------------------------------------------
                when FTL_WRITE_ALLOC =>
                    v_log_page := resize(lat_lba / SECTORS_PER_PAGE, 24);
                    cur_log_page <= v_log_page;

                    v_old_phy := page_map(safe_to_nat(v_log_page));
                    if v_old_phy /= FTL_INVALID_PAGE then
                        v_old_blk := resize(v_old_phy / G_PAGES_PER_BLOCK, 16);
                        blk_valid(safe_to_nat(v_old_blk)) <=
                            blk_valid(safe_to_nat(v_old_blk)) - 1;
                        rev_map(safe_to_nat(v_old_phy)) <= FTL_INVALID_PAGE;
                    else
                        free_pages <= free_pages - 1;
                    end if;

                    cur_phy_page <= next_free_ptr;
                    page_map(safe_to_nat(v_log_page)) <= next_free_ptr;
                    rev_map(safe_to_nat(next_free_ptr)) <= v_log_page;

                    v_new_blk := resize(next_free_ptr / G_PAGES_PER_BLOCK, 16);
                    blk_valid(safe_to_nat(v_new_blk)) <=
                        blk_valid(safe_to_nat(v_new_blk)) + 1;

                    if next_free_ptr + 1 < TOTAL_PAGES then
                        next_free_ptr <= next_free_ptr + 1;
                    else
                        next_free_ptr <= (others => '0');
                    end if;

                    state <= FTL_WRITE_ISSUE;

                when FTL_WRITE_ISSUE =>
                    v_phy_lba := resize(cur_phy_page * SECTORS_PER_PAGE, 48);
                    phy_cmd_valid_r <= '1';
                    phy_cmd_opcode_r <= BLK_OP_WRITE;
                    phy_cmd_lba_r <= std_logic_vector(v_phy_lba);
                    phy_cmd_count_r <= std_logic_vector(sectors_total - 1);

                    if phy_cmd_valid_r = '1' and phy_s.cmd_ready = '1' then
                        phy_cmd_valid_r <= '0';
                        state <= FTL_WRITE_STREAM;
                    end if;

                when FTL_WRITE_STREAM =>
                    -- Data bridge is combinational (concurrent assignments above)
                    if log_m.wr_valid = '1' and phy_s.wr_ready = '1' then
                        word_cnt <= word_cnt + 1;

                        if word_cnt = total_words - 1 then
                            state <= FTL_WRITE_CPL;
                        end if;
                    end if;

                when FTL_WRITE_CPL =>
                    if phy_s.cpl_valid = '1' then
                        cpl_valid_r <= '1';
                        cpl_status_r <= phy_s.cpl_status;
                        state <= FTL_IDLE;
                    end if;

                ---------------------------------------------------------------
                -- ERASE/TRIM
                ---------------------------------------------------------------
                when FTL_ERASE_INVAL =>
                    v_log_page := resize(
                        (lat_lba + sectors_done) / SECTORS_PER_PAGE, 24);
                    v_old_phy := page_map(safe_to_nat(v_log_page));

                    if v_old_phy /= FTL_INVALID_PAGE then
                        page_map(safe_to_nat(v_log_page)) <= FTL_INVALID_PAGE;
                        rev_map(safe_to_nat(v_old_phy)) <= FTL_INVALID_PAGE;
                        v_old_blk := resize(v_old_phy / G_PAGES_PER_BLOCK, 16);
                        blk_valid(safe_to_nat(v_old_blk)) <=
                            blk_valid(safe_to_nat(v_old_blk)) - 1;
                        free_pages <= free_pages + 1;
                    end if;

                    sectors_done <= sectors_done + SECTORS_PER_PAGE;
                    if sectors_done + SECTORS_PER_PAGE >= sectors_total then
                        state <= FTL_ERASE_CPL;
                    end if;

                when FTL_ERASE_CPL =>
                    cpl_valid_r <= '1';
                    cpl_status_r <= BLK_STATUS_OK;
                    state <= FTL_IDLE;

                ---------------------------------------------------------------
                -- FLUSH
                ---------------------------------------------------------------
                when FTL_FLUSH_ISSUE =>
                    phy_cmd_valid_r <= '1';
                    phy_cmd_opcode_r <= BLK_OP_FLUSH;
                    phy_cmd_lba_r <= (others => '0');
                    phy_cmd_count_r <= (others => '0');

                    if phy_cmd_valid_r = '1' and phy_s.cmd_ready = '1' then
                        phy_cmd_valid_r <= '0';
                        state <= FTL_FLUSH_CPL;
                    end if;

                when FTL_FLUSH_CPL =>
                    if phy_s.cpl_valid = '1' then
                        cpl_valid_r <= '1';
                        cpl_status_r <= phy_s.cpl_status;
                        state <= FTL_IDLE;
                    end if;

                ---------------------------------------------------------------
                -- GC PATH
                ---------------------------------------------------------------
                when FTL_GC_SELECT =>
                    v_best_blk := (others => '0');
                    v_best_cnt := (others => '1');
                    for b in 0 to G_BLOCKS-1 loop
                        if blk_valid(b) < v_best_cnt then
                            v_best_cnt := blk_valid(b);
                            v_best_blk := to_unsigned(b, 16);
                        end if;
                    end loop;
                    gc_victim_blk <= v_best_blk;
                    gc_scan_page <= (others => '0');

                    if v_best_cnt = 0 then
                        state <= FTL_GC_ERASE_ISSUE;
                    else
                        state <= FTL_GC_SCAN;
                    end if;

                when FTL_GC_SCAN =>
                    v_phy_abs := resize(
                        gc_victim_blk * G_PAGES_PER_BLOCK + gc_scan_page, 24);
                    gc_log_page <= rev_map(safe_to_nat(v_phy_abs));

                    if rev_map(safe_to_nat(v_phy_abs)) /= FTL_INVALID_PAGE then
                        gc_new_phy <= next_free_ptr;
                        if next_free_ptr + 1 < TOTAL_PAGES then
                            next_free_ptr <= next_free_ptr + 1;
                        else
                            next_free_ptr <= (others => '0');
                        end if;
                        gc_buf_idx <= (others => '0');
                        state <= FTL_GC_READ_ISSUE;
                    else
                        if gc_scan_page + 1 >= G_PAGES_PER_BLOCK then
                            state <= FTL_GC_ERASE_ISSUE;
                        else
                            gc_scan_page <= gc_scan_page + 1;
                        end if;
                    end if;

                when FTL_GC_READ_ISSUE =>
                    v_phy_abs := resize(
                        gc_victim_blk * G_PAGES_PER_BLOCK + gc_scan_page, 24);
                    v_phy_lba := resize(v_phy_abs * SECTORS_PER_PAGE, 48);
                    phy_cmd_valid_r <= '1';
                    phy_cmd_opcode_r <= BLK_OP_READ;
                    phy_cmd_lba_r <= std_logic_vector(v_phy_lba);
                    phy_cmd_count_r <= std_logic_vector(
                        to_unsigned(SECTORS_PER_PAGE - 1, 16));

                    if phy_cmd_valid_r = '1' and phy_s.cmd_ready = '1' then
                        phy_cmd_valid_r <= '0';
                        state <= FTL_GC_READ_STREAM;
                    end if;

                when FTL_GC_READ_STREAM =>
                    -- rd_ready driven combinationally above (always '1')
                    if phy_s.rd_valid = '1' then
                        gc_page_buf(safe_to_nat(gc_buf_idx)) <= phy_s.rd_data;
                        gc_buf_idx <= gc_buf_idx + 1;

                        if gc_buf_idx = WORDS_PER_PAGE - 1 then
                            state <= FTL_GC_READ_CPL;
                        end if;
                    end if;

                when FTL_GC_READ_CPL =>
                    if phy_s.cpl_valid = '1' then
                        gc_buf_idx <= (others => '0');
                        gc_buf_data_valid <= '0';
                        state <= FTL_GC_WRITE_ISSUE;
                    end if;

                when FTL_GC_WRITE_ISSUE =>
                    v_phy_lba := resize(gc_new_phy * SECTORS_PER_PAGE, 48);
                    phy_cmd_valid_r <= '1';
                    phy_cmd_opcode_r <= BLK_OP_WRITE;
                    phy_cmd_lba_r <= std_logic_vector(v_phy_lba);
                    phy_cmd_count_r <= std_logic_vector(
                        to_unsigned(SECTORS_PER_PAGE - 1, 16));

                    -- Pre-load: gc_buf_rdata loads gc_page_buf(0) during this
                    -- state (takes >=2 cycles), so mark valid for WRITE_STREAM
                    gc_buf_data_valid <= '1';

                    if phy_cmd_valid_r = '1' and phy_s.cmd_ready = '1' then
                        phy_cmd_valid_r <= '0';
                        state <= FTL_GC_WRITE_STREAM;
                    end if;

                when FTL_GC_WRITE_STREAM =>
                    -- wr_valid driven by gc_buf_data_valid (concurrent above)
                    -- wr_data driven by gc_buf_rdata (registered read)
                    if gc_buf_data_valid = '1' and phy_s.wr_ready = '1' then
                        -- Beat transferred; advance index, wait for new data
                        gc_buf_data_valid <= '0';

                        if gc_buf_idx = WORDS_PER_PAGE - 1 then
                            state <= FTL_GC_WRITE_CPL;
                        else
                            gc_buf_idx <= gc_buf_idx + 1;
                        end if;
                    elsif gc_buf_data_valid = '0' then
                        -- 1-cycle pipeline fill: gc_buf_rdata now holds new data
                        gc_buf_data_valid <= '1';
                    end if;

                when FTL_GC_WRITE_CPL =>
                    if phy_s.cpl_valid = '1' then
                        state <= FTL_GC_UPDATE_MAP;
                    end if;

                when FTL_GC_UPDATE_MAP =>
                    page_map(safe_to_nat(gc_log_page)) <= gc_new_phy;
                    rev_map(safe_to_nat(gc_new_phy)) <= gc_log_page;
                    v_phy_abs := resize(
                        gc_victim_blk * G_PAGES_PER_BLOCK + gc_scan_page, 24);
                    rev_map(safe_to_nat(v_phy_abs)) <= FTL_INVALID_PAGE;
                    v_new_blk := resize(gc_new_phy / G_PAGES_PER_BLOCK, 16);
                    blk_valid(safe_to_nat(v_new_blk)) <=
                        blk_valid(safe_to_nat(v_new_blk)) + 1;
                    blk_valid(safe_to_nat(gc_victim_blk)) <=
                        blk_valid(safe_to_nat(gc_victim_blk)) - 1;

                    if gc_scan_page + 1 >= G_PAGES_PER_BLOCK then
                        state <= FTL_GC_ERASE_ISSUE;
                    else
                        gc_scan_page <= gc_scan_page + 1;
                        state <= FTL_GC_SCAN;
                    end if;

                when FTL_GC_ERASE_ISSUE =>
                    v_phy_lba := resize(
                        gc_victim_blk * G_PAGES_PER_BLOCK * SECTORS_PER_PAGE, 48);
                    phy_cmd_valid_r <= '1';
                    phy_cmd_opcode_r <= BLK_OP_ERASE;
                    phy_cmd_lba_r <= std_logic_vector(v_phy_lba);
                    phy_cmd_count_r <= (others => '0');

                    if phy_cmd_valid_r = '1' and phy_s.cmd_ready = '1' then
                        phy_cmd_valid_r <= '0';
                        state <= FTL_GC_ERASE_CPL;
                    end if;

                when FTL_GC_ERASE_CPL =>
                    if phy_s.cpl_valid = '1' then
                        free_pages <= free_pages + G_PAGES_PER_BLOCK;
                        blk_valid(safe_to_nat(gc_victim_blk)) <= (others => '0');
                        state <= FTL_GC_DONE;
                    end if;

                when FTL_GC_DONE =>
                    if gc_return_to_write = '1' then
                        gc_return_to_write <= '0';
                        state <= FTL_WRITE_ALLOC;
                    else
                        state <= FTL_IDLE;
                    end if;

                when others =>
                    state <= FTL_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

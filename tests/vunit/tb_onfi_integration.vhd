-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_onfi_integration.vhd
-- Standard: VHDL-2008
-- End-to-end test of flash_ctrl with PHY_ONFI backend and behavioral NAND model

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.onfi_pkg.all;

entity tb_onfi_integration is
end entity;

architecture tb of tb_onfi_integration is

    constant CLK_PERIOD         : time := 10 ns;
    constant G_PAGE_SIZE        : natural := 4096;
    constant G_PAGES_PER_BLOCK  : natural := 64;
    constant G_BLOCKS           : natural := 4;
    constant G_SECTOR_SIZE      : natural := 512;
    constant G_ONFI_MODE        : natural := 4;

    constant SECTORS_PER_PAGE   : natural := G_PAGE_SIZE / G_SECTOR_SIZE;  -- 8
    constant WORDS_PER_SECTOR   : natural := G_SECTOR_SIZE / 16;           -- 32
    constant WORDS_PER_PAGE     : natural := G_PAGE_SIZE / 16;             -- 256

    signal clk      : std_logic := '0';
    signal rst      : std_logic := '1';

    -- Block device interface
    signal blk_cmd_valid    : std_logic := '0';
    signal blk_cmd_opcode   : std_logic_vector(1 downto 0) := (others => '0');
    signal blk_cmd_lba      : std_logic_vector(47 downto 0) := (others => '0');
    signal blk_cmd_count    : std_logic_vector(15 downto 0) := (others => '0');
    signal blk_cmd_ready    : std_logic;

    signal blk_cpl_valid    : std_logic;
    signal blk_cpl_status   : std_logic_vector(7 downto 0);

    signal blk_wr_data      : std_logic_vector(127 downto 0) := (others => '0');
    signal blk_wr_valid     : std_logic := '0';
    signal blk_wr_ready     : std_logic;

    signal blk_rd_data      : std_logic_vector(127 downto 0);
    signal blk_rd_valid     : std_logic;
    signal blk_rd_ready     : std_logic := '0';

    -- NAND signals
    signal nand_ce_n        : std_logic;
    signal nand_we_n        : std_logic;
    signal nand_re_n        : std_logic;
    signal nand_ale         : std_logic;
    signal nand_cle         : std_logic;
    signal nand_wp_n        : std_logic;
    signal nand_rb_n        : std_logic := '1';
    signal nand_dq_i        : std_logic_vector(7 downto 0) := (others => '0');
    signal nand_dq_o        : std_logic_vector(7 downto 0);
    signal nand_dq_t        : std_logic;

    signal test_done        : boolean := false;

    -- NAND model edge detection and signal history
    signal we_n_prev        : std_logic := '1';
    signal re_n_prev        : std_logic := '1';
    signal cle_prev         : std_logic := '0';
    signal ale_prev         : std_logic := '0';
    signal dq_o_prev        : std_logic_vector(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Behavioral NAND model storage types
    ---------------------------------------------------------------------------
    constant TOTAL_PAGES    : natural := G_BLOCKS * G_PAGES_PER_BLOCK;
    type nand_page_t is array (0 to G_PAGE_SIZE-1) of std_logic_vector(7 downto 0);
    type nand_storage_t is array (0 to TOTAL_PAGES-1) of nand_page_t;

    -- NAND model state
    type nand_state_t is (
        NAND_IDLE,
        NAND_ADDR,
        NAND_DATA_IN,
        NAND_DATA_OUT,
        NAND_BUSY,
        NAND_STATUS_READ
    );
    signal nand_state       : nand_state_t := NAND_IDLE;
    signal nand_cmd_latch   : std_logic_vector(7 downto 0) := (others => '0');
    signal nand_row_addr    : unsigned(23 downto 0) := (others => '0');
    signal nand_col_addr    : unsigned(15 downto 0) := (others => '0');
    signal nand_addr_cycle  : natural := 0;
    signal nand_byte_idx    : natural := 0;
    signal nand_status_byte : std_logic_vector(7 downto 0) := x"E0";
    signal nand_expect_cmd2 : boolean := false;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not test_done else '0';

    -- DUT: flash_ctrl with ONFI backend
    u_dut : entity work.flash_ctrl
        generic map (
            G_PHY_TYPE          => PHY_ONFI,
            G_PAGE_SIZE         => G_PAGE_SIZE,
            G_PAGES_PER_BLOCK   => G_PAGES_PER_BLOCK,
            G_BLOCKS            => G_BLOCKS,
            G_SECTOR_SIZE       => G_SECTOR_SIZE,
            G_ONFI_MODE         => G_ONFI_MODE
        )
        port map (
            clk             => clk,
            rst             => rst,
            blk_cmd_valid   => blk_cmd_valid,
            blk_cmd_opcode  => blk_cmd_opcode,
            blk_cmd_lba     => blk_cmd_lba,
            blk_cmd_count   => blk_cmd_count,
            blk_cmd_ready   => blk_cmd_ready,
            blk_cpl_valid   => blk_cpl_valid,
            blk_cpl_status  => blk_cpl_status,
            blk_wr_data     => blk_wr_data,
            blk_wr_valid    => blk_wr_valid,
            blk_wr_ready    => blk_wr_ready,
            blk_rd_data     => blk_rd_data,
            blk_rd_valid    => blk_rd_valid,
            blk_rd_ready    => blk_rd_ready,
            nand_ce_n       => nand_ce_n,
            nand_we_n       => nand_we_n,
            nand_re_n       => nand_re_n,
            nand_ale        => nand_ale,
            nand_cle        => nand_cle,
            nand_wp_n       => nand_wp_n,
            nand_rb_n       => nand_rb_n,
            nand_dq_i       => nand_dq_i,
            nand_dq_o       => nand_dq_o,
            nand_dq_t       => nand_dq_t
        );

    ---------------------------------------------------------------------------
    -- Behavioral NAND Flash Model
    -- Uses WE# rising edge detection to latch data/commands
    -- Data is captured on WE# rising edge (per ONFI spec)
    ---------------------------------------------------------------------------
    p_nand_model : process(clk)
        variable nand_mem   : nand_storage_t := (others => (others => x"FF"));
        variable page_num   : natural;
        variable busy_timer : natural := 0;
        variable we_rising  : boolean;
        variable re_rising  : boolean;
    begin
        if rising_edge(clk) then
            we_n_prev <= nand_we_n;
            re_n_prev <= nand_re_n;
            cle_prev <= nand_cle;
            ale_prev <= nand_ale;
            dq_o_prev <= nand_dq_o;
            we_rising := (nand_we_n = '1' and we_n_prev = '0');
            re_rising := (nand_re_n = '1' and re_n_prev = '0');

            -- Default: don't drive DQ
            nand_dq_i <= (others => '0');

            -- NAND_BUSY must keep counting regardless of CE#
            -- (real NAND internal program/erase continues after CE# deassert)
            if nand_state = NAND_BUSY then
                if busy_timer > 0 then
                    busy_timer := busy_timer - 1;
                else
                    nand_rb_n <= '1';
                    nand_status_byte <= x"E0";

                    if nand_cmd_latch = NAND_CMD_READ2 then
                        nand_byte_idx <= to_integer(nand_col_addr);
                        nand_state <= NAND_DATA_OUT;
                    elsif nand_cmd_latch = NAND_CMD_ERASE2 then
                        page_num := to_integer(nand_row_addr);
                        for pg in 0 to G_PAGES_PER_BLOCK-1 loop
                            if ((page_num / G_PAGES_PER_BLOCK) * G_PAGES_PER_BLOCK + pg) < TOTAL_PAGES then
                                for b in 0 to G_PAGE_SIZE-1 loop
                                    nand_mem((page_num / G_PAGES_PER_BLOCK) * G_PAGES_PER_BLOCK + pg)(b) := x"FF";
                                end loop;
                            end if;
                        end loop;
                        nand_state <= NAND_IDLE;
                    else
                        nand_state <= NAND_IDLE;
                    end if;
                end if;
            elsif nand_ce_n = '1' then
                nand_state <= NAND_IDLE;
            end if;

            if nand_ce_n = '0' and nand_state /= NAND_BUSY then
                case nand_state is
                    when NAND_IDLE =>
                        -- Latch command on WE# rising edge
                        if we_rising and cle_prev = '1' then
                            nand_cmd_latch <= dq_o_prev;
                            nand_addr_cycle <= 0;
                            nand_byte_idx <= 0;

                            if dq_o_prev = NAND_CMD_READ1 then
                                nand_state <= NAND_ADDR;
                            elsif dq_o_prev = NAND_CMD_PROGRAM1 then
                                nand_state <= NAND_ADDR;
                            elsif dq_o_prev = NAND_CMD_ERASE1 then
                                nand_state <= NAND_ADDR;
                            elsif dq_o_prev = NAND_CMD_RESET then
                                busy_timer := 3;
                                nand_rb_n <= '0';
                                nand_state <= NAND_BUSY;
                            elsif dq_o_prev = NAND_CMD_READ_STATUS then
                                nand_state <= NAND_STATUS_READ;
                            end if;
                        end if;

                    when NAND_ADDR =>
                        if we_rising then
                            if ale_prev = '1' then
                                -- Address byte latched on WE# rising
                                case nand_addr_cycle is
                                    when 0 =>
                                        if nand_cmd_latch = NAND_CMD_ERASE1 then
                                            nand_row_addr(7 downto 0) <= unsigned(dq_o_prev);
                                        else
                                            nand_col_addr(7 downto 0) <= unsigned(dq_o_prev);
                                        end if;
                                    when 1 =>
                                        if nand_cmd_latch = NAND_CMD_ERASE1 then
                                            nand_row_addr(15 downto 8) <= unsigned(dq_o_prev);
                                        else
                                            nand_col_addr(15 downto 8) <= unsigned(dq_o_prev);
                                        end if;
                                    when 2 =>
                                        if nand_cmd_latch = NAND_CMD_ERASE1 then
                                            nand_row_addr(23 downto 16) <= unsigned(dq_o_prev);
                                        else
                                            nand_row_addr(7 downto 0) <= unsigned(dq_o_prev);
                                        end if;
                                    when 3 =>
                                        nand_row_addr(15 downto 8) <= unsigned(dq_o_prev);
                                    when 4 =>
                                        nand_row_addr(23 downto 16) <= unsigned(dq_o_prev);
                                    when others =>
                                        null;
                                end case;
                                nand_addr_cycle <= nand_addr_cycle + 1;
                            elsif cle_prev = '1' then
                                -- CMD2 byte latched on WE# rising
                                if dq_o_prev = NAND_CMD_READ2 then
                                    busy_timer := 5;
                                    nand_rb_n <= '0';
                                    nand_state <= NAND_BUSY;
                                    nand_cmd_latch <= NAND_CMD_READ2;
                                elsif dq_o_prev = NAND_CMD_ERASE2 then
                                    busy_timer := 5;
                                    nand_rb_n <= '0';
                                    nand_state <= NAND_BUSY;
                                    nand_cmd_latch <= NAND_CMD_ERASE2;
                                end if;
                            end if;
                        end if;
                        -- Detect transition to data-in when both ALE and CLE go low
                        -- (for PROGRAM1: PHY skips CMD2 and goes to data write)
                        if nand_ale = '0' and nand_cle = '0' and nand_we_n = '1' then
                            if nand_cmd_latch = NAND_CMD_PROGRAM1 and nand_addr_cycle >= 5 then
                                nand_state <= NAND_DATA_IN;
                            end if;
                        end if;

                    when NAND_DATA_IN =>
                        -- Capture data on WE# rising using previous-cycle values
                        if we_rising then
                            if cle_prev = '0' then
                                -- Data byte
                                page_num := to_integer(nand_row_addr);
                                if page_num < TOTAL_PAGES and nand_byte_idx < G_PAGE_SIZE then
                                    nand_mem(page_num)(nand_byte_idx) := dq_o_prev;
                                    nand_byte_idx <= nand_byte_idx + 1;
                                end if;
                            elsif cle_prev = '1' then
                                -- PROGRAM2 command
                                if dq_o_prev = NAND_CMD_PROGRAM2 then
                                    busy_timer := 5;
                                    nand_rb_n <= '0';
                                    nand_cmd_latch <= NAND_CMD_PROGRAM2;
                                    nand_state <= NAND_BUSY;
                                end if;
                            end if;
                        end if;

                    when NAND_DATA_OUT =>
                        -- Drive data continuously (combinational-like)
                        -- PHY captures via nand_dq_i_sync (1-cycle register)
                        page_num := to_integer(nand_row_addr);
                        if page_num < TOTAL_PAGES and nand_byte_idx < G_PAGE_SIZE then
                            nand_dq_i <= nand_mem(page_num)(nand_byte_idx);
                        else
                            nand_dq_i <= x"FF";
                        end if;
                        if re_rising then
                            nand_byte_idx <= nand_byte_idx + 1;
                        end if;

                    when NAND_BUSY =>
                        -- Handled above (runs regardless of CE#)
                        null;

                    when NAND_STATUS_READ =>
                        if nand_re_n = '0' then
                            nand_dq_i <= nand_status_byte;
                        end if;
                        if we_rising and cle_prev = '1' then
                            nand_state <= NAND_IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process p_nand_model;

    ---------------------------------------------------------------------------
    -- Main Test Process
    ---------------------------------------------------------------------------
    main : process
        variable test_pass  : boolean := true;
        variable timeout    : natural;
        variable word_cnt   : natural;
        variable total_words : natural;
        variable read_word  : std_logic_vector(127 downto 0);
    begin
        report "=== ONFI Integration Test ===";

        -- Reset
        rst <= '1';
        wait for CLK_PERIOD * 10;
        rst <= '0';
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 1: Single-page write (8 sectors = 1 page)
        -----------------------------------------------------------------------
        report "Test 1: Write 1 page (8 sectors) at LBA 0 with pattern 0xA5";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        -- Provide write data (256 words = 1 page)
        total_words := WORDS_PER_PAGE;
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            blk_wr_data <= x"A5A5A5A5A5A5A5A5A5A5A5A5A5A5A5A5";
            blk_wr_valid <= '1';
            wait until rising_edge(clk);
            if blk_wr_ready = '1' then
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 1: Write data timeout" severity failure;
            end if;
        end loop;
        blk_wr_valid <= '0';
        report "Test 1: All " & integer'image(word_cnt) & " words written, waiting for completion";

        -- Wait for completion
        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 1: Completion timeout after " & integer'image(timeout) & " cycles" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 1: Write failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 1: Write PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 2: Read back and verify
        -----------------------------------------------------------------------
        report "Test 2: Read back page 0 and verify pattern";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        -- Accept read data
        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                if blk_rd_data /= x"A5A5A5A5A5A5A5A5A5A5A5A5A5A5A5A5" then
                    report "Test 2: Data mismatch at word " & integer'image(word_cnt) &
                           " got " & to_hstring(blk_rd_data) severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 2: Read data timeout at word " & integer'image(word_cnt) severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        -- Wait for completion
        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 2: Completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 2: Read failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 2: Read verify PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 3: Block erase
        -----------------------------------------------------------------------
        report "Test 3: Erase block 0";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_ERASE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= x"0000";
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 3: Erase timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 3: Erase failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 3: Erase PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 4: Read after erase (should return 0xFF)
        -----------------------------------------------------------------------
        report "Test 4: Read after erase - expect 0xFF";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                if blk_rd_data /= x"FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" then
                    report "Test 4: Expected 0xFF after erase, got " & to_hstring(blk_rd_data) &
                           " at word " & integer'image(word_cnt) severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 4: Read timeout" severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 4: Completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 4: Read after erase failed" severity error;
            test_pass := false;
        else
            report "Test 4: Read after erase PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 5: Flush (should succeed immediately)
        -----------------------------------------------------------------------
        report "Test 5: Flush command";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_FLUSH;
        blk_cmd_lba <= (others => '0');
        blk_cmd_count <= x"0000";
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 10000 then
                report "Test 5: Flush timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 5: Flush failed" severity error;
            test_pass := false;
        else
            report "Test 5: Flush PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 6: Multi-page write/read (16 sectors = 2 pages)
        -- Exercises ST_ONFI_NEXT_PAGE loop
        -----------------------------------------------------------------------
        report "Test 6: Write 16 sectors (2 pages) at LBA 0 with pattern 0xB7";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(15, 16));  -- 16 sectors (0-based)
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        -- Provide write data: 16 sectors × 32 words/sector = 512 words
        total_words := 512;
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            blk_wr_data <= x"B7B7B7B7B7B7B7B7B7B7B7B7B7B7B7B7";
            blk_wr_valid <= '1';
            wait until rising_edge(clk);
            if blk_wr_ready = '1' then
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 400000 then
                report "Test 6: Write data timeout" severity failure;
            end if;
        end loop;
        blk_wr_valid <= '0';
        report "Test 6: All " & integer'image(word_cnt) & " words written, waiting for completion";

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 400000 then
                report "Test 6: Completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 6: Write failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 6: Multi-page write PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -- Read back all 16 sectors and verify
        report "Test 6b: Read back 16 sectors and verify pattern";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(15, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                if blk_rd_data /= x"B7B7B7B7B7B7B7B7B7B7B7B7B7B7B7B7" then
                    report "Test 6b: Data mismatch at word " & integer'image(word_cnt) &
                           " got " & to_hstring(blk_rd_data) severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 400000 then
                report "Test 6b: Read data timeout at word " & integer'image(word_cnt) severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 400000 then
                report "Test 6b: Completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 6b: Read failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 6: Multi-page read verify PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 7: Partial-page write/read (3 sectors)
        -- Non-page-aligned sector count through ONFI path
        -- The PHY always transfers a full page, so the host must supply/accept
        -- a full page.  sectors_total=3 means flash_ctrl completes after 1 page.
        -----------------------------------------------------------------------
        report "Test 7: Write 3 sectors at LBA 8 with pattern 0x3C";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(8, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(2, 16));  -- 3 sectors (0-based)
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        -- PHY writes a full page (256 words); first 96 words are pattern,
        -- remaining words are padding (0x00)
        total_words := WORDS_PER_PAGE;
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            if word_cnt < 96 then
                blk_wr_data <= x"3C3C3C3C3C3C3C3C3C3C3C3C3C3C3C3C";
            else
                blk_wr_data <= (others => '0');  -- Padding
            end if;
            blk_wr_valid <= '1';
            wait until rising_edge(clk);
            if blk_wr_ready = '1' then
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 7: Write data timeout" severity failure;
            end if;
        end loop;
        blk_wr_valid <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 7: Completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 7: Write failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 7: Partial-page write PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -- Read back: PHY reads a full page, accept all 256 words,
        -- verify first 96 words match pattern
        report "Test 7b: Read back 3 sectors and verify";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(8, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(2, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                -- Verify first 96 words (3 sectors)
                if word_cnt < 96 then
                    if blk_rd_data /= x"3C3C3C3C3C3C3C3C3C3C3C3C3C3C3C3C" then
                        report "Test 7b: Data mismatch at word " & integer'image(word_cnt) &
                               " got " & to_hstring(blk_rd_data) severity error;
                        test_pass := false;
                    end if;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 7b: Read data timeout at word " & integer'image(word_cnt) severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 7b: Completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 7b: Read failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 7: Partial-page read verify PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 8: Back-to-back commands
        -- FSM re-entry timing between consecutive operations
        -----------------------------------------------------------------------
        report "Test 8: Back-to-back write then read at LBA 16";

        -- Write 8 sectors (1 page) at LBA 16
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(16, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        total_words := WORDS_PER_PAGE;
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            blk_wr_data <= x"D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4";
            blk_wr_valid <= '1';
            wait until rising_edge(clk);
            if blk_wr_ready = '1' then
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 8: Write data timeout" severity failure;
            end if;
        end loop;
        blk_wr_valid <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 8: Write completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 8: Write failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        end if;

        -- Immediately issue read of same LBA (no extra wait)
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(16, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                if blk_rd_data /= x"D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4" then
                    report "Test 8: Read mismatch at word " & integer'image(word_cnt) &
                           " got " & to_hstring(blk_rd_data) severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 8: Read data timeout at word " & integer'image(word_cnt) severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 8: Read completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 8: Read failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Test 8: Back-to-back PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 9: Erase non-zero block + verify
        -- Erase block address calculation for block 1 (LBA 512)
        -----------------------------------------------------------------------
        report "Test 9: Erase non-zero block (block 1, LBA 512)";

        -- Pre-condition: Write 8 sectors at LBA 512 (block 1, page 0)
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(512, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        total_words := WORDS_PER_PAGE;
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            blk_wr_data <= x"77777777777777777777777777777777";
            blk_wr_valid <= '1';
            wait until rising_edge(clk);
            if blk_wr_ready = '1' then
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 9: Write data timeout" severity failure;
            end if;
        end loop;
        blk_wr_valid <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 9: Write completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 9: Pre-write failed" severity error;
            test_pass := false;
        end if;
        wait for CLK_PERIOD * 10;

        -- Verify write succeeded
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(512, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                if blk_rd_data /= x"77777777777777777777777777777777" then
                    report "Test 9: Pre-read mismatch at word " & integer'image(word_cnt) severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 9: Pre-read timeout" severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 9: Pre-read completion timeout" severity failure;
            end if;
        end loop;
        wait for CLK_PERIOD * 10;

        -- Erase block 1 (LBA 512)
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_ERASE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(512, 48));
        blk_cmd_count <= x"0000";
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 9: Erase timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 9: Erase failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        end if;
        wait for CLK_PERIOD * 10;

        -- Read after erase, verify all 0xFF
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(512, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                if blk_rd_data /= x"FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" then
                    report "Test 9: Expected 0xFF after erase, got " & to_hstring(blk_rd_data) &
                           " at word " & integer'image(word_cnt) severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 9: Post-erase read timeout" severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 9: Post-erase completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 9: Post-erase read failed" severity error;
            test_pass := false;
        else
            report "Test 9: Erase non-zero block PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 10: Read with backpressure
        -- Data path stall handling in ST_ONFI_READ_STREAM
        -----------------------------------------------------------------------
        report "Test 10: Read with backpressure";

        -- Write 8 sectors at LBA 0 with pattern 0xE1
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        total_words := WORDS_PER_PAGE;
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            blk_wr_data <= x"E1E1E1E1E1E1E1E1E1E1E1E1E1E1E1E1";
            blk_wr_valid <= '1';
            wait until rising_edge(clk);
            if blk_wr_ready = '1' then
                word_cnt := word_cnt + 1;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 10: Write data timeout" severity failure;
            end if;
        end loop;
        blk_wr_valid <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 10: Write completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 10: Write failed" severity error;
            test_pass := false;
        end if;
        wait for CLK_PERIOD * 10;

        -- Read back with backpressure: toggle blk_rd_ready off every 32 words
        report "Test 10b: Read with toggled backpressure";

        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(0, 48));
        blk_cmd_count <= std_logic_vector(to_unsigned(SECTORS_PER_PAGE - 1, 16));
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        timeout := 0;
        while word_cnt < total_words loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' and blk_rd_ready = '1' then
                if blk_rd_data /= x"E1E1E1E1E1E1E1E1E1E1E1E1E1E1E1E1" then
                    report "Test 10: Read mismatch at word " & integer'image(word_cnt) &
                           " got " & to_hstring(blk_rd_data) severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;

                -- Toggle backpressure off for 50 cycles every 32 words
                if word_cnt mod 32 = 0 and word_cnt < total_words then
                    blk_rd_ready <= '0';
                    for i in 0 to 49 loop
                        wait until rising_edge(clk);
                        timeout := timeout + 1;
                    end loop;
                    blk_rd_ready <= '1';
                end if;
            end if;
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 10: Read data timeout at word " & integer'image(word_cnt) severity failure;
            end if;
        end loop;
        blk_rd_ready <= '0';

        timeout := 0;
        while blk_cpl_valid /= '1' loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            if timeout > 200000 then
                report "Test 10: Completion timeout" severity failure;
            end if;
        end loop;

        if blk_cpl_status /= BLK_STATUS_OK then
            report "Test 10: Read with backpressure failed" severity error;
            test_pass := false;
        else
            report "Test 10: Read with backpressure PASSED";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "=== ONFI Integration Test PASSED ===";
        else
            report "=== ONFI Integration Test FAILED ===" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

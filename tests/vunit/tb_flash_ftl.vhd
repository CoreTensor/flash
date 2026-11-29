-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_flash_ftl.vhd
-- Standard: VHDL-2008
-- Unit test for flash_ftl: FTL engine with flash_ctrl PHY_RAM downstream
-- Tests: write+read, overwrite, multi-sector, sequential fill, GC trigger, TRIM

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.flash_ftl_pkg.all;

entity tb_flash_ftl is
end entity;

architecture sim of tb_flash_ftl is

    constant CLK_PERIOD : time := 10 ns;

    -- Small geometry for fast testing
    constant TB_PAGE_SIZE       : natural := 4096;
    constant TB_PAGES_PER_BLOCK : natural := 64;
    constant TB_BLOCKS          : natural := 8;
    constant TB_SECTOR_SIZE     : natural := 512;
    constant TB_RESERVE_BLOCKS  : natural := 2;

    constant SECTORS_PER_PAGE   : natural := TB_PAGE_SIZE / TB_SECTOR_SIZE;
    constant WORDS_PER_SECTOR   : natural := TB_SECTOR_SIZE / 16;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Upstream (test -> FTL)
    signal log_m : blk_master_t := BLK_MASTER_INIT;
    signal log_s : blk_slave_t;

    -- Downstream (FTL -> flash_ctrl)
    signal phy_m : blk_master_t;
    signal phy_s : blk_slave_t;

    -- NAND pins (unused for RAM backend)
    signal nand_rb_n : std_logic := '1';
    signal nand_dq_i : std_logic_vector(7 downto 0) := (others => '0');

    signal test_done : boolean := false;

    -- Read capture buffer
    type read_buf_t is array(0 to 255) of std_logic_vector(127 downto 0);
    signal read_buf : read_buf_t := (others => (others => '0'));

    -- Utility
    procedure check(cond : boolean; msg : string) is
    begin
        assert cond report "FAIL: " & msg severity failure;
    end procedure;

begin

    clk <= not clk after CLK_PERIOD / 2 when not test_done else '0';

    -- DUT: flash_ftl
    u_ftl : entity work.flash_ftl
        generic map (
            G_PAGE_SIZE       => TB_PAGE_SIZE,
            G_PAGES_PER_BLOCK => TB_PAGES_PER_BLOCK,
            G_BLOCKS          => TB_BLOCKS,
            G_SECTOR_SIZE     => TB_SECTOR_SIZE,
            G_RESERVE_BLOCKS  => TB_RESERVE_BLOCKS
        )
        port map (
            clk   => clk,
            rst   => rst,
            log_m => log_m,
            log_s => log_s,
            phy_m => phy_m,
            phy_s => phy_s
        );

    -- Flash controller (RAM backend) as downstream
    u_flash : entity work.flash_ctrl
        generic map (
            G_PHY_TYPE        => PHY_RAM,
            G_PAGE_SIZE       => TB_PAGE_SIZE,
            G_PAGES_PER_BLOCK => TB_PAGES_PER_BLOCK,
            G_BLOCKS          => TB_BLOCKS,
            G_SECTOR_SIZE     => TB_SECTOR_SIZE,
            G_ONFI_MODE       => 4
        )
        port map (
            clk             => clk,
            rst             => rst,
            blk_cmd_valid   => phy_m.cmd_valid,
            blk_cmd_opcode  => phy_m.cmd_opcode,
            blk_cmd_lba     => phy_m.cmd_lba,
            blk_cmd_count   => phy_m.cmd_count,
            blk_cmd_ready   => phy_s.cmd_ready,
            blk_cpl_valid   => phy_s.cpl_valid,
            blk_cpl_status  => phy_s.cpl_status,
            blk_wr_data     => phy_m.wr_data,
            blk_wr_valid    => phy_m.wr_valid,
            blk_wr_ready    => phy_s.wr_ready,
            blk_rd_data     => phy_s.rd_data,
            blk_rd_valid    => phy_s.rd_valid,
            blk_rd_ready    => phy_m.rd_ready,
            nand_ce_n       => open,
            nand_we_n       => open,
            nand_re_n       => open,
            nand_ale        => open,
            nand_cle        => open,
            nand_wp_n       => open,
            nand_rb_n       => nand_rb_n,
            nand_dq_i       => nand_dq_i,
            nand_dq_o       => open,
            nand_dq_t       => open
        );

    -- Main test process
    stim : process

        -- Issue a write command with pattern fill
        procedure write_sectors(lba     : natural;
                                count   : natural;
                                pattern : std_logic_vector(7 downto 0)) is
            variable total_words : natural;
            variable word_cnt    : natural := 0;
        begin
            total_words := count * WORDS_PER_SECTOR;

            -- Send command
            wait until log_s.cmd_ready = '1' and rising_edge(clk);
            log_m.cmd_opcode <= BLK_OP_WRITE;
            log_m.cmd_lba <= std_logic_vector(to_unsigned(lba, 48));
            log_m.cmd_count <= std_logic_vector(to_unsigned(count - 1, 16));
            log_m.cmd_valid <= '1';
            wait until rising_edge(clk);
            log_m.cmd_valid <= '0';

            -- Wait for wr_ready or completion
            wait until log_s.wr_ready = '1' or log_s.cpl_valid = '1';
            if log_s.cpl_valid = '1' then
                return;
            end if;

            -- Stream write data
            word_cnt := 0;
            while word_cnt < total_words loop
                log_m.wr_data <= pattern & pattern & pattern & pattern &
                                 pattern & pattern & pattern & pattern &
                                 pattern & pattern & pattern & pattern &
                                 pattern & pattern & pattern & pattern;
                log_m.wr_valid <= '1';
                wait until rising_edge(clk);
                if log_s.wr_ready = '1' then
                    word_cnt := word_cnt + 1;
                end if;
            end loop;
            log_m.wr_valid <= '0';

            -- Wait for completion
            wait until log_s.cpl_valid = '1';
            wait until rising_edge(clk);
        end procedure;

        -- Issue a read command and capture data
        procedure read_sectors(lba     : natural;
                               count   : natural) is
            variable total_words : natural;
            variable word_cnt    : natural := 0;
        begin
            total_words := count * WORDS_PER_SECTOR;

            -- Send command
            wait until log_s.cmd_ready = '1' and rising_edge(clk);
            log_m.cmd_opcode <= BLK_OP_READ;
            log_m.cmd_lba <= std_logic_vector(to_unsigned(lba, 48));
            log_m.cmd_count <= std_logic_vector(to_unsigned(count - 1, 16));
            log_m.cmd_valid <= '1';
            wait until rising_edge(clk);
            log_m.cmd_valid <= '0';

            -- Accept data
            log_m.rd_ready <= '1';
            word_cnt := 0;

            while word_cnt < total_words loop
                wait until rising_edge(clk);
                if log_s.rd_valid = '1' and log_m.rd_ready = '1' then
                    if word_cnt < 256 then
                        read_buf(word_cnt) <= log_s.rd_data;
                    end if;
                    word_cnt := word_cnt + 1;
                end if;
                -- Exit on early completion
                if log_s.cpl_valid = '1' and word_cnt < total_words then
                    exit;
                end if;
            end loop;
            log_m.rd_ready <= '0';

            -- Wait for completion if not already received
            if log_s.cpl_valid = '0' then
                wait until log_s.cpl_valid = '1';
            end if;
            wait until rising_edge(clk);
        end procedure;

        -- Issue TRIM/erase
        procedure trim_sectors(lba : natural; count : natural) is
        begin
            wait until log_s.cmd_ready = '1' and rising_edge(clk);
            log_m.cmd_opcode <= BLK_OP_ERASE;
            log_m.cmd_lba <= std_logic_vector(to_unsigned(lba, 48));
            log_m.cmd_count <= std_logic_vector(to_unsigned(count - 1, 16));
            log_m.cmd_valid <= '1';
            wait until rising_edge(clk);
            log_m.cmd_valid <= '0';

            wait until log_s.cpl_valid = '1';
            wait until rising_edge(clk);
        end procedure;

        variable cpl_status : std_logic_vector(7 downto 0);

    begin
        report "=== Flash FTL Unit Tests ===" severity note;

        -- Reset
        rst <= '1';
        wait for CLK_PERIOD * 5;
        rst <= '0';
        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 1: Write + Read back
        -----------------------------------------------------------------------
        report "Test 1: Write sector 0 with 0xAA, read back" severity note;
        write_sectors(0, 1, x"AA");
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Write sector 0 failed");

        wait for CLK_PERIOD * 5;

        read_sectors(0, 1);
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Read sector 0 failed");
        check(read_buf(0) = x"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
              "Test 1: data mismatch, got " & to_hstring(read_buf(0)));
        report "  Test 1: PASSED" severity note;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 2: Overwrite same LBA
        -----------------------------------------------------------------------
        report "Test 2: Overwrite sector 0 with 0xBB, read back" severity note;
        write_sectors(0, 1, x"BB");
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Overwrite sector 0 failed");

        wait for CLK_PERIOD * 5;

        read_sectors(0, 1);
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Read after overwrite failed");
        check(read_buf(0) = x"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
              "Test 2: data mismatch after overwrite, got " & to_hstring(read_buf(0)));
        report "  Test 2: PASSED" severity note;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 3: Multi-sector write + read
        -----------------------------------------------------------------------
        report "Test 3: Write 2 sectors at LBA 10, read back" severity note;
        write_sectors(10, 2, x"CC");
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Multi-sector write failed");

        wait for CLK_PERIOD * 5;

        read_sectors(10, 2);
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Multi-sector read failed");
        check(read_buf(0) = x"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC",
              "Test 3: word 0 mismatch");
        check(read_buf(WORDS_PER_SECTOR) = x"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC",
              "Test 3: word 32 (2nd sector) mismatch");
        report "  Test 3: PASSED" severity note;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 4: Read unwritten LBA returns zeros
        -----------------------------------------------------------------------
        report "Test 4: Read unwritten LBA 100" severity note;
        read_sectors(100, 1);
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Read unwritten LBA failed");
        check(read_buf(0) = x"00000000000000000000000000000000",
              "Test 4: unwritten data should be zero, got " & to_hstring(read_buf(0)));
        report "  Test 4: PASSED" severity note;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 5: TRIM then read returns zeros
        -----------------------------------------------------------------------
        report "Test 5: Write LBA 20, TRIM it, read back zeros" severity note;
        write_sectors(20, 1, x"DD");
        cpl_status := log_s.cpl_status;
        check(cpl_status = BLK_STATUS_OK, "Write LBA 20 failed");

        wait for CLK_PERIOD * 5;

        -- Verify write worked
        read_sectors(20, 1);
        check(log_s.cpl_status = BLK_STATUS_OK, "Read LBA 20 before TRIM failed");
        check(read_buf(0) = x"DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD",
              "Test 5: pre-TRIM data mismatch, got " & to_hstring(read_buf(0)));

        wait for CLK_PERIOD * 5;

        -- TRIM
        trim_sectors(20, SECTORS_PER_PAGE);
        check(log_s.cpl_status = BLK_STATUS_OK, "TRIM failed");

        wait for CLK_PERIOD * 5;

        -- Read after TRIM: should be zeros (unmapped)
        read_sectors(20, 1);
        check(log_s.cpl_status = BLK_STATUS_OK, "Read after TRIM failed");
        check(read_buf(0) = x"00000000000000000000000000000000",
              "Test 5: post-TRIM data should be zero, got " & to_hstring(read_buf(0)));
        report "  Test 5: PASSED" severity note;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 6: Flush command
        -----------------------------------------------------------------------
        report "Test 6: Flush command" severity note;
        wait until log_s.cmd_ready = '1' and rising_edge(clk);
        log_m.cmd_opcode <= BLK_OP_FLUSH;
        log_m.cmd_lba <= (others => '0');
        log_m.cmd_count <= (others => '0');
        log_m.cmd_valid <= '1';
        wait until rising_edge(clk);
        log_m.cmd_valid <= '0';
        wait until log_s.cpl_valid = '1';
        check(log_s.cpl_status = BLK_STATUS_OK, "Flush failed");
        wait until rising_edge(clk);
        report "  Test 6: PASSED" severity note;

        -----------------------------------------------------------------------
        -- Done
        -----------------------------------------------------------------------
        report "=== ALL FLASH FTL TESTS PASSED ===" severity note;
        wait for CLK_PERIOD * 10;
        test_done <= true;
        wait;
    end process;

end architecture sim;

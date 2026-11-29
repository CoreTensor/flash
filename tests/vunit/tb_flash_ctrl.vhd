-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_flash_ctrl.vhd
-- Standard: VHDL-2008
-- Testbench for flash_ctrl: parameterized block device controller

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;

entity tb_flash_ctrl is
end entity;

architecture tb of tb_flash_ctrl is

    constant CLK_PERIOD : time := 10 ns;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Command interface
    signal blk_cmd_valid    : std_logic := '0';
    signal blk_cmd_opcode   : std_logic_vector(1 downto 0) := (others => '0');
    signal blk_cmd_lba      : std_logic_vector(47 downto 0) := (others => '0');
    signal blk_cmd_count    : std_logic_vector(15 downto 0) := (others => '0');
    signal blk_cmd_ready    : std_logic;

    -- Completion interface
    signal blk_cpl_valid    : std_logic;
    signal blk_cpl_status   : std_logic_vector(7 downto 0);

    -- Data interfaces
    signal blk_wr_data      : std_logic_vector(127 downto 0) := (others => '0');
    signal blk_wr_valid     : std_logic := '0';
    signal blk_wr_ready     : std_logic;

    signal blk_rd_data      : std_logic_vector(127 downto 0);
    signal blk_rd_valid     : std_logic;
    signal blk_rd_ready     : std_logic := '0';

    -- NAND signals (unused for RAM backend)
    signal nand_rb_n        : std_logic := '1';
    signal nand_dq_i        : std_logic_vector(7 downto 0) := (others => '0');

    -- Test state
    signal test_done        : boolean := false;

    -- Captured read data
    type read_buf_t is array (0 to 63) of std_logic_vector(127 downto 0);
    signal read_buf         : read_buf_t := (others => (others => '0'));
    signal read_idx         : natural := 0;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not test_done else '0';

    -- DUT: flash_ctrl with RAM backend
    u_dut : entity work.flash_ctrl
        generic map (
            G_PHY_TYPE          => PHY_RAM,
            G_PAGE_SIZE         => 4096,
            G_PAGES_PER_BLOCK   => 64,
            G_BLOCKS            => 4,  -- Small for testing: 4 blocks = 256 pages = 2048 sectors
            G_SECTOR_SIZE       => 512,
            G_ONFI_MODE         => 4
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
    main : process
        variable test_pass : boolean := true;

        -- Write sectors with a pattern
        procedure write_sectors(lba : natural; count : natural; pattern : std_logic_vector(7 downto 0)) is
            variable word_cnt : natural := 0;
            variable total_words : natural;
        begin
            total_words := count * 32;  -- 32 words per sector

            -- Send write command
            wait until blk_cmd_ready = '1' and rising_edge(clk);
            blk_cmd_opcode <= BLK_OP_WRITE;
            blk_cmd_lba <= std_logic_vector(to_unsigned(lba, 48));
            blk_cmd_count <= std_logic_vector(to_unsigned(count - 1, 16));  -- 0-based
            blk_cmd_valid <= '1';
            wait until rising_edge(clk);
            blk_cmd_valid <= '0';

            -- Wait for ready
            wait until blk_wr_ready = '1' or blk_cpl_valid = '1';
            if blk_cpl_valid = '1' then
                return;  -- Error occurred
            end if;

            -- Provide data
            word_cnt := 0;
            while word_cnt < total_words loop
                blk_wr_data <= pattern & pattern & pattern & pattern &
                               pattern & pattern & pattern & pattern &
                               pattern & pattern & pattern & pattern &
                               pattern & pattern & pattern & pattern;
                blk_wr_valid <= '1';
                wait until rising_edge(clk);
                if blk_wr_ready = '1' then
                    word_cnt := word_cnt + 1;
                end if;
            end loop;
            blk_wr_valid <= '0';

            -- Wait for completion
            wait until blk_cpl_valid = '1';
        end procedure;

        -- Read sectors
        procedure read_sectors(lba : natural; count : natural) is
            variable word_cnt : natural := 0;
            variable total_words : natural;
        begin
            total_words := count * 32;

            -- Send read command
            wait until blk_cmd_ready = '1' and rising_edge(clk);
            blk_cmd_opcode <= BLK_OP_READ;
            blk_cmd_lba <= std_logic_vector(to_unsigned(lba, 48));
            blk_cmd_count <= std_logic_vector(to_unsigned(count - 1, 16));
            blk_cmd_valid <= '1';
            wait until rising_edge(clk);
            blk_cmd_valid <= '0';

            -- Accept data - wait for valid first
            blk_rd_ready <= '1';
            word_cnt := 0;

            -- Capture read data
            while word_cnt < total_words loop
                wait until rising_edge(clk);
                if blk_rd_valid = '1' and blk_rd_ready = '1' then
                    if word_cnt < 64 then
                        read_buf(word_cnt) <= blk_rd_data;
                    end if;
                    word_cnt := word_cnt + 1;
                end if;
                -- Exit if completion arrives early (error case)
                if blk_cpl_valid = '1' and word_cnt < total_words then
                    exit;
                end if;
            end loop;
            blk_rd_ready <= '0';

            -- Wait for completion if not already received
            if blk_cpl_valid = '0' then
                wait until blk_cpl_valid = '1';
            end if;
            wait until rising_edge(clk);
        end procedure;

    begin
        report "Starting flash_ctrl tests";

        -- Reset
        rst <= '1';
        wait for CLK_PERIOD * 5;
        rst <= '0';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: Write and read back sector 0
        -----------------------------------------------------------------------
        report "Test 1: Write sector 0 with pattern 0xAA";
        write_sectors(0, 1, x"AA");
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Write failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Write completed successfully";
        end if;

        wait for CLK_PERIOD * 5;

        report "Test 1b: Read back sector 0";
        read_sectors(0, 1);
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Read failed" severity error;
            test_pass := false;
        elsif read_buf(0) /= x"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" then
            report "Data mismatch: expected all 0xAA, got " & to_hstring(read_buf(0)) severity error;
            test_pass := false;
        else
            report "Read data verified correctly";
        end if;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 2: Write different sector with different pattern
        -----------------------------------------------------------------------
        report "Test 2: Write sector 5 with pattern 0x55";
        write_sectors(5, 1, x"55");
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Write to sector 5 failed" severity error;
            test_pass := false;
        end if;

        wait for CLK_PERIOD * 5;

        report "Test 2b: Read back sector 5";
        read_sectors(5, 1);
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Read from sector 5 failed" severity error;
            test_pass := false;
        elsif read_buf(0) /= x"55555555555555555555555555555555" then
            report "Data mismatch on sector 5" severity error;
            test_pass := false;
        else
            report "Sector 5 data verified correctly";
        end if;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 3: Verify sector 0 unchanged
        -----------------------------------------------------------------------
        report "Test 3: Verify sector 0 still has 0xAA pattern";
        read_sectors(0, 1);
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Read from sector 0 failed" severity error;
            test_pass := false;
        elsif read_buf(0) /= x"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" then
            report "Sector 0 data changed unexpectedly" severity error;
            test_pass := false;
        else
            report "Sector 0 data still correct";
        end if;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 4: Multi-sector write/read
        -----------------------------------------------------------------------
        report "Test 4: Multi-sector write (2 sectors)";
        write_sectors(10, 2, x"CC");
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Multi-sector write failed" severity error;
            test_pass := false;
        end if;

        wait for CLK_PERIOD * 5;

        report "Test 4b: Multi-sector read";
        read_sectors(10, 2);
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Multi-sector read failed" severity error;
            test_pass := false;
        elsif read_buf(0) /= x"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC" then
            report "Multi-sector data mismatch at word 0" severity error;
            test_pass := false;
        elsif read_buf(32) /= x"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC" then
            report "Multi-sector data mismatch at word 32 (second sector)" severity error;
            test_pass := false;
        else
            report "Multi-sector data verified correctly";
        end if;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 5: Invalid LBA (beyond capacity)
        -----------------------------------------------------------------------
        report "Test 5: Invalid LBA test";
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= std_logic_vector(to_unsigned(10000, 48));  -- Beyond 2048 sectors
        blk_cmd_count <= x"0000";
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        wait until blk_cpl_valid = '1';
        if blk_cpl_status = BLK_STATUS_OK then
            report "Expected error for invalid LBA" severity error;
            test_pass := false;
        else
            report "Invalid LBA correctly rejected with status " & to_hstring(blk_cpl_status);
        end if;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 6: Flush command
        -----------------------------------------------------------------------
        report "Test 6: Flush command";
        wait until blk_cmd_ready = '1' and rising_edge(clk);
        blk_cmd_opcode <= BLK_OP_FLUSH;
        blk_cmd_lba <= (others => '0');
        blk_cmd_count <= x"0000";
        blk_cmd_valid <= '1';
        wait until rising_edge(clk);
        blk_cmd_valid <= '0';

        wait until blk_cpl_valid = '1';
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Flush failed" severity error;
            test_pass := false;
        else
            report "Flush completed successfully";
        end if;

        -----------------------------------------------------------------------
        -- Test 7: Write and read at maximum valid LBA (boundary test)
        -----------------------------------------------------------------------
        report "Test 7: Write at max valid LBA (2047)";
        write_sectors(2047, 1, x"BB");
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Write at max LBA failed with status " & to_hstring(blk_cpl_status) severity error;
            test_pass := false;
        else
            report "Write at max LBA completed successfully";
        end if;

        wait for CLK_PERIOD * 5;

        report "Test 7b: Read back max valid LBA";
        read_sectors(2047, 1);
        if blk_cpl_status /= BLK_STATUS_OK then
            report "Read at max LBA failed" severity error;
            test_pass := false;
        elsif read_buf(0) /= x"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB" then
            report "Data mismatch at max LBA: expected all 0xBB, got " & to_hstring(read_buf(0)) severity error;
            test_pass := false;
        else
            report "Max LBA data verified correctly";
        end if;

        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "Flash controller test PASSED";
        else
            report "Flash controller test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

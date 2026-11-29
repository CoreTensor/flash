-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_flash_ctrl_qspi.vhd
-- Standard: VHDL-2008
-- Testbench for flash_ctrl with PHY_QSPI + qspi_flash_model
-- Tests: erase, write, read, cross-LBA isolation, out-of-range LBA

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.qspi_pkg.all;

entity tb_flash_ctrl_qspi is
end entity;

architecture tb of tb_flash_ctrl_qspi is

    constant CLK_PERIOD : time := 10 ns;
    constant PAGE_SIZE  : natural := 4096;
    constant SECTOR_SIZE : natural := 4096;
    constant WORDS_PER_SECTOR : natural := SECTOR_SIZE / 16;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Block device interface
    signal blk_cmd_valid  : std_logic := '0';
    signal blk_cmd_opcode : std_logic_vector(1 downto 0) := (others => '0');
    signal blk_cmd_lba    : std_logic_vector(47 downto 0) := (others => '0');
    signal blk_cmd_count  : std_logic_vector(15 downto 0) := (others => '0');
    signal blk_cmd_ready  : std_logic;
    signal blk_cpl_valid  : std_logic;
    signal blk_cpl_status : std_logic_vector(7 downto 0);

    signal blk_wr_data    : std_logic_vector(127 downto 0) := (others => '0');
    signal blk_wr_valid   : std_logic := '0';
    signal blk_wr_ready   : std_logic;
    signal blk_rd_data    : std_logic_vector(127 downto 0);
    signal blk_rd_valid   : std_logic;
    signal blk_rd_ready   : std_logic := '0';

    -- SPI signals
    signal spi_sclk : std_logic;
    signal spi_cs_n : std_logic;
    signal spi_io_o : std_logic_vector(3 downto 0);
    signal spi_io_i : std_logic_vector(3 downto 0);
    signal spi_io_t : std_logic_vector(3 downto 0);

    signal flash_io_to_dut   : std_logic_vector(3 downto 0);
    signal flash_io_from_dut : std_logic_vector(3 downto 0);

    signal test_done : boolean := false;

begin

    clk <= not clk after CLK_PERIOD / 2 when not test_done else '0';

    gen_io : for i in 0 to 3 generate
        spi_io_i(i) <= flash_io_to_dut(i) when spi_io_t(i) = '1' else spi_io_o(i);
        flash_io_from_dut(i) <= spi_io_o(i) when spi_io_t(i) = '0' else 'Z';
    end generate;

    -- DUT: flash_ctrl with PHY_QSPI
    u_dut : entity work.flash_ctrl
        generic map (
            G_PHY_TYPE        => PHY_QSPI,
            G_PAGE_SIZE       => PAGE_SIZE,
            G_PAGES_PER_BLOCK => 1,
            G_BLOCKS          => 4,
            G_SECTOR_SIZE     => SECTOR_SIZE,
            G_QSPI_CLK_DIV   => 2,
            G_FLASH_OFFSET    => 16#400000#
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
            nand_rb_n       => '1',
            nand_dq_i       => (others => '0'),
            spi_sclk        => spi_sclk,
            spi_cs_n        => spi_cs_n,
            spi_io_o        => spi_io_o,
            spi_io_i        => spi_io_i,
            spi_io_t        => spi_io_t
        );

    -- Flash model (5MB to cover G_FLASH_OFFSET=0x400000, no init = all 0xFF)
    u_flash : entity work.qspi_flash_model
        generic map (
            G_SIZE_BYTES => 5242880,
            G_HEX_FILE   => "",
            G_ADDR_BYTES => 3
        )
        port map (
            spi_sclk => spi_sclk,
            spi_cs_n => spi_cs_n,
            spi_io_o => flash_io_from_dut,
            spi_io_i => flash_io_to_dut,
            spi_io_t => spi_io_t
        );

    main : process
        variable test_pass : boolean := true;
        variable word_cnt  : natural := 0;
        variable expected  : std_logic_vector(127 downto 0);
    begin
        report "Starting flash_ctrl QSPI tests";

        rst <= '1';
        wait for CLK_PERIOD * 10;
        rst <= '0';
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 1: BLK_OP_ERASE LBA 0
        -----------------------------------------------------------------------
        report "Test 1: ERASE LBA 0";
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '1';
        blk_cmd_opcode <= BLK_OP_ERASE;
        blk_cmd_lba <= (others => '0');
        blk_cmd_count <= (others => '0');  -- count=0 means 1 sector
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '0';

        wait until blk_cpl_valid = '1' for 100 ms;
        if blk_cpl_valid /= '1' then
            report "Test 1: Timeout" severity error;
            test_pass := false;
        elsif blk_cpl_status /= BLK_STATUS_OK then
            report "Test 1: Erase failed" severity error;
            test_pass := false;
        else
            report "Test 1: ERASE PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 2: BLK_OP_WRITE 1 sector at LBA 0
        -----------------------------------------------------------------------
        report "Test 2: WRITE LBA 0";
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '1';
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= (others => '0');
        blk_cmd_count <= (others => '0');
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '0';

        -- Stream write data
        word_cnt := 0;
        while word_cnt < WORDS_PER_SECTOR loop
            for i in 0 to 15 loop
                blk_wr_data(i*8+7 downto i*8) <=
                    std_logic_vector(to_unsigned((word_cnt * 16 + i) mod 256, 8));
            end loop;
            blk_wr_valid <= '1';
            wait until rising_edge(clk) and blk_wr_ready = '1';
            word_cnt := word_cnt + 1;
        end loop;
        blk_wr_valid <= '0';

        wait until blk_cpl_valid = '1' for 100 ms;
        if blk_cpl_valid /= '1' then
            report "Test 2: Write timeout" severity error;
            test_pass := false;
        elsif blk_cpl_status /= BLK_STATUS_OK then
            report "Test 2: Write failed" severity error;
            test_pass := false;
        else
            report "Test 2: WRITE PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 3: BLK_OP_READ 1 sector at LBA 0 — verify pattern
        -----------------------------------------------------------------------
        report "Test 3: READ LBA 0 verify";
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '1';
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= (others => '0');
        blk_cmd_count <= (others => '0');
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        while word_cnt < WORDS_PER_SECTOR loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                for i in 0 to 15 loop
                    expected(i*8+7 downto i*8) :=
                        std_logic_vector(to_unsigned((word_cnt * 16 + i) mod 256, 8));
                end loop;
                if blk_rd_data /= expected then
                    report "Test 3: Mismatch at word " & integer'image(word_cnt)
                        severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
        end loop;
        blk_rd_ready <= '0';

        wait until blk_cpl_valid = '1' for 10 ms;
        if blk_cpl_status = BLK_STATUS_OK and test_pass then
            report "Test 3: READ verify PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 4: Write LBA 1, read LBA 0 — verify LBA 0 still intact
        -----------------------------------------------------------------------
        report "Test 4: Cross-LBA isolation";
        -- Write LBA 1 with different pattern
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '1';
        blk_cmd_opcode <= BLK_OP_WRITE;
        blk_cmd_lba <= x"000000000001";
        blk_cmd_count <= (others => '0');
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '0';

        word_cnt := 0;
        while word_cnt < WORDS_PER_SECTOR loop
            blk_wr_data <= (others => '1');  -- All FF pattern
            blk_wr_valid <= '1';
            wait until rising_edge(clk) and blk_wr_ready = '1';
            word_cnt := word_cnt + 1;
        end loop;
        blk_wr_valid <= '0';

        wait until blk_cpl_valid = '1' for 100 ms;
        wait for CLK_PERIOD * 20;

        -- Read LBA 0 — should still have original pattern
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '1';
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= (others => '0');
        blk_cmd_count <= (others => '0');
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '0';

        blk_rd_ready <= '1';
        word_cnt := 0;
        while word_cnt < WORDS_PER_SECTOR loop
            wait until rising_edge(clk);
            if blk_rd_valid = '1' then
                for i in 0 to 15 loop
                    expected(i*8+7 downto i*8) :=
                        std_logic_vector(to_unsigned((word_cnt * 16 + i) mod 256, 8));
                end loop;
                if blk_rd_data /= expected then
                    report "Test 4: LBA 0 corrupted at word " & integer'image(word_cnt)
                        severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
        end loop;
        blk_rd_ready <= '0';

        wait until blk_cpl_valid = '1' for 10 ms;
        if test_pass then
            report "Test 4: Cross-LBA isolation PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 5: Out-of-range LBA — expect BLK_STATUS_ERR_LBA
        -----------------------------------------------------------------------
        report "Test 5: Out-of-range LBA";
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '1';
        blk_cmd_opcode <= BLK_OP_READ;
        blk_cmd_lba <= x"000000000010";  -- LBA 16, only 4 available
        blk_cmd_count <= (others => '0');
        wait until rising_edge(clk) and blk_cmd_ready = '1';
        blk_cmd_valid <= '0';

        wait until blk_cpl_valid = '1' for 10 ms;
        if blk_cpl_valid /= '1' then
            report "Test 5: Timeout" severity error;
            test_pass := false;
        elsif blk_cpl_status /= BLK_STATUS_ERR_LBA then
            report "Test 5: Expected ERR_LBA, got " & to_hstring(blk_cpl_status)
                severity error;
            test_pass := false;
        else
            report "Test 5: Out-of-range LBA PASSED";
        end if;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "flash_ctrl QSPI test PASSED";
        else
            report "flash_ctrl QSPI test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

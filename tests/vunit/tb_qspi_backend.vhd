-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_qspi_backend.vhd
-- Standard: VHDL-2008
-- Testbench for qspi_backend: flash_ctrl PHY ops via QSPI
-- Tests: READ_ID, ERASE_BLK, PROG_PAGE, READ_PAGE

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.flash_pkg.all;
use work.qspi_pkg.all;

entity tb_qspi_backend is
end entity;

architecture tb of tb_qspi_backend is

    constant CLK_PERIOD : time := 10 ns;
    constant PAGE_SIZE  : natural := 4096;
    constant WORDS_PER_PAGE : natural := PAGE_SIZE / 16;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- PHY command interface
    signal cmd_valid  : std_logic := '0';
    signal cmd_opcode : std_logic_vector(3 downto 0) := (others => '0');
    signal cmd_addr   : std_logic_vector(47 downto 0) := (others => '0');
    signal cmd_ready  : std_logic;

    -- Data interface
    signal wr_data    : std_logic_vector(127 downto 0) := (others => '0');
    signal wr_valid   : std_logic := '0';
    signal wr_ready   : std_logic;
    signal rd_data    : std_logic_vector(127 downto 0);
    signal rd_valid   : std_logic;
    signal rd_ready   : std_logic := '0';

    -- Completion
    signal cpl_valid  : std_logic;
    signal cpl_status : std_logic_vector(7 downto 0);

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

    -- DUT
    u_dut : entity work.qspi_backend
        generic map (
            G_PAGE_SIZE       => PAGE_SIZE,
            G_PAGES_PER_BLOCK => 1,
            G_BLOCKS          => 4,
            G_CLK_DIV         => 2,
            G_FLASH_OFFSET    => 16#400000#
        )
        port map (
            clk            => clk,
            rst            => rst,
            phy_cmd_valid  => cmd_valid,
            phy_cmd_opcode => cmd_opcode,
            phy_cmd_addr   => cmd_addr,
            phy_cmd_ready  => cmd_ready,
            phy_wr_data    => wr_data,
            phy_wr_valid   => wr_valid,
            phy_wr_ready   => wr_ready,
            phy_rd_data    => rd_data,
            phy_rd_valid   => rd_valid,
            phy_rd_ready   => rd_ready,
            phy_cpl_valid  => cpl_valid,
            phy_cpl_status => cpl_status,
            spi_sclk       => spi_sclk,
            spi_cs_n       => spi_cs_n,
            spi_io_o       => spi_io_o,
            spi_io_i       => spi_io_i,
            spi_io_t       => spi_io_t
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
        report "Starting qspi_backend tests";

        rst <= '1';
        wait for CLK_PERIOD * 5;
        rst <= '0';
        wait for CLK_PERIOD * 5;

        -----------------------------------------------------------------------
        -- Test 1: PHY_OP_READ_ID
        -----------------------------------------------------------------------
        report "Test 1: READ_ID";
        cmd_valid <= '1';
        cmd_opcode <= PHY_OP_READ_ID;
        cmd_addr <= (others => '0');
        wait until rising_edge(clk) and cmd_ready = '1';
        cmd_valid <= '0';

        -- Wait for read data (JEDEC ID)
        rd_ready <= '1';
        wait until rd_valid = '1' for 1 ms;
        if rd_valid /= '1' then
            report "Test 1: No rd_valid" severity error;
            test_pass := false;
        else
            -- JEDEC ID in rd_data (shifted MSB-first: MFR at bit 23..16)
            if rd_data(23 downto 16) /= SIM_JEDEC_MFR then
                report "Test 1: MFR mismatch, got " & to_hstring(rd_data(23 downto 16))
                    severity error;
                test_pass := false;
            else
                report "Test 1: READ_ID PASSED";
            end if;
        end if;
        rd_ready <= '0';

        -- Wait for completion
        wait until cpl_valid = '1' for 1 ms;
        if cpl_status /= BLK_STATUS_OK then
            report "Test 1: Bad completion status" severity error;
            test_pass := false;
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 2: PHY_OP_ERASE_BLK page 0
        -----------------------------------------------------------------------
        report "Test 2: ERASE_BLK";
        cmd_valid <= '1';
        cmd_opcode <= PHY_OP_ERASE_BLK;
        cmd_addr <= (others => '0');  -- Page 0
        wait until rising_edge(clk) and cmd_ready = '1';
        cmd_valid <= '0';

        wait until cpl_valid = '1' for 10 ms;
        if cpl_valid /= '1' then
            report "Test 2: Erase timeout" severity error;
            test_pass := false;
        elsif cpl_status /= BLK_STATUS_OK then
            report "Test 2: Erase failed" severity error;
            test_pass := false;
        else
            report "Test 2: ERASE_BLK PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 3: PHY_OP_PROG_PAGE page 0 (4KB walking-1 pattern)
        -----------------------------------------------------------------------
        report "Test 3: PROG_PAGE 4KB";
        cmd_valid <= '1';
        cmd_opcode <= PHY_OP_PROG_PAGE;
        cmd_addr <= (others => '0');  -- Page 0
        wait until rising_edge(clk) and cmd_ready = '1';
        cmd_valid <= '0';

        -- Feed 256 words (4KB) of walking-1 pattern
        word_cnt := 0;
        while word_cnt < WORDS_PER_PAGE loop
            -- Generate pattern: each 128-bit word = word_cnt repeated
            for i in 0 to 15 loop
                wr_data(i*8+7 downto i*8) <= std_logic_vector(to_unsigned(word_cnt mod 256, 8));
            end loop;
            wr_valid <= '1';
            wait until rising_edge(clk) and wr_ready = '1';
            word_cnt := word_cnt + 1;
        end loop;
        wr_valid <= '0';

        wait until cpl_valid = '1' for 100 ms;
        if cpl_valid /= '1' then
            report "Test 3: Prog timeout" severity error;
            test_pass := false;
        elsif cpl_status /= BLK_STATUS_OK then
            report "Test 3: Prog failed, status=" & to_hstring(cpl_status) severity error;
            test_pass := false;
        else
            report "Test 3: PROG_PAGE PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 4: PHY_OP_READ_PAGE page 0 — verify pattern
        -----------------------------------------------------------------------
        report "Test 4: READ_PAGE verify";
        cmd_valid <= '1';
        cmd_opcode <= PHY_OP_READ_PAGE;
        cmd_addr <= (others => '0');  -- Page 0
        wait until rising_edge(clk) and cmd_ready = '1';
        cmd_valid <= '0';

        rd_ready <= '1';
        word_cnt := 0;
        while word_cnt < WORDS_PER_PAGE loop
            wait until rising_edge(clk);
            if rd_valid = '1' then
                -- Verify pattern
                for i in 0 to 15 loop
                    expected(i*8+7 downto i*8) :=
                        std_logic_vector(to_unsigned(word_cnt mod 256, 8));
                end loop;
                if rd_data /= expected then
                    report "Test 4: Mismatch at word " & integer'image(word_cnt) &
                        " got " & to_hstring(rd_data(7 downto 0)) &
                        " exp " & to_hstring(expected(7 downto 0))
                        severity error;
                    test_pass := false;
                end if;
                word_cnt := word_cnt + 1;
            end if;
            -- Timeout
            if word_cnt = 0 then
                wait until rd_valid = '1' for 10 ms;
                if rd_valid /= '1' then
                    report "Test 4: Read timeout" severity error;
                    test_pass := false;
                    exit;
                end if;
            end if;
        end loop;
        rd_ready <= '0';

        wait until cpl_valid = '1' for 10 ms;
        if cpl_status = BLK_STATUS_OK and test_pass then
            report "Test 4: READ_PAGE verify PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "QSPI backend test PASSED";
        else
            report "QSPI backend test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

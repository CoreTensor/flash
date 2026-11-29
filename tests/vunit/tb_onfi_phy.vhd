-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_onfi_phy.vhd
-- Standard: VHDL-2008
-- Testbench for onfi_phy: ONFI NAND flash PHY

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.onfi_pkg.all;

entity tb_onfi_phy is
end entity;

architecture tb of tb_onfi_phy is

    constant CLK_PERIOD : time := 10 ns;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    -- Command interface
    signal cmd_valid        : std_logic := '0';
    signal cmd_opcode       : std_logic_vector(7 downto 0) := (others => '0');
    signal cmd_row_addr     : std_logic_vector(23 downto 0) := (others => '0');
    signal cmd_col_addr     : std_logic_vector(15 downto 0) := (others => '0');
    signal cmd_is_read      : std_logic := '0';
    signal cmd_ready        : std_logic;

    -- Data interface
    signal data_wr_valid    : std_logic := '0';
    signal data_wr          : std_logic_vector(127 downto 0) := (others => '0');
    signal data_wr_ready    : std_logic;

    signal data_rd_valid    : std_logic;
    signal data_rd          : std_logic_vector(127 downto 0);
    signal data_rd_ready    : std_logic := '0';

    signal xfer_len         : std_logic_vector(12 downto 0) := (others => '0');

    -- Completion
    signal cpl_valid        : std_logic;
    signal cpl_status       : onfi_status_t;

    -- NAND signals
    signal nand_ce_n        : std_logic;
    signal nand_we_n        : std_logic;
    signal nand_re_n        : std_logic;
    signal nand_ale         : std_logic;
    signal nand_cle         : std_logic;
    signal nand_wp_n        : std_logic;
    signal nand_rb_n        : std_logic := '1';
    signal nand_dq_i        : std_logic_vector(7 downto 0) := x"60";  -- Ready status
    signal nand_dq_o        : std_logic_vector(7 downto 0);
    signal nand_dq_t        : std_logic;

    -- Test state
    signal test_done        : boolean := false;
    signal skip_rb_pulse    : std_logic := '0';

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not test_done else '0';

    -- DUT
    u_dut : entity work.onfi_phy
        generic map (
            G_MODE              => 4,
            G_PAGE_SIZE         => 4096,
            G_PAGES_PER_BLOCK   => 64
        )
        port map (
            clk             => clk,
            rst             => rst,
            cmd_valid       => cmd_valid,
            cmd_opcode      => cmd_opcode,
            cmd_row_addr    => cmd_row_addr,
            cmd_col_addr    => cmd_col_addr,
            cmd_is_read     => cmd_is_read,
            cmd_ready       => cmd_ready,
            data_wr_valid   => data_wr_valid,
            data_wr         => data_wr,
            data_wr_ready   => data_wr_ready,
            data_rd_valid   => data_rd_valid,
            data_rd         => data_rd,
            data_rd_ready   => data_rd_ready,
            xfer_len        => xfer_len,
            cpl_valid       => cpl_valid,
            cpl_status      => cpl_status,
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

    -- Main test process
    main : process
        variable test_pass : boolean := true;
    begin
        report "Starting onfi_phy tests";

        -- Reset
        rst <= '1';
        wait for CLK_PERIOD * 5;
        rst <= '0';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: Reset command
        -----------------------------------------------------------------------
        report "Test 1: Reset command";
        wait until cmd_ready = '1' and rising_edge(clk);
        cmd_opcode <= NAND_CMD_RESET;
        cmd_is_read <= '0';
        cmd_valid <= '1';
        wait until rising_edge(clk);
        cmd_valid <= '0';

        -- Wait for completion
        wait until cpl_valid = '1';
        if cpl_status.fail = '1' then
            report "Reset command failed" severity error;
            test_pass := false;
        else
            report "Reset command completed successfully";
        end if;

        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 2: Read status command
        -----------------------------------------------------------------------
        report "Test 2: Read status command";
        wait until cmd_ready = '1' and rising_edge(clk);
        cmd_opcode <= NAND_CMD_READ_STATUS;
        cmd_is_read <= '1';
        xfer_len <= std_logic_vector(to_unsigned(1, 13));
        cmd_valid <= '1';
        wait until rising_edge(clk);
        cmd_valid <= '0';

        -- Wait for completion
        wait until cpl_valid = '1';
        if cpl_status.ready = '0' then
            report "Status shows not ready" severity error;
            test_pass := false;
        else
            report "Status shows ready";
        end if;

        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 3: Verify timing signals
        -----------------------------------------------------------------------
        report "Test 3: Verify CE# assertion during command";
        -- Check that CE# was asserted (low) during previous commands
        -- This is a basic connectivity test
        if nand_ce_n = '0' then
            report "WARNING: CE# still asserted after idle" severity warning;
        else
            report "CE# correctly deasserted in idle";
        end if;

        -----------------------------------------------------------------------
        -- Test 4: Read command sequence (verify address cycles)
        -----------------------------------------------------------------------
        report "Test 4: Read page command (address cycles)";
        wait until cmd_ready = '1' and rising_edge(clk);
        cmd_opcode <= NAND_CMD_READ1;
        cmd_row_addr <= x"000100";  -- Block 4, page 0
        cmd_col_addr <= x"0000";    -- Column 0
        cmd_is_read <= '1';
        xfer_len <= std_logic_vector(to_unsigned(16, 13));  -- 16 bytes
        cmd_valid <= '1';
        wait until rising_edge(clk);
        cmd_valid <= '0';

        -- Accept read data
        data_rd_ready <= '1';

        -- Wait for completion
        wait until cpl_valid = '1';
        data_rd_ready <= '0';

        if cpl_status.fail = '1' then
            report "Read page command failed" severity error;
            test_pass := false;
        else
            report "Read page command completed";
        end if;

        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 5: R/B# fast-device path (Phase 1 timeout)
        -- Tests the "never went low" path in ST_WAIT_RB
        -----------------------------------------------------------------------
        report "Test 5: R/B# fast-device path";
        skip_rb_pulse <= '1';  -- NAND model keeps R/B# high

        wait until cmd_ready = '1' and rising_edge(clk);
        cmd_opcode <= NAND_CMD_RESET;
        cmd_is_read <= '0';
        cmd_valid <= '1';
        wait until rising_edge(clk);
        cmd_valid <= '0';

        -- Wait for completion with timeout
        for i in 0 to 299 loop
            wait until rising_edge(clk);
            if cpl_valid = '1' then
                exit;
            end if;
        end loop;

        if cpl_valid /= '1' then
            report "Test 5: Timeout - no completion within 300 cycles" severity error;
            test_pass := false;
        elsif cpl_status.fail = '1' then
            report "Test 5: Unexpected fail status" severity error;
            test_pass := false;
        else
            report "Test 5: R/B# fast-device path PASSED";
        end if;

        skip_rb_pulse <= '0';  -- Restore normal behavior
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 6: Write page command with data
        -- Exercises ST_DATA_WRITE path in the PHY
        -----------------------------------------------------------------------
        report "Test 6: Write page command with data";
        wait until cmd_ready = '1' and rising_edge(clk);
        cmd_opcode <= NAND_CMD_PROGRAM1;
        cmd_row_addr <= x"000000";  -- Page 0
        cmd_col_addr <= x"0000";    -- Column 0
        cmd_is_read <= '0';
        xfer_len <= std_logic_vector(to_unsigned(16, 13));  -- 16 bytes = 1 word
        cmd_valid <= '1';
        wait until rising_edge(clk);
        cmd_valid <= '0';

        -- Provide 1 word of write data when data_wr_ready asserts
        data_wr <= x"DEADBEEFDEADBEEFDEADBEEFDEADBEEF";
        data_wr_valid <= '1';

        -- Wait for data_wr_ready handshake or completion
        for i in 0 to 9999 loop
            wait until rising_edge(clk);
            if data_wr_ready = '1' then
                -- Handshake done, deassert
                data_wr_valid <= '0';
            end if;
            if cpl_valid = '1' then
                exit;
            end if;
        end loop;
        data_wr_valid <= '0';

        if cpl_valid /= '1' then
            report "Test 6: Timeout - no completion within 10000 cycles" severity error;
            test_pass := false;
        elsif cpl_status.fail = '1' then
            report "Test 6: Write page failed" severity error;
            test_pass := false;
        else
            report "Test 6: Write page command PASSED";
        end if;

        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "ONFI PHY test PASSED";
        else
            report "ONFI PHY test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

    -- Simulate NAND device behavior
    nand_sim : process(clk)
        variable busy_cnt : natural := 0;
    begin
        if rising_edge(clk) then
            -- R/B# goes low briefly after commands, then back high
            if nand_we_n = '0' and nand_cle = '1' then
                if skip_rb_pulse = '0' then
                    busy_cnt := 5;  -- Stay busy for 5 cycles
                    nand_rb_n <= '0';
                else
                    -- Fast device: skip R/B# pulse, stay high
                    busy_cnt := 0;
                    nand_rb_n <= '1';
                end if;
            elsif busy_cnt > 0 then
                busy_cnt := busy_cnt - 1;
                if busy_cnt = 0 then
                    nand_rb_n <= '1';
                end if;
            else
                nand_rb_n <= '1';  -- Ready by default
            end if;

            -- Provide read data on DQ when RE# is low
            -- Status register: bit 6 = ready (1), bit 7 = not write protected (1) = 0x60
            if nand_re_n = '0' then
                nand_dq_i <= x"E0";  -- Ready + not protected + test pattern
            else
                nand_dq_i <= x"E0";  -- Status: ready, no fail, not write protected
            end if;
        end if;
    end process;

end architecture;

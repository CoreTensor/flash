-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_qspi_phy.vhd
-- Standard: VHDL-2008
-- Testbench for qspi_phy: QSPI NOR flash PHY
-- Tests: READ_ID, FAST_READ_QUAD, sequential reads

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.qspi_pkg.all;

entity tb_qspi_phy is
end entity;

architecture tb of tb_qspi_phy is

    constant CLK_PERIOD : time := 10 ns;

    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    -- PHY request/response
    signal phy_req : qspi_phy_req_t := QSPI_PHY_REQ_INIT;
    signal phy_rsp : qspi_phy_rsp_t;

    -- SPI signals
    signal spi_sclk : std_logic;
    signal spi_cs_n : std_logic;
    signal spi_io_o : std_logic_vector(3 downto 0);
    signal spi_io_i : std_logic_vector(3 downto 0);
    signal spi_io_t : std_logic_vector(3 downto 0);

    -- Wire between DUT and flash model
    signal flash_io_to_dut   : std_logic_vector(3 downto 0);
    signal flash_io_from_dut : std_logic_vector(3 downto 0);

    signal test_done : boolean := false;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not test_done else '0';

    -- Bi-directional IO wiring: resolve tristate
    -- When DUT drives (spi_io_t(i)='0'), flash sees DUT output
    -- When DUT is input (spi_io_t(i)='1'), DUT sees flash output
    gen_io : for i in 0 to 3 generate
        spi_io_i(i) <= flash_io_to_dut(i) when spi_io_t(i) = '1' else spi_io_o(i);
        flash_io_from_dut(i) <= spi_io_o(i) when spi_io_t(i) = '0' else 'Z';
    end generate;

    -- DUT: QSPI PHY (x4 mode, 3-byte address, CLK_DIV=2)
    u_dut : entity work.qspi_phy
        generic map (
            G_CLK_DIV    => 2,
            G_ADDR_BYTES => 3,
            G_DATA_WIDTH => 4
        )
        port map (
            clk      => clk,
            rst_n    => rst_n,
            req      => phy_req,
            rsp      => phy_rsp,
            spi_sclk => spi_sclk,
            spi_cs_n => spi_cs_n,
            spi_io_o => spi_io_o,
            spi_io_i => spi_io_i,
            spi_io_t => spi_io_t
        );

    -- Flash model
    u_flash : entity work.qspi_flash_model
        generic map (
            G_SIZE_BYTES => 1048576,
            G_HEX_FILE   => "tests/vunit/qspi_test_data.hex",
            G_ADDR_BYTES => 3
        )
        port map (
            spi_sclk => spi_sclk,
            spi_cs_n => spi_cs_n,
            spi_io_o => flash_io_from_dut,
            spi_io_i => flash_io_to_dut,
            spi_io_t => spi_io_t
        );

    -- Main test process
    main : process
        variable test_pass : boolean := true;
    begin
        report "Starting qspi_phy tests";

        -- Reset
        rst_n <= '0';
        wait for CLK_PERIOD * 5;
        rst_n <= '1';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: READ_ID (0x9F) — read 3 bytes of JEDEC ID
        -----------------------------------------------------------------------
        report "Test 1: READ_ID";
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_READ_ID;
        phy_req.addr <= (others => '0');
        phy_req.addr_bytes <= QSPI_ADDR_NONE;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(3, 16));
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        -- Wait for response
        wait until phy_rsp.valid = '1' for 200 us;
        if phy_rsp.valid /= '1' then
            report "Test 1: Timeout waiting for READ_ID response" severity error;
            test_pass := false;
        else
            -- Check JEDEC ID: EF 40 18 in lowest 3 bytes
            if phy_rsp.rd_data(23 downto 16) /= SIM_JEDEC_MFR then
                report "Test 1: MFR ID mismatch, got " & to_hstring(phy_rsp.rd_data(23 downto 16))
                    severity error;
                test_pass := false;
            elsif phy_rsp.rd_data(15 downto 8) /= SIM_JEDEC_TYPE then
                report "Test 1: Type mismatch, got " & to_hstring(phy_rsp.rd_data(15 downto 8))
                    severity error;
                test_pass := false;
            elsif phy_rsp.rd_data(7 downto 0) /= SIM_JEDEC_CAP then
                report "Test 1: Capacity mismatch, got " & to_hstring(phy_rsp.rd_data(7 downto 0))
                    severity error;
                test_pass := false;
            else
                report "Test 1: READ_ID PASSED (EF4018)";
            end if;
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 2: FAST_READ_QUAD (0x6B) — read 16 bytes from address 0
        -- Hex file loaded: bytes 0x00..0x0F at addr 0
        -----------------------------------------------------------------------
        report "Test 2: FAST_READ_QUAD 16 bytes from addr 0";
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_FAST_READ_QUAD;
        phy_req.addr <= x"00000000";
        phy_req.addr_bytes <= QSPI_ADDR_3B;
        phy_req.dummy_cycles <= x"8";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(16, 16));
        phy_req.data_width <= SPI_X4;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 200 us;
        if phy_rsp.valid /= '1' then
            report "Test 2: Timeout" severity error;
            test_pass := false;
        elsif phy_rsp.rd_data /= x"000102030405060708090A0B0C0D0E0F" then
            report "Test 2: Data mismatch, expected 000102...0E0F, got " &
                to_hstring(phy_rsp.rd_data) severity error;
            test_pass := false;
        else
            report "Test 2: FAST_READ_QUAD PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 3: Sequential reads — two back-to-back READ_ID
        -----------------------------------------------------------------------
        report "Test 3: Sequential READ_ID";
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_READ_ID;
        phy_req.addr <= (others => '0');
        phy_req.addr_bytes <= QSPI_ADDR_NONE;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(3, 16));
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 200 us;
        if phy_rsp.valid /= '1' then
            report "Test 3a: Timeout" severity error;
            test_pass := false;
        elsif phy_rsp.rd_data(23 downto 0) /= x"EF4018" then
            report "Test 3a: ID mismatch" severity error;
            test_pass := false;
        else
            report "Test 3a: Second READ_ID PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -- Third read
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_READ_ID;
        phy_req.addr <= (others => '0');
        phy_req.addr_bytes <= QSPI_ADDR_NONE;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(3, 16));
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 200 us;
        if phy_rsp.valid /= '1' then
            report "Test 3b: Timeout" severity error;
            test_pass := false;
        elsif phy_rsp.rd_data(23 downto 0) /= x"EF4018" then
            report "Test 3b: ID mismatch" severity error;
            test_pass := false;
        else
            report "Test 3b: Third READ_ID PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 4: READ (0x03) — basic x1 read, 16 bytes from addr 0
        -----------------------------------------------------------------------
        report "Test 4: READ x1 16 bytes from addr 0";
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_READ;
        phy_req.addr <= x"00000000";
        phy_req.addr_bytes <= QSPI_ADDR_3B;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(16, 16));
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 500 us;
        if phy_rsp.valid /= '1' then
            report "Test 4: Timeout" severity error;
            test_pass := false;
        elsif phy_rsp.rd_data /= x"000102030405060708090A0B0C0D0E0F" then
            report "Test 4: Data mismatch, expected 000102...0E0F, got " &
                to_hstring(phy_rsp.rd_data) severity error;
            test_pass := false;
        else
            report "Test 4: READ x1 PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "QSPI PHY test PASSED";
        else
            report "QSPI PHY test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_qspi_phy_write.vhd
-- Standard: VHDL-2008
-- Testbench for qspi_phy write path
-- Tests: WRITE_ENABLE, SECTOR_ERASE, PAGE_PROGRAM, read-back verify

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.qspi_pkg.all;

entity tb_qspi_phy_write is
end entity;

architecture tb of tb_qspi_phy_write is

    constant CLK_PERIOD : time := 10 ns;

    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    -- PHY request/response
    signal phy_req : qspi_phy_req_t := QSPI_PHY_REQ_INIT;
    signal phy_rsp : qspi_phy_rsp_t;

    -- Write byte streaming
    signal wr_byte_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal wr_byte_valid : std_logic := '0';
    signal wr_byte_ready : std_logic;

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

    -- Write byte feeder
    signal wr_feed_idx : natural := 0;

    -- Test address (safe offset above bitstream in real flash)
    constant TEST_ADDR : std_logic_vector(31 downto 0) := x"00400000";

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not test_done else '0';

    -- Bi-directional IO wiring
    gen_io : for i in 0 to 3 generate
        spi_io_i(i) <= flash_io_to_dut(i) when spi_io_t(i) = '1' else spi_io_o(i);
        flash_io_from_dut(i) <= spi_io_o(i) when spi_io_t(i) = '0' else 'Z';
    end generate;

    -- DUT: QSPI PHY (x1 mode for writes, CLK_DIV=2)
    u_dut : entity work.qspi_phy
        generic map (
            G_CLK_DIV    => 2,
            G_ADDR_BYTES => 3,
            G_DATA_WIDTH => 1
        )
        port map (
            clk           => clk,
            rst_n         => rst_n,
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

    -- Flash model (5MB to cover TEST_ADDR at 0x400000, no init = all 0xFF)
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

    -- Data always reflects current index (combinational)
    wr_byte_data <= std_logic_vector(to_unsigned(wr_feed_idx mod 256, 8));

    -- Write byte feeder: valid/ready handshake with counter
    wr_feed : process(clk)
    begin
        if rising_edge(clk) then
            -- Drive valid one cycle after ready appears
            if wr_byte_ready = '1' then
                wr_byte_valid <= '1';
            else
                wr_byte_valid <= '0';
            end if;

            -- Advance on completed handshake (both valid and ready)
            if wr_byte_ready = '1' and wr_byte_valid = '1' then
                wr_feed_idx <= wr_feed_idx + 1;
            end if;
        end if;
    end process;

    -- Main test process
    main : process
        variable test_pass : boolean := true;
    begin
        report "Starting qspi_phy write tests";

        -- Reset
        rst_n <= '0';
        wait for CLK_PERIOD * 5;
        rst_n <= '1';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: WRITE_ENABLE (0x06) — check WEL bit
        -----------------------------------------------------------------------
        report "Test 1: WRITE_ENABLE";
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_WRITE_ENABLE;
        phy_req.addr_bytes <= QSPI_ADDR_NONE;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= (others => '0');
        phy_req.wr_bytes <= (others => '0');
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 200 us;
        if phy_rsp.valid /= '1' then
            report "Test 1: Timeout" severity error;
            test_pass := false;
        else
            report "Test 1: WRITE_ENABLE completed";
        end if;
        wait for CLK_PERIOD * 10;

        -- Read STATUS to verify WEL=1
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_READ_STATUS;
        phy_req.addr_bytes <= QSPI_ADDR_NONE;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(1, 16));
        phy_req.wr_bytes <= (others => '0');
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 200 us;
        if phy_rsp.valid /= '1' then
            report "Test 1: STATUS timeout" severity error;
            test_pass := false;
        elsif phy_rsp.rd_data(1) /= '1' then
            report "Test 1: WEL not set, status=" & to_hstring(phy_rsp.rd_data(7 downto 0))
                severity error;
            test_pass := false;
        else
            report "Test 1: WRITE_ENABLE PASSED (WEL=1)";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 2: SECTOR_ERASE at TEST_ADDR
        -----------------------------------------------------------------------
        report "Test 2: SECTOR_ERASE";
        -- WREN first
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_WRITE_ENABLE;
        phy_req.addr_bytes <= QSPI_ADDR_NONE;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= (others => '0');
        phy_req.wr_bytes <= (others => '0');
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';
        wait until phy_rsp.valid = '1' for 200 us;
        wait for CLK_PERIOD * 10;

        -- Erase
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_SECTOR_ERASE;
        phy_req.addr <= TEST_ADDR;
        phy_req.addr_bytes <= QSPI_ADDR_3B;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= (others => '0');
        phy_req.wr_bytes <= (others => '0');
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 500 us;
        if phy_rsp.valid /= '1' then
            report "Test 2: Erase timeout" severity error;
            test_pass := false;
        else
            report "Test 2: SECTOR_ERASE command sent";
        end if;
        wait for CLK_PERIOD * 10;

        -- Poll WIP until clear
        for i in 0 to 100 loop
            phy_req.valid <= '1';
            phy_req.cmd <= SPI_CMD_READ_STATUS;
            phy_req.addr_bytes <= QSPI_ADDR_NONE;
            phy_req.dummy_cycles <= x"0";
            phy_req.rd_bytes <= std_logic_vector(to_unsigned(1, 16));
            phy_req.wr_bytes <= (others => '0');
            phy_req.data_width <= SPI_X1;
            wait until rising_edge(clk);
            phy_req.valid <= '0';
            wait until phy_rsp.valid = '1' for 200 us;
            exit when phy_rsp.rd_data(0) = '0';
            wait for CLK_PERIOD * 10;
        end loop;

        if phy_rsp.rd_data(0) = '1' then
            report "Test 2: WIP stuck" severity error;
            test_pass := false;
        else
            report "Test 2: SECTOR_ERASE PASSED (WIP cleared)";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 3: Read erased sector — verify 0xFF
        -----------------------------------------------------------------------
        report "Test 3: Read erased sector";
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_FAST_READ;
        phy_req.addr <= TEST_ADDR;
        phy_req.addr_bytes <= QSPI_ADDR_3B;
        phy_req.dummy_cycles <= x"8";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(16, 16));
        phy_req.wr_bytes <= (others => '0');
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 500 us;
        if phy_rsp.valid /= '1' then
            report "Test 3: Timeout" severity error;
            test_pass := false;
        elsif phy_rsp.rd_data /= x"FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" then
            report "Test 3: Not erased, got " & to_hstring(phy_rsp.rd_data)
                severity error;
            test_pass := false;
        else
            report "Test 3: Read erased sector PASSED (all 0xFF)";
        end if;
        wait for CLK_PERIOD * 10;

        -----------------------------------------------------------------------
        -- Test 4: PAGE_PROGRAM 16 bytes at TEST_ADDR
        -----------------------------------------------------------------------
        report "Test 4: PAGE_PROGRAM 16 bytes";
        -- WREN
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_WRITE_ENABLE;
        phy_req.addr_bytes <= QSPI_ADDR_NONE;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= (others => '0');
        phy_req.wr_bytes <= (others => '0');
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';
        wait until phy_rsp.valid = '1' for 200 us;
        wait for CLK_PERIOD * 10;

        -- PP: 16 bytes
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_PAGE_PROGRAM;
        phy_req.addr <= TEST_ADDR;
        phy_req.addr_bytes <= QSPI_ADDR_3B;
        phy_req.dummy_cycles <= x"0";
        phy_req.rd_bytes <= (others => '0');
        phy_req.wr_bytes <= std_logic_vector(to_unsigned(16, 16));
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 1 ms;
        if phy_rsp.valid /= '1' then
            report "Test 4: PP timeout" severity error;
            test_pass := false;
        else
            report "Test 4: PAGE_PROGRAM sent";
        end if;
        wait for CLK_PERIOD * 10;

        -- Poll WIP
        for i in 0 to 100 loop
            phy_req.valid <= '1';
            phy_req.cmd <= SPI_CMD_READ_STATUS;
            phy_req.addr_bytes <= QSPI_ADDR_NONE;
            phy_req.dummy_cycles <= x"0";
            phy_req.rd_bytes <= std_logic_vector(to_unsigned(1, 16));
            phy_req.wr_bytes <= (others => '0');
            phy_req.data_width <= SPI_X1;
            wait until rising_edge(clk);
            phy_req.valid <= '0';
            wait until phy_rsp.valid = '1' for 200 us;
            exit when phy_rsp.rd_data(0) = '0';
            wait for CLK_PERIOD * 10;
        end loop;

        -----------------------------------------------------------------------
        -- Test 5: Read back and verify written data
        -----------------------------------------------------------------------
        report "Test 5: Read back verify";
        phy_req.valid <= '1';
        phy_req.cmd <= SPI_CMD_FAST_READ;
        phy_req.addr <= TEST_ADDR;
        phy_req.addr_bytes <= QSPI_ADDR_3B;
        phy_req.dummy_cycles <= x"8";
        phy_req.rd_bytes <= std_logic_vector(to_unsigned(16, 16));
        phy_req.wr_bytes <= (others => '0');
        phy_req.data_width <= SPI_X1;
        wait until rising_edge(clk);
        phy_req.valid <= '0';

        wait until phy_rsp.valid = '1' for 500 us;
        if phy_rsp.valid /= '1' then
            report "Test 5: Timeout" severity error;
            test_pass := false;
        else
            -- The wr_feed process writes bytes 0x00, 0x01, ... 0x0F
            -- PHY shifts MSB-first, so rd_data should be 000102...0E0F
            if phy_rsp.rd_data /= x"000102030405060708090A0B0C0D0E0F" then
                report "Test 5: Data mismatch, got " & to_hstring(phy_rsp.rd_data)
                    severity error;
                test_pass := false;
            else
                report "Test 5: Read back verify PASSED";
            end if;
        end if;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "QSPI PHY write test PASSED";
        else
            report "QSPI PHY write test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

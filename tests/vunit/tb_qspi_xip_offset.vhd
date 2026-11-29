-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_qspi_xip_offset.vhd
-- Standard: VHDL-2008
-- Testbench for qspi_xip: G_FLASH_OFFSET and dbg_rd_toggle
-- Verifies:
--   1. Flash reads are offset by G_FLASH_OFFSET (data at 0x200000 in flash)
--   2. dbg_rd_toggle toggles on each completed AXI read
--   3. x1 SPI mode (0x03 READ, 0 dummy cycles) works correctly

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.qspi_pkg.all;

entity tb_qspi_xip_offset is
end entity;

architecture tb of tb_qspi_xip_offset is

    constant CLK_PERIOD : time := 10 ns;
    constant FLASH_OFFSET : natural := 16;       -- 0x10 offset (testable without huge hex file)
    constant FLASH_SIZE : natural := 1048576;    -- 1MB

    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    -- AXI4 interface
    signal axi_in  : axi4_m2s_t := AXI4_M2S_INIT;
    signal axi_out : axi4_s2m_t;

    -- Debug toggle
    signal rd_toggle : std_logic;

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

    -- Bi-directional IO wiring
    gen_io : for i in 0 to 3 generate
        spi_io_i(i) <= flash_io_to_dut(i) when spi_io_t(i) = '1' else spi_io_o(i);
        flash_io_from_dut(i) <= spi_io_o(i) when spi_io_t(i) = '0' else 'Z';
    end generate;

    -- DUT: QSPI XIP controller with offset and x1 mode
    u_dut : entity work.qspi_xip
        generic map (
            G_CLK_DIV         => 2,
            G_READ_CMD        => SPI_CMD_READ,     -- 0x03: x1 read, no dummy
            G_DUMMY_CYCLES    => 0,
            G_ADDR_BYTES      => 3,
            G_DATA_WIDTH      => 1,                -- SPI x1
            G_FLASH_SIZE_LOG2 => 20,               -- 1MB window
            G_FLASH_OFFSET    => FLASH_OFFSET      -- 2MB offset in flash
        )
        port map (
            clk           => clk,
            rst_n         => rst_n,
            axi_in        => axi_in,
            axi_out       => axi_out,
            dbg_rd_toggle => rd_toggle,
            spi_sclk      => spi_sclk,
            spi_cs_n      => spi_cs_n,
            spi_io_o      => spi_io_o,
            spi_io_i      => spi_io_i,
            spi_io_t      => spi_io_t
        );

    -- Flash model: 1MB, data at offset 0x10
    -- Hex file: 16 bytes of FF (addr 0-15) then test pattern at addr 16-31
    u_flash : entity work.qspi_flash_model
        generic map (
            G_SIZE_BYTES => FLASH_SIZE,
            G_HEX_FILE   => "tests/vunit/qspi_offset_test_data.hex",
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
        variable toggle_before : std_logic;
        variable toggle_after  : std_logic;
    begin
        report "Starting qspi_xip offset + toggle tests";

        -- Reset
        rst_n <= '0';
        wait for CLK_PERIOD * 5;
        rst_n <= '1';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: Read from AXI addr 0 should read flash at FLASH_OFFSET
        -- Hex file has 0xAA BB CC DD ... at offset 0x200000
        -----------------------------------------------------------------------
        report "Test 1: AXI read at addr 0 -> flash offset 0x10";

        -- Capture toggle state before read
        toggle_before := rd_toggle;

        wait until axi_out.arready = '1' and rising_edge(clk);

        axi_in.arid <= x"1";
        axi_in.araddr <= (others => '0');  -- AXI addr 0
        axi_in.arlen <= AXI_LEN_1;
        axi_in.arsize <= AXI_SIZE_16;
        axi_in.arburst <= AXI_BURST_INCR;
        axi_in.arvalid <= '1';
        wait until rising_edge(clk);
        axi_in.arvalid <= '0';

        axi_in.rready <= '1';
        wait until axi_out.rvalid = '1' and rising_edge(clk) for 500 us;
        if axi_out.rvalid /= '1' then
            report "Test 1: Timeout waiting for rvalid" severity error;
            test_pass := false;
        elsif axi_out.rdata /= x"44332211DDCCBBAA44332211DDCCBBAA" then
            report "Test 1: Data mismatch, expected 44332211DDCCBBAA..., got " &
                to_hstring(axi_out.rdata) severity error;
            test_pass := false;
        else
            report "Test 1: Offset read PASSED";
        end if;
        axi_in.rready <= '0';

        -- Check toggle changed
        wait for CLK_PERIOD * 2;
        toggle_after := rd_toggle;
        if toggle_after = toggle_before then
            report "Test 1: dbg_rd_toggle did not toggle after read" severity error;
            test_pass := false;
        else
            report "Test 1: dbg_rd_toggle toggled correctly";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 2: Second read to verify toggle toggles again
        -----------------------------------------------------------------------
        report "Test 2: Second read toggle check";
        toggle_before := rd_toggle;

        wait until axi_out.arready = '1' and rising_edge(clk);

        axi_in.arid <= x"2";
        axi_in.araddr <= (others => '0');
        axi_in.arlen <= AXI_LEN_1;
        axi_in.arsize <= AXI_SIZE_16;
        axi_in.arburst <= AXI_BURST_INCR;
        axi_in.arvalid <= '1';
        wait until rising_edge(clk);
        axi_in.arvalid <= '0';

        axi_in.rready <= '1';
        wait until axi_out.rvalid = '1' and rising_edge(clk) for 500 us;
        if axi_out.rvalid /= '1' then
            report "Test 2: Timeout" severity error;
            test_pass := false;
        end if;
        axi_in.rready <= '0';

        wait for CLK_PERIOD * 2;
        toggle_after := rd_toggle;
        if toggle_after = toggle_before then
            report "Test 2: dbg_rd_toggle did not toggle on second read" severity error;
            test_pass := false;
        else
            report "Test 2: Second toggle PASSED";
        end if;
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 3: Toggle starts at '0' after reset
        -----------------------------------------------------------------------
        report "Test 3: Toggle initial state after reset";
        -- Reset and check
        rst_n <= '0';
        wait for CLK_PERIOD * 5;
        rst_n <= '1';
        wait for CLK_PERIOD * 2;

        if rd_toggle /= '0' then
            report "Test 3: dbg_rd_toggle should be '0' after reset, got " &
                std_logic'image(rd_toggle) severity error;
            test_pass := false;
        else
            report "Test 3: Initial toggle state PASSED";
        end if;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "QSPI XIP offset + toggle test PASSED";
        else
            report "QSPI XIP offset + toggle test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

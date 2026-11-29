-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- tb_qspi_xip.vhd
-- Standard: VHDL-2008
-- Testbench for qspi_xip: AXI4 slave -> QSPI XIP flash bridge
-- Tests: AXI4 read, multiple reads, write rejection, ID echo

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.qspi_pkg.all;

entity tb_qspi_xip is
end entity;

architecture tb of tb_qspi_xip is

    constant CLK_PERIOD : time := 10 ns;

    signal clk   : std_logic := '0';
    signal rst_n : std_logic := '0';

    -- AXI4 interface
    signal axi_in  : axi4_m2s_t := AXI4_M2S_INIT;
    signal axi_out : axi4_s2m_t;

    -- SPI signals (directly connect DUT to flash model)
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

    -- DUT: QSPI XIP controller
    u_dut : entity work.qspi_xip
        generic map (
            G_CLK_DIV        => 2,
            G_READ_CMD       => SPI_CMD_FAST_READ_QUAD,
            G_DUMMY_CYCLES   => 8,
            G_ADDR_BYTES     => 3,
            G_DATA_WIDTH     => 4,
            G_FLASH_SIZE_LOG2 => 20  -- 1MB
        )
        port map (
            clk           => clk,
            rst_n         => rst_n,
            axi_in        => axi_in,
            axi_out       => axi_out,
            dbg_rd_toggle => open,
            spi_sclk      => spi_sclk,
            spi_cs_n      => spi_cs_n,
            spi_io_o      => spi_io_o,
            spi_io_i      => spi_io_i,
            spi_io_t      => spi_io_t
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
        report "Starting qspi_xip tests";

        -- Reset
        rst_n <= '0';
        wait for CLK_PERIOD * 5;
        rst_n <= '1';
        wait for CLK_PERIOD * 2;

        -----------------------------------------------------------------------
        -- Test 1: AXI4 read from address 0 (hex data: 00 01 02 ... 0F)
        -----------------------------------------------------------------------
        report "Test 1: AXI4 read from address 0";
        -- Wait for arready
        wait until axi_out.arready = '1' and rising_edge(clk);

        -- Issue read request
        axi_in.arid <= x"5";
        axi_in.araddr <= (others => '0');
        axi_in.arlen <= AXI_LEN_1;
        axi_in.arsize <= AXI_SIZE_16;
        axi_in.arburst <= AXI_BURST_INCR;
        axi_in.arvalid <= '1';
        wait until rising_edge(clk);
        axi_in.arvalid <= '0';

        -- Wait for rvalid
        axi_in.rready <= '1';
        wait until axi_out.rvalid = '1' and rising_edge(clk) for 200 us;
        if axi_out.rvalid /= '1' then
            report "Test 1: Timeout waiting for rvalid" severity error;
            test_pass := false;
        elsif axi_out.rdata /= x"0F0E0D0C0B0A09080706050403020100" then
            report "Test 1: Data mismatch, expected 0F0E0D0C...020100, got " &
                to_hstring(axi_out.rdata) severity error;
            test_pass := false;
        elsif axi_out.rid /= x"5" then
            report "Test 1: ID echo mismatch, expected 5, got " &
                to_hstring(axi_out.rid) severity error;
            test_pass := false;
        elsif axi_out.rresp /= AXI_RESP_OKAY then
            report "Test 1: Bad rresp" severity error;
            test_pass := false;
        elsif axi_out.rlast /= '1' then
            report "Test 1: rlast not asserted" severity error;
            test_pass := false;
        else
            report "Test 1: AXI4 read PASSED (0F0E0D0C...020100, rid=5)";
        end if;
        axi_in.rready <= '0';
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 2: Second AXI4 read with different ID
        -----------------------------------------------------------------------
        report "Test 2: AXI4 read with different ID";
        wait until axi_out.arready = '1' and rising_edge(clk);

        axi_in.arid <= x"A";
        axi_in.araddr <= x"0000000000000100";  -- addr 256
        axi_in.arlen <= AXI_LEN_1;
        axi_in.arsize <= AXI_SIZE_16;
        axi_in.arburst <= AXI_BURST_INCR;
        axi_in.arvalid <= '1';
        wait until rising_edge(clk);
        axi_in.arvalid <= '0';

        axi_in.rready <= '1';
        wait until axi_out.rvalid = '1' and rising_edge(clk) for 200 us;
        if axi_out.rvalid /= '1' then
            report "Test 2: Timeout" severity error;
            test_pass := false;
        elsif axi_out.rid /= x"A" then
            report "Test 2: ID echo mismatch, expected A, got " &
                to_hstring(axi_out.rid) severity error;
            test_pass := false;
        elsif axi_out.rdata /= x"FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" then
            report "Test 2: Data mismatch" severity error;
            test_pass := false;
        else
            report "Test 2: Second read PASSED (rid=A)";
        end if;
        axi_in.rready <= '0';
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 3: Write rejection (SLVERR)
        -----------------------------------------------------------------------
        report "Test 3: Write rejection";
        wait until axi_out.awready = '1' and rising_edge(clk);

        axi_in.awid <= x"3";
        axi_in.awaddr <= (others => '0');
        axi_in.awlen <= AXI_LEN_1;
        axi_in.awsize <= AXI_SIZE_16;
        axi_in.awburst <= AXI_BURST_INCR;
        axi_in.awvalid <= '1';
        wait until rising_edge(clk);
        axi_in.awvalid <= '0';

        -- Provide write data
        wait until axi_out.wready = '1' and rising_edge(clk);
        axi_in.wdata <= (others => '1');
        axi_in.wstrb <= (others => '1');
        axi_in.wlast <= '1';
        axi_in.wvalid <= '1';
        wait until rising_edge(clk);
        axi_in.wvalid <= '0';

        -- Wait for write response
        axi_in.bready <= '1';
        wait until axi_out.bvalid = '1' and rising_edge(clk) for 10 us;
        if axi_out.bvalid /= '1' then
            report "Test 3: Timeout waiting for bvalid" severity error;
            test_pass := false;
        elsif axi_out.bresp /= AXI_RESP_SLVERR then
            report "Test 3: Expected SLVERR, got " & to_hstring(axi_out.bresp) severity error;
            test_pass := false;
        elsif axi_out.bid /= x"3" then
            report "Test 3: bid mismatch, expected 3, got " &
                to_hstring(axi_out.bid) severity error;
            test_pass := false;
        else
            report "Test 3: Write rejection PASSED (SLVERR, bid=3)";
        end if;
        axi_in.bready <= '0';
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 4: Read after write rejection (verify controller still works)
        -----------------------------------------------------------------------
        report "Test 4: Read after write rejection";
        wait until axi_out.arready = '1' and rising_edge(clk);

        axi_in.arid <= x"7";
        axi_in.araddr <= x"0000000000000200";  -- addr 512
        axi_in.arlen <= AXI_LEN_1;
        axi_in.arsize <= AXI_SIZE_16;
        axi_in.arburst <= AXI_BURST_INCR;
        axi_in.arvalid <= '1';
        wait until rising_edge(clk);
        axi_in.arvalid <= '0';

        axi_in.rready <= '1';
        wait until axi_out.rvalid = '1' and rising_edge(clk) for 200 us;
        if axi_out.rvalid /= '1' then
            report "Test 4: Timeout" severity error;
            test_pass := false;
        elsif axi_out.rdata /= x"FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" then
            report "Test 4: Data mismatch" severity error;
            test_pass := false;
        elsif axi_out.rid /= x"7" then
            report "Test 4: ID mismatch" severity error;
            test_pass := false;
        else
            report "Test 4: Read after write PASSED";
        end if;
        axi_in.rready <= '0';
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Test 5: Non-aligned address (lower 4 bits should be ignored)
        -- addr 0x07 -> aligned to 0x00 -> same 16B block as Test 1
        -----------------------------------------------------------------------
        report "Test 5: Non-aligned address read (addr 0x07)";
        wait until axi_out.arready = '1' and rising_edge(clk);

        axi_in.arid <= x"B";
        axi_in.araddr <= x"0000000000000007";  -- addr 7, aligns to 0
        axi_in.arlen <= AXI_LEN_1;
        axi_in.arsize <= AXI_SIZE_16;
        axi_in.arburst <= AXI_BURST_INCR;
        axi_in.arvalid <= '1';
        wait until rising_edge(clk);
        axi_in.arvalid <= '0';

        axi_in.rready <= '1';
        wait until axi_out.rvalid = '1' and rising_edge(clk) for 200 us;
        if axi_out.rvalid /= '1' then
            report "Test 5: Timeout" severity error;
            test_pass := false;
        elsif axi_out.rdata /= x"0F0E0D0C0B0A09080706050403020100" then
            report "Test 5: Data mismatch, expected 0F0E0D0C...020100, got " &
                to_hstring(axi_out.rdata) severity error;
            test_pass := false;
        elsif axi_out.rid /= x"B" then
            report "Test 5: ID mismatch, expected B, got " &
                to_hstring(axi_out.rid) severity error;
            test_pass := false;
        else
            report "Test 5: Non-aligned address PASSED";
        end if;
        axi_in.rready <= '0';
        wait for CLK_PERIOD * 20;

        -----------------------------------------------------------------------
        -- Final result
        -----------------------------------------------------------------------
        wait for CLK_PERIOD * 5;
        if test_pass then
            report "QSPI XIP test PASSED";
        else
            report "QSPI XIP test FAILED" severity failure;
        end if;

        test_done <= true;
        wait;
    end process;

end architecture;

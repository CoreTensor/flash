-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- qspi_phy.vhd
-- Standard: VHDL-2008
-- SPI bit-level PHY for NOR flash
-- Supports x1/x2/x4 data width, configurable clock divider
-- SPI Mode 0: CPOL=0, CPHA=0
-- FSM: IDLE→CMD→ADDR→DUMMY→DATA_RD/DATA_WR→CS_DEASSERT→IDLE

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.qspi_pkg.all;

entity qspi_phy is
    generic (
        G_CLK_DIV    : natural := 2;   -- sclk = sys_clk / (2 * G_CLK_DIV), must be >= 2
        G_ADDR_BYTES : natural := 3;   -- Default address bytes (3 or 4)
        G_DATA_WIDTH : natural := 4    -- Default data width (1, 2, or 4)
    );
    port (
        clk      : in  std_logic;
        rst_n    : in  std_logic;

        -- PHY request/response interface
        req      : in  qspi_phy_req_t;
        rsp      : out qspi_phy_rsp_t;

        -- Write byte streaming interface
        wr_byte_data  : in  std_logic_vector(7 downto 0) := x"00";
        wr_byte_valid : in  std_logic := '0';
        wr_byte_ready : out std_logic;

        -- SPI signals
        spi_sclk : out std_logic;
        spi_cs_n : out std_logic;
        spi_io_o : out std_logic_vector(3 downto 0);  -- Output data
        spi_io_i : in  std_logic_vector(3 downto 0);  -- Input data
        spi_io_t : out std_logic_vector(3 downto 0)   -- Tristate: '1'=input, '0'=output
    );
end entity qspi_phy;

architecture rtl of qspi_phy is

    type state_t is (
        ST_IDLE,
        ST_CMD,
        ST_ADDR,
        ST_DUMMY,
        ST_DATA_RD,
        ST_DATA_WR,
        ST_CS_DEASSERT
    );
    signal state : state_t := ST_IDLE;

    -- Clock divider
    signal clk_cnt    : natural range 0 to G_CLK_DIV-1 := 0;
    signal sclk_r     : std_logic := '0';
    signal sclk_en    : std_logic := '0';  -- Enable sclk toggling
    signal sclk_rise  : std_logic := '0';  -- Pulse on sclk rising edge
    signal sclk_fall  : std_logic := '0';  -- Pulse on sclk falling edge

    -- Latched request
    signal lat_cmd          : std_logic_vector(7 downto 0) := (others => '0');
    signal lat_addr         : std_logic_vector(31 downto 0) := (others => '0');
    signal lat_addr_bits    : natural := 0;
    signal lat_dummy_cycles : natural := 0;
    signal lat_rd_bytes     : natural := 0;
    signal lat_wr_bytes     : natural := 0;
    signal lat_data_width   : qspi_data_width_t := SPI_X1;

    -- Write data shift register
    signal wr_shift_reg    : std_logic_vector(7 downto 0) := (others => '0');
    signal wr_byte_ready_r : std_logic := '0';
    signal wr_byte_loaded  : std_logic := '0';

    -- Shift counters
    signal bit_cnt    : natural := 0;
    signal byte_cnt   : natural := 0;
    signal bits_per_clk : natural := 1;

    -- Read shift register (128 bits max)
    signal shift_reg  : std_logic_vector(127 downto 0) := (others => '0');

    -- CS# deassert counter (ensure 50ns minimum high time)
    constant CS_DEASSERT_CYCLES : natural := 5;  -- 50ns at 100MHz
    signal cs_cnt : natural := 0;

    -- Registered outputs
    signal cs_n_r : std_logic := '1';
    signal io_o_r : std_logic_vector(3 downto 0) := (others => '0');
    signal io_t_r : std_logic_vector(3 downto 0) := "1111";

begin

    -- Drive outputs
    spi_sclk <= sclk_r and sclk_en;
    spi_cs_n <= cs_n_r;
    spi_io_o <= io_o_r;
    spi_io_t <= io_t_r;
    wr_byte_ready <= wr_byte_ready_r;

    ---------------------------------------------------------------------------
    -- Clock Divider
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                clk_cnt <= 0;
                sclk_r <= '0';
                sclk_rise <= '0';
                sclk_fall <= '0';
            else
                sclk_rise <= '0';
                sclk_fall <= '0';
                if sclk_en = '1' then
                    if clk_cnt = G_CLK_DIV - 1 then
                        clk_cnt <= 0;
                        sclk_r <= not sclk_r;
                        if sclk_r = '0' then
                            sclk_rise <= '1';
                        else
                            sclk_fall <= '1';
                        end if;
                    else
                        clk_cnt <= clk_cnt + 1;
                    end if;
                else
                    clk_cnt <= 0;
                    sclk_r <= '0';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Main FSM
    ---------------------------------------------------------------------------
    process(clk)
        variable addr_byte_cnt : natural;
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                state <= ST_IDLE;
                rsp.valid <= '0';
                rsp.rd_data <= (others => '0');
                cs_n_r <= '1';
                io_o_r <= (others => '0');
                io_t_r <= "1111";
                sclk_en <= '0';
                bit_cnt <= 0;
                byte_cnt <= 0;
                shift_reg <= (others => '0');
                cs_cnt <= 0;
                wr_byte_loaded <= '0';
            else
                -- Default: deassert response valid after one cycle
                rsp.valid <= '0';
                wr_byte_ready_r <= '0';

                case state is
                    when ST_IDLE =>
                        cs_n_r <= '1';
                        sclk_en <= '0';
                        io_t_r <= "1111";

                        if req.valid = '1' then
                            -- Latch request
                            lat_cmd <= req.cmd;
                            lat_addr <= req.addr;
                            lat_dummy_cycles <= to_integer(unsigned(req.dummy_cycles));
                            lat_rd_bytes <= to_integer(unsigned(req.rd_bytes));
                            lat_wr_bytes <= to_integer(unsigned(req.wr_bytes));
                            lat_data_width <= req.data_width;

                            -- Decode address bytes
                            case req.addr_bytes is
                                when QSPI_ADDR_3B   => lat_addr_bits <= 24;
                                when QSPI_ADDR_4B   => lat_addr_bits <= 32;
                                when others          => lat_addr_bits <= 0;
                            end case;

                            -- Bits per clock for data phase
                            case req.data_width is
                                when SPI_X4 => bits_per_clk <= 4;
                                when SPI_X2 => bits_per_clk <= 2;
                                when SPI_X1 => bits_per_clk <= 1;
                            end case;

                            -- Assert CS#, prepare for command phase
                            cs_n_r <= '0';
                            bit_cnt <= 0;
                            byte_cnt <= 0;
                            shift_reg <= (others => '0');

                            -- Drive cmd MSB on IO[0]
                            io_o_r <= "000" & req.cmd(7);
                            io_t_r <= "1110";  -- IO[0] is output
                            sclk_en <= '1';
                            state <= ST_CMD;
                        end if;

                    when ST_CMD =>
                        -- Send command byte on IO[0], MSB first
                        -- Data changes on falling sclk edge, sampled on rising
                        if sclk_fall = '1' then
                            bit_cnt <= bit_cnt + 1;
                            io_o_r <= "000" & lat_cmd(6 - bit_cnt);
                            io_t_r <= "1110";
                        end if;

                        if sclk_rise = '1' then
                            if bit_cnt = 7 then
                                -- Command byte done
                                bit_cnt <= 0;
                                if lat_addr_bits > 0 then
                                    state <= ST_ADDR;
                                elsif lat_dummy_cycles > 0 then
                                    state <= ST_DUMMY;
                                    io_t_r <= "1111";
                                elsif lat_rd_bytes > 0 then
                                    state <= ST_DATA_RD;
                                    io_t_r <= "1111";
                                elsif lat_wr_bytes > 0 then
                                    state <= ST_DATA_WR;
                                    bit_cnt <= 0;
                                    byte_cnt <= 0;
                                    wr_byte_loaded <= '0';
                                else
                                    state <= ST_CS_DEASSERT;
                                    cs_cnt <= 0;
                                end if;
                            end if;
                        end if;

                    when ST_ADDR =>
                        -- Send address on IO[0], MSB first
                        if sclk_fall = '1' then
                            io_o_r <= "000" & lat_addr(lat_addr_bits - 1 - bit_cnt);
                            io_t_r <= "1110";
                            bit_cnt <= bit_cnt + 1;
                        end if;

                        if sclk_rise = '1' then
                            if bit_cnt = lat_addr_bits then
                                bit_cnt <= 0;
                                if lat_dummy_cycles > 0 then
                                    state <= ST_DUMMY;
                                    io_t_r <= "1111";
                                elsif lat_rd_bytes > 0 then
                                    state <= ST_DATA_RD;
                                    io_t_r <= "1111";
                                elsif lat_wr_bytes > 0 then
                                    state <= ST_DATA_WR;
                                    bit_cnt <= 0;
                                    byte_cnt <= 0;
                                    wr_byte_loaded <= '0';
                                else
                                    state <= ST_CS_DEASSERT;
                                    cs_cnt <= 0;
                                end if;
                            end if;
                        end if;

                    when ST_DUMMY =>
                        -- Clock dummy cycles, IO tristated
                        io_t_r <= "1111";
                        if sclk_rise = '1' then
                            bit_cnt <= bit_cnt + 1;
                            if bit_cnt = lat_dummy_cycles - 1 then
                                bit_cnt <= 0;
                                byte_cnt <= 0;
                                if lat_rd_bytes > 0 then
                                    state <= ST_DATA_RD;
                                else
                                    state <= ST_CS_DEASSERT;
                                    cs_cnt <= 0;
                                end if;
                            end if;
                        end if;

                    when ST_DATA_RD =>
                        -- Read data from flash
                        io_t_r <= "1111";  -- All inputs

                        if sclk_rise = '1' then
                            case lat_data_width is
                                when SPI_X4 =>
                                    -- 4 bits per clock: shift in IO[3:0]
                                    shift_reg <= shift_reg(123 downto 0) & spi_io_i;
                                    bit_cnt <= bit_cnt + 4;

                                when SPI_X2 =>
                                    -- 2 bits per clock: shift in IO[1:0]
                                    shift_reg <= shift_reg(125 downto 0) & spi_io_i(1 downto 0);
                                    bit_cnt <= bit_cnt + 2;

                                when SPI_X1 =>
                                    -- 1 bit per clock on IO[1] (MISO)
                                    shift_reg <= shift_reg(126 downto 0) & spi_io_i(1);
                                    bit_cnt <= bit_cnt + 1;
                            end case;

                            if bit_cnt + bits_per_clk >= lat_rd_bytes * 8 then
                                -- All bytes received
                                state <= ST_CS_DEASSERT;
                                cs_cnt <= 0;
                            end if;
                        end if;

                    when ST_DATA_WR =>
                        -- Write data to flash on IO[0], MSB first, x1 mode
                        io_t_r <= "1110";  -- IO[0] is output

                        if wr_byte_loaded = '0' then
                            -- Waiting for byte: pause SPI clock, assert ready
                            sclk_en <= '0';
                            wr_byte_ready_r <= '1';
                            -- Proper valid/ready handshake: only latch when
                            -- both valid AND ready were '1' on the pre-edge
                            if wr_byte_valid = '1' and wr_byte_ready_r = '1' then
                                wr_shift_reg <= wr_byte_data;
                                wr_byte_loaded <= '1';
                                wr_byte_ready_r <= '0';
                                sclk_en <= '1';
                                io_o_r <= "000" & wr_byte_data(7);
                            end if;
                        else
                            -- Shifting byte out on sclk edges
                            if sclk_fall = '1' then
                                io_o_r <= "000" & wr_shift_reg(7 - bit_cnt);
                            end if;

                            if sclk_rise = '1' then
                                bit_cnt <= bit_cnt + 1;
                                if bit_cnt = 7 then
                                    -- Byte done
                                    bit_cnt <= 0;
                                    byte_cnt <= byte_cnt + 1;
                                    wr_byte_loaded <= '0';
                                    if byte_cnt + 1 >= lat_wr_bytes then
                                        -- All bytes written
                                        state <= ST_CS_DEASSERT;
                                        cs_cnt <= 0;
                                    end if;
                                end if;
                            end if;
                        end if;

                    when ST_CS_DEASSERT =>
                        -- Deassert CS# and wait minimum high time
                        cs_n_r <= '1';
                        sclk_en <= '0';
                        io_t_r <= "1111";

                        cs_cnt <= cs_cnt + 1;
                        if cs_cnt = CS_DEASSERT_CYCLES - 1 then
                            -- Output response
                            rsp.valid <= '1';
                            rsp.rd_data <= shift_reg;
                            state <= ST_IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

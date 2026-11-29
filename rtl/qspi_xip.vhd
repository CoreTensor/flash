-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- qspi_xip.vhd
-- Standard: VHDL-2008
-- AXI4 slave -> QSPI XIP flash bridge
-- Read-only: AXI4 reads drive QSPI PHY, writes return SLVERR
-- Follows boot_rom.vhd AXI4 pattern

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.qspi_pkg.all;

entity qspi_xip is
    generic (
        G_CLK_DIV         : natural := 2;
        G_READ_CMD        : std_logic_vector(7 downto 0) := SPI_CMD_FAST_READ_QUAD;
        G_DUMMY_CYCLES    : natural := 8;
        G_ADDR_BYTES      : natural := 3;     -- 3 or 4
        G_DATA_WIDTH      : natural := 4;     -- 1, 2, or 4
        G_FLASH_SIZE_LOG2 : natural := 24;    -- log2(flash size in bytes)
        G_FLASH_OFFSET    : natural := 0      -- Base offset in flash (e.g. 0x200000)
    );
    port (
        clk      : in  std_logic;
        rst_n    : in  std_logic;

        -- AXI4 slave interface
        axi_in   : in  axi4_m2s_t;
        axi_out  : out axi4_s2m_t;

        -- Debug: toggles on each completed AXI read
        dbg_rd_toggle : out std_logic;

        -- SPI signals
        spi_sclk : out std_logic;
        spi_cs_n : out std_logic;
        spi_io_o : out std_logic_vector(3 downto 0);
        spi_io_i : in  std_logic_vector(3 downto 0);
        spi_io_t : out std_logic_vector(3 downto 0)
    );
end entity qspi_xip;

architecture rtl of qspi_xip is

    -- PHY interface
    signal phy_req : qspi_phy_req_t := QSPI_PHY_REQ_INIT;
    signal phy_rsp : qspi_phy_rsp_t;

    -- Read FSM
    type rd_state_t is (RD_ST_IDLE, RD_ST_PHY_REQ, RD_ST_PHY_WAIT, RD_ST_DATA, RD_ST_WAIT);
    signal rd_state : rd_state_t := RD_ST_IDLE;

    -- Write FSM
    type wr_state_t is (WR_ST_IDLE, WR_ST_DATA, WR_ST_RESP);
    signal wr_state : wr_state_t := WR_ST_IDLE;

    -- Latched read transaction
    signal rd_id   : std_logic_vector(3 downto 0) := (others => '0');
    signal rd_addr : std_logic_vector(G_FLASH_SIZE_LOG2-1 downto 0) := (others => '0');
    signal rd_data_buf : std_logic_vector(127 downto 0) := (others => '0');

    -- Latched write transaction
    signal wr_id   : std_logic_vector(3 downto 0) := (others => '0');

    -- Debug toggle
    signal rd_toggle : std_logic := '0';

    -- Data width encoding for PHY
    function encode_data_width(w : natural) return qspi_data_width_t is
    begin
        case w is
            when 4      => return SPI_X4;
            when 2      => return SPI_X2;
            when others => return SPI_X1;
        end case;
    end function;

    -- Address bytes encoding for PHY
    function encode_addr_bytes(n : natural) return std_logic_vector is
    begin
        case n is
            when 4      => return QSPI_ADDR_4B;
            when 3      => return QSPI_ADDR_3B;
            when others => return QSPI_ADDR_NONE;
        end case;
    end function;

    -- Byte-reverse 128-bit value: PHY shifts MSB-first so byte 0 ends up
    -- at [127:120], but AXI4 expects byte 0 at [7:0] (little-endian lanes).
    function byte_reverse_128(d : std_logic_vector(127 downto 0))
        return std_logic_vector is
        variable r : std_logic_vector(127 downto 0);
    begin
        for i in 0 to 15 loop
            r(i*8+7 downto i*8) := d((15-i)*8+7 downto (15-i)*8);
        end loop;
        return r;
    end function;

begin

    -- Debug output
    dbg_rd_toggle <= rd_toggle;

    ---------------------------------------------------------------------------
    -- PHY Instance
    ---------------------------------------------------------------------------
    u_phy : entity work.qspi_phy
        generic map (
            G_CLK_DIV    => G_CLK_DIV,
            G_ADDR_BYTES => G_ADDR_BYTES,
            G_DATA_WIDTH => G_DATA_WIDTH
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

    ---------------------------------------------------------------------------
    -- AXI Read Channel FSM
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                rd_state <= RD_ST_IDLE;
                axi_out.arready <= '0';
                axi_out.rvalid <= '0';
                axi_out.rdata <= (others => '0');
                axi_out.rresp <= AXI_RESP_OKAY;
                axi_out.rlast <= '1';
                axi_out.rid <= (others => '0');
                phy_req <= QSPI_PHY_REQ_INIT;
                rd_data_buf <= (others => '0');
                rd_toggle <= '0';
            else
                -- Default: deassert PHY request valid after one cycle
                phy_req.valid <= '0';

                case rd_state is
                    when RD_ST_IDLE =>
                        axi_out.arready <= '1';
                        axi_out.rvalid <= '0';
                        if axi_in.arvalid = '1' and axi_out.arready = '1' then
                            -- Latch address and ID
                            rd_addr <= axi_in.araddr(G_FLASH_SIZE_LOG2-1 downto 0);
                            rd_id <= axi_in.arid;
                            axi_out.arready <= '0';
                            rd_state <= RD_ST_PHY_REQ;
                        end if;

                    when RD_ST_PHY_REQ =>
                        -- Issue PHY request: 16-byte read, lower 4 bits of addr ignored
                        -- Add flash offset so AXI addr 0 maps to G_FLASH_OFFSET in flash
                        phy_req.valid <= '1';
                        phy_req.cmd <= G_READ_CMD;
                        phy_req.addr <= std_logic_vector(
                            unsigned'(to_unsigned(G_FLASH_OFFSET, 32)) +
                            unsigned'(resize(unsigned(rd_addr(G_FLASH_SIZE_LOG2-1 downto 4)) & "0000", 32))
                        );
                        phy_req.addr_bytes <= encode_addr_bytes(G_ADDR_BYTES);
                        phy_req.dummy_cycles <= std_logic_vector(to_unsigned(G_DUMMY_CYCLES, 4));
                        phy_req.rd_bytes <= std_logic_vector(to_unsigned(16, 16));
                        phy_req.data_width <= encode_data_width(G_DATA_WIDTH);
                        rd_state <= RD_ST_PHY_WAIT;

                    when RD_ST_PHY_WAIT =>
                        -- Wait for PHY response
                        if phy_rsp.valid = '1' then
                            rd_data_buf <= byte_reverse_128(phy_rsp.rd_data);
                            rd_state <= RD_ST_DATA;
                        end if;

                    when RD_ST_DATA =>
                        -- Present data on R channel
                        axi_out.rdata <= rd_data_buf;
                        axi_out.rid <= rd_id;
                        axi_out.rresp <= AXI_RESP_OKAY;
                        axi_out.rlast <= '1';
                        axi_out.rvalid <= '1';
                        rd_state <= RD_ST_WAIT;

                    when RD_ST_WAIT =>
                        -- Hold rvalid until rready handshake
                        if axi_in.rready = '1' then
                            axi_out.rvalid <= '0';
                            rd_toggle <= not rd_toggle;
                            rd_state <= RD_ST_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- AXI Write Channel FSM (read-only, return SLVERR)
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                wr_state <= WR_ST_IDLE;
                axi_out.awready <= '0';
                axi_out.wready <= '0';
                axi_out.bvalid <= '0';
                axi_out.bresp <= AXI_RESP_OKAY;
                axi_out.bid <= (others => '0');
            else
                case wr_state is
                    when WR_ST_IDLE =>
                        axi_out.awready <= '1';
                        axi_out.wready <= '0';
                        axi_out.bvalid <= '0';
                        if axi_in.awvalid = '1' and axi_out.awready = '1' then
                            wr_id <= axi_in.awid;
                            axi_out.awready <= '0';
                            axi_out.wready <= '1';
                            wr_state <= WR_ST_DATA;
                        end if;

                    when WR_ST_DATA =>
                        if axi_in.wvalid = '1' and axi_out.wready = '1' then
                            axi_out.wready <= '0';
                            wr_state <= WR_ST_RESP;
                        end if;

                    when WR_ST_RESP =>
                        -- Drive response and wait for bready handshake
                        axi_out.bid <= wr_id;
                        axi_out.bresp <= AXI_RESP_SLVERR;
                        axi_out.bvalid <= '1';
                        if axi_in.bready = '1' then
                            wr_state <= WR_ST_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;

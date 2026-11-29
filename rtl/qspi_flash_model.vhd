-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- qspi_flash_model.vhd
-- Standard: VHDL-2008
-- Behavioral simulation model of a SPI NOR flash device
-- Supports: READ (0x03, 1-1-1), FAST_READ_QUAD (0x6B, 1-1-4),
--           FAST_READ_QUAD_4B (0x6C, 1-1-4, 4B addr), READ_ID (0x9F),
--           WRITE_ENABLE (0x06), WRITE_DISABLE (0x04),
--           READ_STATUS (0x05), WRITE_STATUS (0x01),
--           PAGE_PROGRAM (0x02), SECTOR_ERASE (0x20)
-- Byte array initialized from hex file or 0xFF (erased state)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

use work.qspi_pkg.all;
use work.safe_numeric_pkg.all;

entity qspi_flash_model is
    generic (
        G_SIZE_BYTES : natural := 1048576;  -- 1MB default
        G_HEX_FILE   : string := "";
        G_ADDR_BYTES : natural := 3         -- 3 or 4
    );
    port (
        spi_sclk : in  std_logic;
        spi_cs_n : in  std_logic;
        spi_io_o : in  std_logic_vector(3 downto 0);  -- DUT output -> model input
        spi_io_i : out std_logic_vector(3 downto 0);  -- model output -> DUT input
        spi_io_t : in  std_logic_vector(3 downto 0)   -- DUT tristate (1=input/hi-z)
    );
end entity qspi_flash_model;

architecture sim of qspi_flash_model is

    type mem_t is array (0 to G_SIZE_BYTES-1) of std_logic_vector(7 downto 0);

    impure function init_mem return mem_t is
        variable m : mem_t := (others => x"FF");
        file hex_file : text;
        variable line_buf : line;
        variable byte_val : std_logic_vector(7 downto 0);
        variable good : boolean;
        variable idx : natural := 0;
    begin
        if G_HEX_FILE /= "" then
            file_open(hex_file, G_HEX_FILE, read_mode);
            while not endfile(hex_file) and idx < G_SIZE_BYTES loop
                readline(hex_file, line_buf);
                if line_buf'length > 0 and line_buf(line_buf'left) /= '#' then
                    hread(line_buf, byte_val, good);
                    if good then
                        m(idx) := byte_val;
                        idx := idx + 1;
                    end if;
                end if;
            end loop;
            file_close(hex_file);
        end if;
        return m;
    end function;


    -- Internal state
    type model_state_t is (
        ST_IDLE,
        ST_CMD,
        ST_ADDR,
        ST_DUMMY,
        ST_DATA_READ,
        ST_DATA_ID,
        ST_DATA_STATUS,
        ST_DATA_WRITE,
        ST_DATA_WRITE_STATUS,
        ST_ERASE_PENDING
    );
    signal state      : model_state_t := ST_IDLE;
    signal cmd_reg    : std_logic_vector(7 downto 0) := (others => '0');
    signal bit_cnt    : natural := 0;
    signal addr_reg   : std_logic_vector(31 downto 0) := (others => '0');
    signal addr_bits  : natural := 0;
    signal dummy_rem  : natural := 0;
    signal data_out   : std_logic_vector(7 downto 0) := (others => '1');
    signal out_bit    : natural := 0;
    signal quad_mode  : boolean := false;
    signal id_idx     : natural := 0;
    signal drive_io   : std_logic_vector(3 downto 0) := "ZZZZ";

    -- Status register bits
    signal sr_wel     : std_logic := '0';  -- Write Enable Latch (bit 1)
    signal sr_wip     : std_logic := '0';  -- Write In Progress (bit 0)
    signal sr_bp      : std_logic_vector(2 downto 0) := "000";  -- Block Protect (bits 4:2)
    signal sr_srwd    : std_logic := '0';  -- Status Register Write Disable (bit 7)

    -- Page program buffer
    signal pg_byte_in : std_logic_vector(7 downto 0) := (others => '0');
    signal pg_bit_cnt : natural := 0;

    -- WIP delay counter (simulate erase/program time)
    signal wip_countdown : natural := 0;

begin

    spi_io_i <= drive_io;

    process
        -- Flash contents.  A process variable, not a signal: GHDL keeps
        -- per-bit driver state for signals, which made a 5 MB model cost
        -- ~14 GB of RAM.  Only this process accesses the array.
        variable mem : mem_t := init_mem;
        variable cur_addr : natural;
        variable byte_out : std_logic_vector(7 downto 0);
        variable full_cmd : std_logic_vector(7 downto 0);
        variable erase_base : natural;
    begin
        wait until spi_cs_n'event or spi_sclk'event;

        -- WIP timer (simulates erase/program delay): decrement on any SCLK edge.
        -- Later assignments in CS# deassert handler override if both fire.
        if spi_sclk'event then
            if wip_countdown > 0 then
                wip_countdown <= wip_countdown - 1;
                if wip_countdown = 1 then
                    sr_wip <= '0';
                end if;
            end if;
        end if;

        -- CS# deassert: finalize pending operations and reset state
        if spi_cs_n = '1' then
            -- Complete pending erase on CS# deassert
            if state = ST_ERASE_PENDING and sr_wel = '1' then
                erase_base := safe_to_nat(unsigned(addr_reg)) mod G_SIZE_BYTES;
                erase_base := (erase_base / 4096) * 4096;  -- Align to 4KB
                for i in 0 to 4095 loop
                    if erase_base + i < G_SIZE_BYTES then
                        mem(erase_base + i) := x"FF";
                    end if;
                end loop;
                sr_wel <= '0';
                sr_wip <= '1';
                wip_countdown <= 4;  -- Short sim delay
            end if;

            -- Complete page program on CS# deassert
            if state = ST_DATA_WRITE and sr_wel = '1' then
                sr_wel <= '0';
                sr_wip <= '1';
                wip_countdown <= 4;
            end if;

            state <= ST_IDLE;
            bit_cnt <= 0;
            out_bit <= 0;
            drive_io <= "ZZZZ";
            quad_mode <= false;
            id_idx <= 0;
            pg_bit_cnt <= 0;

        -- Rising edge: sample input
        elsif spi_sclk = '1' and spi_sclk'event and spi_cs_n = '0' then
            case state is
                when ST_IDLE =>
                    cmd_reg <= "0000000" & spi_io_o(0);
                    bit_cnt <= 1;
                    state <= ST_CMD;

                when ST_CMD =>
                    cmd_reg <= cmd_reg(6 downto 0) & spi_io_o(0);
                    bit_cnt <= bit_cnt + 1;
                    if bit_cnt = 7 then
                        full_cmd := cmd_reg(6 downto 0) & spi_io_o(0);
                        case full_cmd is
                            when SPI_CMD_READ =>
                                addr_reg <= (others => '0');
                                addr_bits <= G_ADDR_BYTES * 8;
                                bit_cnt <= 0;
                                dummy_rem <= 0;
                                quad_mode <= false;
                                state <= ST_ADDR;

                            when SPI_CMD_FAST_READ =>
                                addr_reg <= (others => '0');
                                addr_bits <= G_ADDR_BYTES * 8;
                                bit_cnt <= 0;
                                dummy_rem <= 8;
                                quad_mode <= false;
                                state <= ST_ADDR;

                            when SPI_CMD_FAST_READ_QUAD =>
                                addr_reg <= (others => '0');
                                addr_bits <= G_ADDR_BYTES * 8;
                                bit_cnt <= 0;
                                dummy_rem <= 8;
                                quad_mode <= true;
                                state <= ST_ADDR;

                            when SPI_CMD_FAST_READ_QUAD_4B =>
                                addr_reg <= (others => '0');
                                addr_bits <= 32;
                                bit_cnt <= 0;
                                dummy_rem <= 8;
                                quad_mode <= true;
                                state <= ST_ADDR;

                            when SPI_CMD_READ_ID =>
                                id_idx <= 0;
                                bit_cnt <= 0;
                                out_bit <= 0;
                                state <= ST_DATA_ID;

                            when SPI_CMD_WRITE_ENABLE =>
                                sr_wel <= '1';
                                state <= ST_IDLE;

                            when SPI_CMD_WRITE_DISABLE =>
                                sr_wel <= '0';
                                state <= ST_IDLE;

                            when SPI_CMD_READ_STATUS =>
                                out_bit <= 0;
                                state <= ST_DATA_STATUS;

                            when SPI_CMD_WRITE_STATUS =>
                                pg_bit_cnt <= 0;
                                pg_byte_in <= (others => '0');
                                state <= ST_DATA_WRITE_STATUS;

                            when SPI_CMD_PAGE_PROGRAM =>
                                addr_reg <= (others => '0');
                                addr_bits <= G_ADDR_BYTES * 8;
                                bit_cnt <= 0;
                                cmd_reg <= full_cmd;
                                state <= ST_ADDR;

                            when SPI_CMD_SECTOR_ERASE =>
                                addr_reg <= (others => '0');
                                addr_bits <= G_ADDR_BYTES * 8;
                                bit_cnt <= 0;
                                cmd_reg <= full_cmd;
                                state <= ST_ADDR;

                            when others =>
                                state <= ST_IDLE;
                        end case;
                    end if;

                when ST_ADDR =>
                    addr_reg <= addr_reg(30 downto 0) & spi_io_o(0);
                    bit_cnt <= bit_cnt + 1;
                    if bit_cnt = addr_bits - 1 then
                        full_cmd := cmd_reg;
                        if full_cmd = SPI_CMD_PAGE_PROGRAM then
                            -- After address, shift to write data phase
                            pg_bit_cnt <= 0;
                            pg_byte_in <= (others => '0');
                            state <= ST_DATA_WRITE;
                        elsif full_cmd = SPI_CMD_SECTOR_ERASE then
                            -- Erase completes on CS# deassert
                            state <= ST_ERASE_PENDING;
                        elsif dummy_rem > 0 then
                            bit_cnt <= 0;
                            state <= ST_DUMMY;
                        else
                            cur_addr := safe_to_nat(unsigned(
                                addr_reg(30 downto 0) & spi_io_o(0)
                            )) mod G_SIZE_BYTES;
                            data_out <= mem(cur_addr);
                            bit_cnt <= 0;
                            out_bit <= 0;
                            state <= ST_DATA_READ;
                        end if;
                    end if;

                when ST_DUMMY =>
                    bit_cnt <= bit_cnt + 1;
                    if bit_cnt = dummy_rem - 1 then
                        cur_addr := safe_to_nat(unsigned(addr_reg)) mod G_SIZE_BYTES;
                        data_out <= mem(cur_addr);
                        bit_cnt <= 0;
                        out_bit <= 0;
                        state <= ST_DATA_READ;
                    end if;

                when ST_DATA_READ =>
                    if quad_mode then
                        out_bit <= out_bit + 4;
                        if out_bit + 4 >= 8 then
                            out_bit <= 0;
                            cur_addr := (safe_to_nat(unsigned(addr_reg)) + bit_cnt + 1) mod G_SIZE_BYTES;
                            data_out <= mem(cur_addr);
                            bit_cnt <= bit_cnt + 1;
                        end if;
                    else
                        out_bit <= out_bit + 1;
                        if out_bit + 1 >= 8 then
                            out_bit <= 0;
                            cur_addr := (safe_to_nat(unsigned(addr_reg)) + bit_cnt + 1) mod G_SIZE_BYTES;
                            data_out <= mem(cur_addr);
                            bit_cnt <= bit_cnt + 1;
                        end if;
                    end if;

                when ST_DATA_ID =>
                    out_bit <= out_bit + 1;
                    if out_bit + 1 >= 8 then
                        out_bit <= 0;
                        id_idx <= id_idx + 1;
                    end if;

                when ST_DATA_STATUS =>
                    out_bit <= out_bit + 1;
                    if out_bit + 1 >= 8 then
                        out_bit <= 0;
                    end if;

                when ST_DATA_WRITE =>
                    -- Receive data bits on MOSI, MSB first
                    pg_byte_in <= pg_byte_in(6 downto 0) & spi_io_o(0);
                    pg_bit_cnt <= pg_bit_cnt + 1;
                    if pg_bit_cnt mod 8 = 7 then
                        -- Complete byte received: program (AND with existing data)
                        if sr_wel = '1' then
                            cur_addr := safe_to_nat(unsigned(addr_reg)) mod G_SIZE_BYTES;
                            -- Page program can only clear bits (0→0), not set (0→1)
                            mem(cur_addr) := mem(cur_addr) and
                                (pg_byte_in(6 downto 0) & spi_io_o(0));
                            -- Increment within page (wraps at 256-byte boundary)
                            addr_reg(7 downto 0) <= std_logic_vector(
                                unsigned(addr_reg(7 downto 0)) + 1);
                        end if;
                    end if;

                when ST_DATA_WRITE_STATUS =>
                    pg_byte_in <= pg_byte_in(6 downto 0) & spi_io_o(0);
                    pg_bit_cnt <= pg_bit_cnt + 1;
                    if pg_bit_cnt = 7 then
                        -- Write status register (only if WEL set)
                        if sr_wel = '1' then
                            full_cmd := pg_byte_in(6 downto 0) & spi_io_o(0);
                            sr_srwd <= full_cmd(7);
                            sr_bp <= full_cmd(4 downto 2);
                            sr_wel <= '0';
                        end if;
                        state <= ST_IDLE;
                    end if;

                when ST_ERASE_PENDING =>
                    null;  -- Wait for CS# deassert

            end case;

        -- Falling edge: drive output data
        elsif spi_sclk = '0' and spi_sclk'event and spi_cs_n = '0' then
            case state is
                when ST_DATA_READ =>
                    if quad_mode then
                        if out_bit < 4 then
                            drive_io <= data_out(7 downto 4);
                        else
                            drive_io <= data_out(3 downto 0);
                        end if;
                    else
                        drive_io(0) <= 'Z';
                        drive_io(1) <= data_out(7 - out_bit);
                        drive_io(2) <= 'Z';
                        drive_io(3) <= 'Z';
                    end if;

                when ST_DATA_ID =>
                    case id_idx is
                        when 0 => byte_out := SIM_JEDEC_MFR;
                        when 1 => byte_out := SIM_JEDEC_TYPE;
                        when 2 => byte_out := SIM_JEDEC_CAP;
                        when others => byte_out := x"00";
                    end case;
                    drive_io(0) <= 'Z';
                    drive_io(1) <= byte_out(7 - out_bit);
                    drive_io(2) <= 'Z';
                    drive_io(3) <= 'Z';

                when ST_DATA_STATUS =>
                    -- Status register: bit7=SRWD, bits4:2=BP, bit1=WEL, bit0=WIP
                    byte_out := sr_srwd & "00" & sr_bp & sr_wel & sr_wip;
                    drive_io(0) <= 'Z';
                    drive_io(1) <= byte_out(7 - out_bit);
                    drive_io(2) <= 'Z';
                    drive_io(3) <= 'Z';

                when others =>
                    drive_io <= "ZZZZ";
            end case;

        end if;
    end process;

end architecture sim;

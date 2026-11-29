-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-P-2.0
--
-- onfi_phy.vhd
-- Standard: VHDL-2008
-- ONFI NAND Flash PHY - Async mode interface
-- Reference: Open NAND Flash Interface Specification 3.0

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.onfi_pkg.all;

entity onfi_phy is
    generic (
        -- Timing mode (0-5, determines signal timing)
        G_MODE              : natural := 4;

        -- Geometry (for address calculations)
        G_PAGE_SIZE         : natural := 4096;
        G_PAGES_PER_BLOCK   : natural := 64
    );
    port (
        clk                 : in  std_logic;
        rst                 : in  std_logic;

        -----------------------------------------------------------------------
        -- Command Interface
        -----------------------------------------------------------------------
        cmd_valid           : in  std_logic;
        cmd_opcode          : in  std_logic_vector(7 downto 0);
        cmd_row_addr        : in  std_logic_vector(23 downto 0);
        cmd_col_addr        : in  std_logic_vector(15 downto 0);
        cmd_is_read         : in  std_logic;
        cmd_ready           : out std_logic;

        -----------------------------------------------------------------------
        -- Data Interface (128-bit streaming)
        -----------------------------------------------------------------------
        data_wr_valid       : in  std_logic;
        data_wr             : in  std_logic_vector(127 downto 0);
        data_wr_ready       : out std_logic;

        data_rd_valid       : out std_logic;
        data_rd             : out std_logic_vector(127 downto 0);
        data_rd_ready       : in  std_logic;

        -- Number of bytes to transfer (set with command)
        xfer_len            : in  std_logic_vector(12 downto 0);

        -----------------------------------------------------------------------
        -- Completion Interface
        -----------------------------------------------------------------------
        cpl_valid           : out std_logic;
        cpl_status          : out onfi_status_t;

        -----------------------------------------------------------------------
        -- NAND Flash Signals
        -----------------------------------------------------------------------
        nand_ce_n           : out std_logic;
        nand_we_n           : out std_logic;
        nand_re_n           : out std_logic;
        nand_ale            : out std_logic;
        nand_cle            : out std_logic;
        nand_wp_n           : out std_logic;
        nand_rb_n           : in  std_logic;
        nand_dq_i           : in  std_logic_vector(7 downto 0);
        nand_dq_o           : out std_logic_vector(7 downto 0);
        nand_dq_t           : out std_logic   -- Tristate enable
    );
end entity onfi_phy;

architecture rtl of onfi_phy is

    -- Get timing for configured mode
    constant TIMING : onfi_timing_t := get_onfi_timing(G_MODE);

    -- State machine
    type state_t is (
        ST_IDLE,
        ST_CMD1,            -- Send first command byte
        ST_ADDR_COL,        -- Send column address
        ST_ADDR_ROW,        -- Send row address
        ST_CMD2,            -- Send second command byte (if needed)
        ST_WAIT_RB,         -- Wait for R/B# to go high
        ST_DATA_READ,       -- Read data from NAND
        ST_DATA_WRITE,      -- Write data to NAND
        ST_STATUS,          -- Read status register
        ST_COMPLETE
    );
    signal state            : state_t := ST_IDLE;

    -- Timing counter
    signal timing_cnt       : natural range 0 to 2097151 := 0;

    -- Address cycle counter
    signal addr_cycle       : natural range 0 to 7 := 0;

    -- Data transfer state
    signal byte_cnt         : unsigned(12 downto 0) := (others => '0');
    signal xfer_total       : unsigned(12 downto 0) := (others => '0');
    signal data_shift       : std_logic_vector(127 downto 0) := (others => '0');
    signal shift_cnt        : natural range 0 to NAND_WORD_BYTES - 1 := 0;

    -- R/B# wait state: must see low before accepting high
    signal rb_seen_low      : std_logic := '0';

    -- Latched command
    signal lat_opcode       : std_logic_vector(7 downto 0);
    signal lat_row          : std_logic_vector(23 downto 0);
    signal lat_col          : std_logic_vector(15 downto 0);
    signal lat_is_read      : std_logic;

    -- Status
    signal status_reg       : std_logic_vector(7 downto 0) := NAND_STATUS_INIT;  -- Ready, not protected

    ---------------------------------------------------------------------------
    -- 2FF Metastability Filters for Async Inputs
    ---------------------------------------------------------------------------
    signal nand_rb_n_ff1    : std_logic := '0';
    signal nand_rb_n_ff2    : std_logic := '0';
    signal nand_rb_n_sync   : std_logic := '0';
    signal nand_dq_i_sync   : std_logic_vector(7 downto 0) := (others => '0');
    signal dq_capture_en    : std_logic := '0';

begin

    ---------------------------------------------------------------------------
    -- 2FF Synchronizers for Async Inputs (metastability protection)
    ---------------------------------------------------------------------------
    p_sync_rb : process(clk)
    begin
        if rising_edge(clk) then
            nand_rb_n_ff1  <= nand_rb_n;
            nand_rb_n_ff2  <= nand_rb_n_ff1;
            nand_rb_n_sync <= nand_rb_n_ff2;
        end if;
    end process p_sync_rb;

    p_capture_dq : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                nand_dq_i_sync <= (others => '0');
            elsif dq_capture_en = '1' then
                nand_dq_i_sync <= nand_dq_i;
            end if;
        end if;
    end process p_capture_dq;

    ---------------------------------------------------------------------------
    -- Main State Machine
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state <= ST_IDLE;
                cmd_ready <= '0';
                cpl_valid <= '0';
                cpl_status <= ONFI_STATUS_INIT;
                data_wr_ready <= '0';
                data_rd_valid <= '0';
                data_rd <= (others => '0');
                nand_ce_n <= '1';
                nand_we_n <= '1';
                nand_re_n <= '1';
                nand_ale <= '0';
                nand_cle <= '0';
                nand_wp_n <= '1';
                nand_dq_o <= (others => '0');
                nand_dq_t <= '1';
                timing_cnt <= 0;
                addr_cycle <= 0;
                byte_cnt <= (others => '0');
                dq_capture_en <= '0';
                rb_seen_low <= '0';
            else
                -- Defaults
                cpl_valid <= '0';
                data_rd_valid <= '0';
                dq_capture_en <= '0';

                case state is
                    when ST_IDLE =>
                        cmd_ready <= '1';
                        nand_ce_n <= '1';
                        nand_we_n <= '1';
                        nand_re_n <= '1';
                        nand_ale <= '0';
                        nand_cle <= '0';
                        nand_dq_t <= '1';

                        if cmd_valid = '1' then
                            cmd_ready <= '0';
                            lat_opcode <= cmd_opcode;
                            lat_row <= cmd_row_addr;
                            lat_col <= cmd_col_addr;
                            lat_is_read <= cmd_is_read;
                            xfer_total <= unsigned(xfer_len);
                            byte_cnt <= (others => '0');
                            shift_cnt <= 0;

                            -- Chip enable
                            nand_ce_n <= '0';
                            state <= ST_CMD1;
                            timing_cnt <= 0;
                        end if;

                    when ST_CMD1 =>
                        -- Send command byte on CLE
                        nand_cle <= '1';
                        nand_dq_o <= lat_opcode;
                        nand_dq_t <= '0';

                        if timing_cnt = 0 then
                            nand_we_n <= '0';
                            timing_cnt <= 1;
                        elsif timing_cnt < TIMING.tWP then
                            timing_cnt <= timing_cnt + 1;
                        else
                            nand_we_n <= '1';
                            timing_cnt <= 0;

                            -- Determine next state based on command
                            if lat_opcode = NAND_CMD_RESET then
                                nand_cle <= '0';
                                rb_seen_low <= '0';
                                state <= ST_WAIT_RB;
                            elsif lat_opcode = NAND_CMD_READ_STATUS then
                                nand_cle <= '0';
                                state <= ST_STATUS;
                            elsif lat_opcode = NAND_CMD_READ1 or
                                  lat_opcode = NAND_CMD_PROGRAM1 then
                                nand_cle <= '0';
                                addr_cycle <= 0;
                                state <= ST_ADDR_COL;
                            elsif lat_opcode = NAND_CMD_ERASE1 then
                                nand_cle <= '0';
                                addr_cycle <= 0;
                                state <= ST_ADDR_ROW;
                            else
                                -- Unknown command - report error (fail='1')
                                nand_cle <= '0';
                                nand_ce_n <= '1';
                                cpl_status.ready <= '1';
                                cpl_status.fail <= '1';  -- Fix: signal failure for invalid opcode
                                cpl_status.write_prot <= '0';  -- Fix: initialize all fields
                                state <= ST_COMPLETE;
                            end if;
                        end if;

                    when ST_ADDR_COL =>
                        -- Send column address bytes
                        nand_ale <= '1';
                        nand_dq_t <= '0';

                        case addr_cycle is
                            when 0 => nand_dq_o <= lat_col(7 downto 0);
                            when 1 => nand_dq_o <= lat_col(15 downto 8);
                            when others => nand_dq_o <= (others => '0');
                        end case;

                        if timing_cnt = 0 then
                            nand_we_n <= '0';
                            timing_cnt <= 1;
                        elsif timing_cnt < TIMING.tWP then
                            timing_cnt <= timing_cnt + 1;
                        else
                            nand_we_n <= '1';
                            timing_cnt <= 0;

                            if addr_cycle < NAND_COL_CYCLES - 1 then
                                addr_cycle <= addr_cycle + 1;
                            else
                                nand_ale <= '0';
                                addr_cycle <= 0;
                                state <= ST_ADDR_ROW;
                            end if;
                        end if;

                    when ST_ADDR_ROW =>
                        -- Send row address bytes
                        nand_ale <= '1';
                        nand_dq_t <= '0';

                        case addr_cycle is
                            when 0 => nand_dq_o <= lat_row(7 downto 0);
                            when 1 => nand_dq_o <= lat_row(15 downto 8);
                            when 2 => nand_dq_o <= lat_row(23 downto 16);
                            when others => nand_dq_o <= (others => '0');
                        end case;

                        if timing_cnt = 0 then
                            nand_we_n <= '0';
                            timing_cnt <= 1;
                        elsif timing_cnt < TIMING.tWP then
                            timing_cnt <= timing_cnt + 1;
                        else
                            nand_we_n <= '1';
                            timing_cnt <= 0;

                            if addr_cycle < NAND_ROW_CYCLES - 1 then
                                addr_cycle <= addr_cycle + 1;
                            else
                                nand_ale <= '0';
                                addr_cycle <= 0;
                                state <= ST_CMD2;
                            end if;
                        end if;

                    when ST_CMD2 =>
                        -- Send second command byte
                        nand_cle <= '1';
                        nand_dq_t <= '0';
                        data_wr_ready <= '0';

                        -- Determine second command based on first
                        if lat_opcode = NAND_CMD_READ1 then
                            nand_dq_o <= NAND_CMD_READ2;
                        elsif lat_opcode = NAND_CMD_PROGRAM1 then
                            -- For program, data comes before CMD2
                            nand_cle <= '0';
                            state <= ST_DATA_WRITE;
                        elsif lat_opcode = NAND_CMD_PROGRAM2 then
                            -- Returning from data write, send PROGRAM2 confirm
                            nand_dq_o <= NAND_CMD_PROGRAM2;
                        elsif lat_opcode = NAND_CMD_ERASE1 then
                            nand_dq_o <= NAND_CMD_ERASE2;
                        else
                            nand_dq_o <= (others => '0');
                        end if;

                        if lat_opcode /= NAND_CMD_PROGRAM1 then
                            if timing_cnt = 0 then
                                nand_we_n <= '0';
                                timing_cnt <= 1;
                            elsif timing_cnt < TIMING.tWP then
                                timing_cnt <= timing_cnt + 1;
                            else
                                nand_we_n <= '1';
                                nand_cle <= '0';
                                timing_cnt <= 0;
                                rb_seen_low <= '0';
                                state <= ST_WAIT_RB;
                            end if;
                        end if;

                    when ST_WAIT_RB =>
                        -- Wait for R/B# to go low, then high (device ready)
                        -- Two-phase timeout prevents FSM hang
                        nand_dq_t <= '1';
                        timing_cnt <= timing_cnt + 1;

                        if rb_seen_low = '0' then
                            if nand_rb_n_sync = '0' then
                                rb_seen_low <= '1';
                                timing_cnt <= 0;  -- Reset for phase 2
                            elsif timing_cnt >= NAND_RB_TIMEOUT then
                                -- R/B# never went low: fast device or missed pulse
                                if nand_rb_n_sync = '1' then
                                    -- Device already ready, proceed
                                    if lat_is_read = '1' then
                                        state <= ST_DATA_READ;
                                    else
                                        cpl_status.ready <= '1';
                                        cpl_status.fail <= '0';
                                        cpl_status.write_prot <= '0';
                                        state <= ST_COMPLETE;
                                    end if;
                                else
                                    -- R/B# is low now, just missed the edge
                                    rb_seen_low <= '1';
                                    timing_cnt <= 0;
                                end if;
                            end if;
                        elsif nand_rb_n_sync = '1' then
                            -- Normal completion: device ready
                            if lat_is_read = '1' then
                                state <= ST_DATA_READ;
                            else
                                cpl_status.ready <= '1';
                                cpl_status.fail <= '0';
                                cpl_status.write_prot <= '0';
                                state <= ST_COMPLETE;
                            end if;
                        elsif timing_cnt >= 2 * TIMING.tBERS then
                            -- Device stuck busy: timeout error
                            cpl_status.ready <= '1';
                            cpl_status.fail <= '1';
                            cpl_status.write_prot <= '0';
                            state <= ST_COMPLETE;
                        end if;

                    when ST_DATA_READ =>
                        -- Read data bytes from NAND
                        -- Qualified atomic capture of DQ bus (avoids per-bit CDC skew)
                        nand_dq_t <= '1';  -- Input mode
                        dq_capture_en <= '1';

                        if timing_cnt = 0 then
                            nand_re_n <= '0';
                            timing_cnt <= 1;
                        elsif timing_cnt < TIMING.tRP then
                            timing_cnt <= timing_cnt + 1;
                        elsif timing_cnt = TIMING.tRP then
                            -- Sample data (use synchronized input)
                            data_shift <= data_shift(119 downto 0) & nand_dq_i_sync;
                            shift_cnt <= shift_cnt + 1;
                            timing_cnt <= timing_cnt + 1;
                        elsif timing_cnt < TIMING.tRC then
                            timing_cnt <= timing_cnt + 1;
                        else
                            nand_re_n <= '1';
                            timing_cnt <= 0;
                            byte_cnt <= byte_cnt + 1;

                            -- Every 16 bytes, output a 128-bit word
                            if shift_cnt = NAND_WORD_BYTES - 1 then
                                data_rd <= data_shift(119 downto 0) & nand_dq_i_sync;
                                data_rd_valid <= '1';
                                shift_cnt <= 0;
                            end if;

                            -- Flush partial word on completion
                            if byte_cnt >= xfer_total - 1 then
                                -- Output any remaining partial data
                                if shift_cnt > 0 then
                                    data_rd <= data_shift;  -- Partial word (zero-padded)
                                    data_rd_valid <= '1';
                                end if;
                                cpl_status.ready <= '1';
                                cpl_status.fail <= '0';
                                cpl_status.write_prot <= '0';  -- Fix: initialize all fields
                                state <= ST_COMPLETE;
                            end if;
                        end if;

                    when ST_DATA_WRITE =>
                        -- Write data bytes to NAND
                        nand_dq_t <= '0';  -- Output mode
                        data_wr_ready <= '0';  -- Clear each cycle; set for 1 cycle at shift_cnt=15

                        if data_wr_valid = '1' or shift_cnt > 0 then
                            if shift_cnt = 0 and data_wr_valid = '1' then
                                data_shift <= data_wr;
                            end if;

                            nand_dq_o <= data_shift(127 downto 120);

                            if timing_cnt = 0 then
                                nand_we_n <= '0';
                                timing_cnt <= 1;
                            elsif timing_cnt < TIMING.tWP then
                                timing_cnt <= timing_cnt + 1;
                            else
                                nand_we_n <= '1';
                                data_shift <= data_shift(119 downto 0) & x"00";
                                shift_cnt <= (shift_cnt + 1) mod NAND_WORD_BYTES;
                                timing_cnt <= 0;
                                byte_cnt <= byte_cnt + 1;

                                if shift_cnt = NAND_WORD_BYTES - 1 then
                                    data_wr_ready <= '1';
                                else
                                    data_wr_ready <= '0';
                                end if;

                                if byte_cnt >= xfer_total - 1 then
                                    -- Send PROGRAM2 command
                                    -- Keep data_wr_ready from shift_cnt=15 so
                                    -- the last word handshake completes
                                    nand_cle <= '1';
                                    nand_dq_o <= NAND_CMD_PROGRAM2;
                                    lat_opcode <= NAND_CMD_PROGRAM2;
                                    state <= ST_CMD2;
                                end if;
                            end if;
                        end if;

                    when ST_STATUS =>
                        -- Read status byte (qualified atomic capture)
                        nand_dq_t <= '1';
                        dq_capture_en <= '1';

                        if timing_cnt < TIMING.tWHR then
                            timing_cnt <= timing_cnt + 1;
                        elsif timing_cnt = TIMING.tWHR then
                            nand_re_n <= '0';
                            timing_cnt <= timing_cnt + 1;
                        elsif timing_cnt < TIMING.tWHR + TIMING.tRP then
                            timing_cnt <= timing_cnt + 1;
                        else
                            status_reg <= nand_dq_i_sync;
                            nand_re_n <= '1';
                            cpl_status.ready <= nand_dq_i_sync(NAND_STATUS_RDY);
                            cpl_status.fail <= nand_dq_i_sync(NAND_STATUS_FAIL);
                            cpl_status.write_prot <= not nand_dq_i_sync(NAND_STATUS_WP);
                            state <= ST_COMPLETE;
                        end if;

                    when ST_COMPLETE =>
                        nand_ce_n <= '1';
                        nand_dq_t <= '1';
                        cpl_valid <= '1';
                        state <= ST_IDLE;

                    when others =>
                        state <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;

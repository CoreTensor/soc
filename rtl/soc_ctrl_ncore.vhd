-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor SoC Control Module (N-Core Version)
-- VHDL-2008
--
-- Memory-mapped control registers at 0xA000_0000:
--   0x00: SOC_ID      (RO)  - SoC identifier
--   0x04: SOC_VERSION (RO)  - Version register (major.minor.patch)
--   0x08: CORE_CTRL   (RW)  - Bits [N-1:0]: Core reset (1=held, 0=running)
--   0x0C: CORE_STATUS (RO)  - Bits [N-1:0]: Core halted status
--   0x10: DOORBELL    (RW)  - Inter-core doorbell (write to trigger)
--   0x18: UART_TX     (WO)  - UART transmit data (8-bit)
--   0x1C: UART_STATUS (RO)  - Bit 0: TX busy
--   0x20: SCRATCH0-3  (RW)  - General-purpose scratch registers
--   0x30: GPIO_OUT    (RW)  - GPIO output (bits 7:0 active)
--   0x40: SPI_OUT     (WO)  - SPI bit-bang output (bit0=MOSI, bit1=SCLK, bit2=CS_N)
--   0x44: SPI_IN      (RO)  - SPI bit-bang input (bit0=MISO)
--
-- AXI4 slave interface (128-bit data, 40-bit address).
-- Handles single-beat transactions only.
--
-- Core 0 (BSP) is always released on system reset.
-- Cores 1..N-1 start held in reset until released via CORE_CTRL.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4_pkg.all;
use work.soc_infra_pkg.all;
use work.safe_numeric_pkg.all;

entity soc_ctrl_ncore is
    generic (
        G_NUM_CORES    : natural range 1 to MAX_CORES := 2;
        G_SOC_ID       : std_logic_vector(31 downto 0) := SOC_ID_I686;
        G_SOC_VERSION  : std_logic_vector(31 downto 0) := x"00020000";  -- 2.0.0
        G_CLK_FREQ_HZ  : natural := 50_000_000;
        G_ENABLE_SPI   : boolean := false
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- AXI4 slave interface
        axi_in  : in  axi4_m2s_t;
        axi_out : out axi4_s2m_t;

        -- Per-core reset outputs (active low)
        core_rst_n : out std_logic_vector(G_NUM_CORES-1 downto 0);

        -- Per-core halted status inputs
        core_halted : in std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');

        -- Inter-core doorbell outputs (directly readable, pulse on write)
        doorbell_out : out std_logic_vector(G_NUM_CORES-1 downto 0);

        -- UART TX output
        uart_tx : out std_logic;

        -- GPIO output
        gpio_out : out std_logic_vector(7 downto 0);

        -- SPI bit-bang outputs (active when G_ENABLE_SPI=true)
        spi_mosi : out std_logic;
        spi_sclk : out std_logic;
        spi_cs_n : out std_logic;
        spi_miso : in  std_logic := '1'
    );
end entity soc_ctrl_ncore;

architecture rtl of soc_ctrl_ncore is

    -- Register addresses (offset from base)
    constant REG_SOC_ID       : natural := 16#00#;
    constant REG_SOC_VERSION  : natural := 16#04#;
    constant REG_CORE_CTRL    : natural := 16#08#;
    constant REG_CORE_STATUS  : natural := 16#0C#;
    constant REG_DOORBELL     : natural := 16#10#;
    constant REG_UART_TX      : natural := 16#18#;
    constant REG_UART_STATUS  : natural := 16#1C#;
    constant REG_SCRATCH0     : natural := 16#20#;
    constant REG_SCRATCH1     : natural := 16#24#;
    constant REG_SCRATCH2     : natural := 16#28#;
    constant REG_SCRATCH3     : natural := 16#2C#;
    constant REG_GPIO_OUT     : natural := 16#30#;
    constant REG_SPI_OUT      : natural := 16#40#;
    constant REG_SPI_IN       : natural := 16#44#;

    -- Control registers
    -- CORE_CTRL: bits [N-1:0] = 1 means core held in reset
    -- On system reset: Core 0 (BSP) released, others held
    function init_core_ctrl return std_logic_vector is
        variable result : std_logic_vector(31 downto 0) := (others => '0');
    begin
        -- Hold all cores except Core 0 in reset
        for i in 1 to G_NUM_CORES-1 loop
            result(i) := '1';
        end loop;
        return result;
    end function;

    signal core_ctrl_reg    : std_logic_vector(31 downto 0) := init_core_ctrl;
    signal doorbell_reg     : std_logic_vector(31 downto 0) := (others => '0');
    signal scratch          : std_logic_vector(127 downto 0) := (others => '0');
    signal gpio_reg         : std_logic_vector(31 downto 0) := (others => '0');
    signal spi_out_reg      : std_logic_vector(31 downto 0) := x"00000004"; -- CS_N=1 default

    -- UART TX state
    type uart_state_t is (UART_ST_IDLE, UART_ST_START, UART_ST_DATA, UART_ST_STOP);
    signal uart_state     : uart_state_t := UART_ST_IDLE;
    signal uart_tx_data   : std_logic_vector(7 downto 0) := (others => '0');
    signal uart_bit_cnt   : unsigned(2 downto 0) := (others => '0');
    signal uart_clk_cnt   : unsigned(15 downto 0) := (others => '0');
    signal uart_busy      : std_logic := '0';
    constant UART_CLK_DIV : natural := G_CLK_FREQ_HZ / 115200;

    -- AXI state machine
    type axi_rd_state_t is (RD_IDLE, RD_DATA);
    type axi_wr_state_t is (WR_IDLE, WR_DATA, WR_RESP);
    signal rd_state : axi_rd_state_t := RD_IDLE;
    signal wr_state : axi_wr_state_t := WR_IDLE;

    -- Latched addresses and IDs (7 bits to address registers up to 0x44)
    signal rd_addr : std_logic_vector(6 downto 0) := (others => '0');
    signal rd_id   : std_logic_vector(3 downto 0) := (others => '0');
    signal wr_addr : std_logic_vector(6 downto 0) := (others => '0');
    signal wr_id   : std_logic_vector(3 downto 0) := (others => '0');

    -- Register read data (selected based on address)
    signal rd_data_word : std_logic_vector(31 downto 0);

begin

    ---------------------------------------------------------------------------
    -- Control Output Assignments
    ---------------------------------------------------------------------------
    gen_core_rst : for i in 0 to G_NUM_CORES-1 generate
        core_rst_n(i) <= not core_ctrl_reg(i);
    end generate;

    -- Doorbell outputs
    gen_doorbell : for i in 0 to G_NUM_CORES-1 generate
        doorbell_out(i) <= doorbell_reg(i);
    end generate;

    -- GPIO output
    gpio_out <= gpio_reg(7 downto 0);

    -- SPI bit-bang outputs
    gen_spi : if G_ENABLE_SPI generate
        spi_mosi <= spi_out_reg(0);
        spi_sclk <= spi_out_reg(1);
        spi_cs_n <= spi_out_reg(2);
    end generate;
    gen_no_spi : if not G_ENABLE_SPI generate
        spi_mosi <= '0';
        spi_sclk <= '0';
        spi_cs_n <= '1';
    end generate;

    ---------------------------------------------------------------------------
    -- Register Read Mux
    ---------------------------------------------------------------------------
    process(rd_addr, core_ctrl_reg, core_halted,
            doorbell_reg, uart_busy, scratch, gpio_reg, spi_miso)
        variable addr_offset : natural;
        variable status_word : std_logic_vector(31 downto 0);
    begin
        addr_offset := safe_to_nat(unsigned(rd_addr(6 downto 2))) * 4;

        -- Build status word
        status_word := (others => '0');
        for i in 0 to G_NUM_CORES-1 loop
            status_word(i) := core_halted(i);
        end loop;

        -- Default
        rd_data_word <= (others => '0');

        case addr_offset is
            when REG_SOC_ID       => rd_data_word <= G_SOC_ID;
            when REG_SOC_VERSION  => rd_data_word <= G_SOC_VERSION;
            when REG_CORE_CTRL    => rd_data_word <= core_ctrl_reg;
            when REG_CORE_STATUS  => rd_data_word <= status_word;
            when REG_DOORBELL     => rd_data_word <= doorbell_reg;
            when REG_UART_TX      => rd_data_word <= (others => '0');
            when REG_UART_STATUS  => rd_data_word <= (31 downto 1 => '0') & uart_busy;
            when REG_SCRATCH0     => rd_data_word <= scratch(31 downto 0);
            when REG_SCRATCH1     => rd_data_word <= scratch(63 downto 32);
            when REG_SCRATCH2     => rd_data_word <= scratch(95 downto 64);
            when REG_SCRATCH3     => rd_data_word <= scratch(127 downto 96);
            when REG_GPIO_OUT     => rd_data_word <= gpio_reg;
            when REG_SPI_OUT      => rd_data_word <= spi_out_reg;
            when REG_SPI_IN       => rd_data_word <= (31 downto 1 => '0') & spi_miso;
            when others           => null;
        end case;
    end process;

    ---------------------------------------------------------------------------
    -- AXI Read Channel FSM
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                rd_state <= RD_IDLE;
                axi_out.arready <= '0';
                axi_out.rvalid <= '0';
                axi_out.rdata <= (others => '0');
                axi_out.rresp <= AXI_RESP_OKAY;
                axi_out.rlast <= '1';
                axi_out.rid <= (others => '0');
            else
                case rd_state is
                    when RD_IDLE =>
                        axi_out.arready <= '1';
                        axi_out.rvalid <= '0';
                        if axi_in.arvalid = '1' and axi_out.arready = '1' then
                            rd_addr <= axi_in.araddr(6 downto 0);
                            rd_id <= axi_in.arid;
                            axi_out.arready <= '0';
                            rd_state <= RD_DATA;
                        end if;

                    when RD_DATA =>
                        -- Return 128-bit data with replicated 32-bit word
                        axi_out.rdata <= rd_data_word & rd_data_word &
                                         rd_data_word & rd_data_word;
                        axi_out.rid <= rd_id;
                        axi_out.rresp <= AXI_RESP_OKAY;
                        axi_out.rlast <= '1';
                        axi_out.rvalid <= '1';

                        if axi_out.rvalid = '1' and axi_in.rready = '1' then
                            axi_out.rvalid <= '0';
                            rd_state <= RD_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- AXI Write Channel FSM
    ---------------------------------------------------------------------------
    process(clk)
        variable addr_offset : natural;
        variable wdata32 : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                wr_state <= WR_IDLE;
                axi_out.awready <= '0';
                axi_out.wready <= '0';
                axi_out.bvalid <= '0';
                axi_out.bresp <= AXI_RESP_OKAY;
                axi_out.bid <= (others => '0');
                core_ctrl_reg <= init_core_ctrl;
                doorbell_reg <= (others => '0');
                scratch <= (others => '0');
                gpio_reg <= (others => '0');
                spi_out_reg <= x"00000004"; -- CS_N=1 default
            else
                -- Auto-clear doorbell bits each cycle
                doorbell_reg <= (others => '0');

                case wr_state is
                    when WR_IDLE =>
                        axi_out.awready <= '1';
                        axi_out.wready <= '0';
                        axi_out.bvalid <= '0';
                        if axi_in.awvalid = '1' and axi_out.awready = '1' then
                            wr_addr <= axi_in.awaddr(6 downto 0);
                            wr_id <= axi_in.awid;
                            axi_out.awready <= '0';
                            axi_out.wready <= '1';
                            wr_state <= WR_DATA;
                        end if;

                    when WR_DATA =>
                        if axi_in.wvalid = '1' and axi_out.wready = '1' then
                            axi_out.wready <= '0';

                            -- Extract 32-bit word based on address alignment
                            addr_offset := safe_to_nat(unsigned(wr_addr(6 downto 2))) * 4;
                            -- Use lowest 32 bits (i686 writes here after width conversion)
                            wdata32 := axi_in.wdata(31 downto 0);

                            case addr_offset is
                                when REG_CORE_CTRL =>
                                    -- Only allow setting bits for cores that exist
                                    for i in 0 to G_NUM_CORES-1 loop
                                        core_ctrl_reg(i) <= wdata32(i);
                                    end loop;
                                when REG_DOORBELL =>
                                    doorbell_reg <= wdata32;
                                when REG_UART_TX =>
                                    -- Queue UART transmission
                                    if uart_busy = '0' then
                                        uart_tx_data <= wdata32(7 downto 0);
                                        uart_busy <= '1';
                                    end if;
                                when REG_SCRATCH0 =>
                                    scratch(31 downto 0) <= wdata32;
                                when REG_SCRATCH1 =>
                                    scratch(63 downto 32) <= wdata32;
                                when REG_SCRATCH2 =>
                                    scratch(95 downto 64) <= wdata32;
                                when REG_SCRATCH3 =>
                                    scratch(127 downto 96) <= wdata32;
                                when REG_GPIO_OUT =>
                                    gpio_reg <= wdata32;
                                when REG_SPI_OUT =>
                                    spi_out_reg <= wdata32;
                                when others =>
                                    null;
                            end case;

                            wr_state <= WR_RESP;
                        end if;

                    when WR_RESP =>
                        axi_out.bid <= wr_id;
                        axi_out.bresp <= AXI_RESP_OKAY;
                        axi_out.bvalid <= '1';
                        if axi_out.bvalid = '1' and axi_in.bready = '1' then
                            axi_out.bvalid <= '0';
                            wr_state <= WR_IDLE;
                        end if;
                end case;

                -- UART state machine (runs independently)
                if uart_busy = '1' then
                    case uart_state is
                        when UART_ST_IDLE =>
                            uart_tx <= '1';
                            uart_clk_cnt <= (others => '0');
                            uart_state <= UART_ST_START;

                        when UART_ST_START =>
                            uart_tx <= '0';  -- Start bit
                            if uart_clk_cnt = UART_CLK_DIV - 1 then
                                uart_clk_cnt <= (others => '0');
                                uart_bit_cnt <= (others => '0');
                                uart_state <= UART_ST_DATA;
                            else
                                uart_clk_cnt <= uart_clk_cnt + 1;
                            end if;

                        when UART_ST_DATA =>
                            uart_tx <= uart_tx_data(safe_to_nat(uart_bit_cnt));
                            if uart_clk_cnt = UART_CLK_DIV - 1 then
                                uart_clk_cnt <= (others => '0');
                                if uart_bit_cnt = 7 then
                                    uart_state <= UART_ST_STOP;
                                else
                                    uart_bit_cnt <= uart_bit_cnt + 1;
                                end if;
                            else
                                uart_clk_cnt <= uart_clk_cnt + 1;
                            end if;

                        when UART_ST_STOP =>
                            uart_tx <= '1';  -- Stop bit
                            if uart_clk_cnt = UART_CLK_DIV - 1 then
                                uart_busy <= '0';
                                uart_state <= UART_ST_IDLE;
                            else
                                uart_clk_cnt <= uart_clk_cnt + 1;
                            end if;
                    end case;
                else
                    uart_tx <= '1';  -- Idle high
                    uart_state <= UART_ST_IDLE;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;

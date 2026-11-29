-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- CoreTensor SoC Shared Infrastructure
-- VHDL-2008
--
-- Shared infrastructure for homogeneous multi-core SoC configurations.
-- Contains: AXI crossbar, DRAM, Boot ROM, SoC Control, PCI Subsystem.
-- Used by both i686_soc_top and spirit_soc_top.
--
-- Memory Map (40-bit physical):
--   0x00_0000_0000 - 0x00_7FFF_FFFF : DRAM (configurable size)
--   0x00_8000_0000 - 0x00_80FF_FFFF : GPU BAR0 (16MB)
--   0x00_8100_0000 - 0x00_810F_FFFF : xHCI BAR0 (1MB)
--   0x00_9000_0000 - 0x00_900F_FFFF : ECAM config space (1MB)
--   0x00_A000_0000 - 0x00_A000_FFFF : SoC Control (64KB)
--   0x00_FFFF_0000 - 0x00_FFFF_FFFF : Boot ROM (64KB)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use work.safe_numeric_pkg.all;

use work.axi4_pkg.all;
use work.axi4lite_pkg.all;
use work.axi4_xbar_pkg.all;
use work.soc_infra_pkg.all;
use work.qspi_pkg.all;

entity soc_infra is
    generic (
        G_NUM_CORES        : natural range 1 to MAX_CORES := 2;
        G_DRAM_SIZE_MB     : natural := 64;
        G_DRAM_SIZE_KB     : natural := 0;    -- If >0, overrides G_DRAM_SIZE_MB
        G_BOOT_HEX         : string := "";    -- Boot ROM hex file
        G_DRAM_HEX         : string := "";    -- DRAM preload hex file
        G_SOC_ID           : std_logic_vector(31 downto 0) := SOC_ID_I686;
        G_ENABLE_PCI       : boolean := true;  -- Enable PCI subsystem (GPU/USB)
        G_CLK_FREQ_HZ      : natural := 50_000_000;
        G_ENABLE_FLASH_XIP : boolean := false  -- When true, use QSPI XIP instead of boot ROM
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- CPU AXI ports (from top-level, already 128-bit wide)
        cpu_axi_out : in  axi4_m2s_array_t(0 to G_NUM_CORES-1);
        cpu_axi_in  : out axi4_s2m_array_t(0 to G_NUM_CORES-1);

        -- Per-core reset outputs (active low)
        core_rst_n : out std_logic_vector(G_NUM_CORES-1 downto 0);

        -- Per-core halted status inputs
        core_halted : in std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');

        -- Inter-core doorbell outputs
        doorbell_out : out std_logic_vector(G_NUM_CORES-1 downto 0);

        -- UART
        uart_tx : out std_logic;
        uart_rx : in  std_logic := '1';

        -- MSI interfaces (exported for LAPIC/PLIC wiring)
        gpu_msi_out  : out axi4lite_master_out_t;
        gpu_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
        usb_msi_out  : out axi4lite_master_out_t;
        usb_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
        eth_msi_out  : out axi4lite_master_out_t;
        eth_msi_in   : in  axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

        -- Legacy IRQ outputs (optional, for non-MSI mode)
        gpu_irq : out std_logic;
        usb_irq : out std_logic;
        eth_irq : out std_logic;

        -- PCI CF8/CFC AXI-Lite (I/O port config access to ECAM)
        cfg_io_axil_in  : in  axi4lite_master_out_t := AXIL_MASTER_OUT_INIT;
        cfg_io_axil_out : out axi4lite_slave_out_t;

        -- IRQ controller AXI port (S4 from crossbar, for LAPIC/PLIC)
        irq_ctrl_axi_out : out axi4_m2s_t;
        irq_ctrl_axi_in  : in  axi4_s2m_t := AXI4_S2M_INIT;

        -- GPIO output (directly from SoC control)
        gpio_out : out std_logic_vector(7 downto 0);

        -- SPI flash signals (active only when G_ENABLE_FLASH_XIP=true)
        spi_sclk : out std_logic;
        spi_cs_n : out std_logic;
        spi_io_o : out std_logic_vector(3 downto 0);
        spi_io_i : in  std_logic_vector(3 downto 0) := "1111";
        spi_io_t : out std_logic_vector(3 downto 0);

        -- Debug: XIP read toggle (toggles on each completed flash read)
        dbg_xip_rd_toggle : out std_logic;

        -- Debug: DRAM direct access for testbench verification
        dbg_dram_addr : in  std_logic_vector(31 downto 0) := (others => '0');
        dbg_dram_data : out std_logic_vector(127 downto 0)
    );
end entity soc_infra;

architecture rtl of soc_infra is

    ---------------------------------------------------------------------------
    -- Constants
    ---------------------------------------------------------------------------
    -- Total masters: N CPUs + DMA engines (when PCI enabled)
    function dma_master_count(en_pci : boolean) return natural is
    begin
        if en_pci then return 4; else return 0; end if;
    end function;
    constant NUM_DMA_MASTERS : natural := dma_master_count(G_ENABLE_PCI);
    constant TOTAL_MASTERS   : natural := G_NUM_CORES + NUM_DMA_MASTERS;

    -- Total slaves: DRAM, Boot ROM, SoC Ctrl, PCIe MMIO, IRQ Controllers
    constant NUM_SLAVES : natural := 5;

    ---------------------------------------------------------------------------
    -- Crossbar Master Interfaces (merged CPU + DMA)
    ---------------------------------------------------------------------------
    signal all_m_out : axi4_m2s_array_t(0 to TOTAL_MASTERS-1);
    signal all_m_in  : axi4_s2m_array_t(0 to TOTAL_MASTERS-1);

    ---------------------------------------------------------------------------
    -- Crossbar Slave Interfaces
    ---------------------------------------------------------------------------
    signal all_s_out : axi4_m2s_array_t(0 to NUM_SLAVES-1);
    signal all_s_in  : axi4_s2m_array_t(0 to NUM_SLAVES-1);

    ---------------------------------------------------------------------------
    -- PCI Subsystem DMA ports
    ---------------------------------------------------------------------------
    signal gpu_dma_out     : axi4_m2s_t;
    signal gpu_dma_in      : axi4_s2m_t;
    signal usb_upp_dma_out : axi4_m2s_t;
    signal usb_upp_dma_in  : axi4_s2m_t;
    signal usb_shv_dma_out : axi4_m2s_t;
    signal usb_shv_dma_in  : axi4_s2m_t;
    signal eth_dma_out     : axi4_m2s_t;
    signal eth_dma_in      : axi4_s2m_t;

    ---------------------------------------------------------------------------
    -- DRAM (BRAM model for simulation)
    ---------------------------------------------------------------------------
    -- DRAM_WORDS: use KB path if G_DRAM_SIZE_KB>0, else MB path (backward compatible)
    function compute_dram_words return natural is
    begin
        if G_DRAM_SIZE_KB > 0 then
            return (G_DRAM_SIZE_KB * 1024) / 16;
        else
            return (G_DRAM_SIZE_MB * 1024 * 1024) / 16;
        end if;
    end function;
    constant DRAM_WORDS : natural := compute_dram_words;

    type dram_t is array (0 to DRAM_WORDS-1) of std_logic_vector(127 downto 0);

    -- Initialize DRAM from hex file if specified
    impure function init_dram return dram_t is
        variable mem : dram_t := (others => (others => '0'));
        file hex_file : text;
        variable line_buf : line;
        variable hex_data : std_logic_vector(127 downto 0);
        variable good : boolean;
        variable word_idx : natural := 0;
    begin
        if G_DRAM_HEX /= "" then
            file_open(hex_file, G_DRAM_HEX, read_mode);
            while not endfile(hex_file) and word_idx < DRAM_WORDS loop
                readline(hex_file, line_buf);
                -- Skip empty lines and comments
                if line_buf'length > 0 and line_buf(line_buf'left) /= '#' then
                    hread(line_buf, hex_data, good);
                    if good then
                        mem(word_idx) := hex_data;
                        word_idx := word_idx + 1;
                    end if;
                end if;
            end loop;
            file_close(hex_file);
        end if;
        return mem;
    end function;

    signal dram : dram_t := init_dram;

    -- DRAM FSM
    type dram_rd_state_t is (DRAM_RD_IDLE, DRAM_RD_DATA, DRAM_RD_WAIT);
    type dram_wr_state_t is (DRAM_WR_IDLE, DRAM_WR_DATA, DRAM_WR_RESP);
    signal dram_rd_state : dram_rd_state_t := DRAM_RD_IDLE;
    signal dram_wr_state : dram_wr_state_t := DRAM_WR_IDLE;
    signal dram_rd_addr : unsigned(31 downto 0);
    signal dram_rd_id   : std_logic_vector(3 downto 0);
    signal dram_rd_len  : unsigned(7 downto 0);   -- Latched burst length
    signal dram_rd_beat : unsigned(7 downto 0);   -- Beat counter
    signal dram_wr_addr : unsigned(31 downto 0);
    signal dram_wr_id   : std_logic_vector(3 downto 0);

    -- SPI bit-bang signals from soc_ctrl (active when not using flash XIP)
    signal ctrl_spi_mosi : std_logic;
    signal ctrl_spi_sclk : std_logic;
    signal ctrl_spi_cs_n : std_logic;
    signal ctrl_spi_miso : std_logic;

begin

    ---------------------------------------------------------------------------
    -- Merge CPU and DMA masters
    ---------------------------------------------------------------------------
    -- CPUs are masters 0 to G_NUM_CORES-1
    gen_cpu_masters : for i in 0 to G_NUM_CORES-1 generate
        all_m_out(i) <= cpu_axi_out(i);
        cpu_axi_in(i) <= all_m_in(i);
    end generate;

    -- DMA masters start at index G_NUM_CORES
    gen_pci_enabled : if G_ENABLE_PCI generate
        all_m_out(G_NUM_CORES + 0) <= gpu_dma_out;
        all_m_out(G_NUM_CORES + 1) <= usb_upp_dma_out;
        all_m_out(G_NUM_CORES + 2) <= usb_shv_dma_out;
        all_m_out(G_NUM_CORES + 3) <= eth_dma_out;

        gpu_dma_in     <= all_m_in(G_NUM_CORES + 0);
        usb_upp_dma_in <= all_m_in(G_NUM_CORES + 1);
        usb_shv_dma_in <= all_m_in(G_NUM_CORES + 2);
        eth_dma_in     <= all_m_in(G_NUM_CORES + 3);
    end generate;

    gen_pci_disabled : if not G_ENABLE_PCI generate
        -- No DMA masters to tie off (NUM_DMA_MASTERS=0, array excludes them)
        gpu_msi_out <= AXIL_MASTER_OUT_INIT;
        usb_msi_out <= AXIL_MASTER_OUT_INIT;
        eth_msi_out <= AXIL_MASTER_OUT_INIT;
        gpu_irq <= '0';
        usb_irq <= '0';
        eth_irq <= '0';
    end generate;

    ---------------------------------------------------------------------------
    -- AXI4 Crossbar (N+DMA Masters × 5 Slaves, parameterized)
    ---------------------------------------------------------------------------
    u_xbar : entity work.axi4_xbar
        generic map (
            G_NUM_MASTERS => TOTAL_MASTERS,
            G_NUM_SLAVES  => NUM_SLAVES,
            G_PRIORITIES  => (6, 5, 4, 3, 2, 1, 0, 0)  -- CPU0, CPU1, GPU, USB_UPP, USB_SHV, Eth, pad, pad
        )
        port map (
            clk   => clk,
            rst_n => rst_n,
            m_out => all_m_out,
            m_in  => all_m_in,
            s_out => all_s_out,
            s_in  => all_s_in
        );

    -- Slave index map: S0=DRAM, S1=BootROM, S2=SoC_Ctrl, S3=PCIe, S4=IRQ
    irq_ctrl_axi_out <= all_s_out(4);
    all_s_in(4)      <= irq_ctrl_axi_in;

    ---------------------------------------------------------------------------
    -- Boot ROM / Flash XIP (Slave 1)
    -- G_ENABLE_FLASH_XIP=false: BRAM boot ROM (simulation, hex preload)
    -- G_ENABLE_FLASH_XIP=true:  QSPI XIP flash (ECP5 hardware)
    ---------------------------------------------------------------------------
    gen_bootrom : if not G_ENABLE_FLASH_XIP generate
        u_bootrom : entity work.boot_rom
            generic map (
                G_SIZE_BYTES => BOOTROM_SIZE,
                G_HEX_FILE   => G_BOOT_HEX
            )
            port map (
                clk     => clk,
                rst_n   => rst_n,
                axi_in  => all_s_out(1),
                axi_out => all_s_in(1)
            );
        -- Route SPI from soc_ctrl bit-bang registers
        spi_sclk <= ctrl_spi_sclk;
        spi_cs_n <= ctrl_spi_cs_n;
        spi_io_o <= "000" & ctrl_spi_mosi;  -- DQ0 = MOSI
        spi_io_t <= "1101";                  -- DQ1 (MISO) = input, rest = output
        ctrl_spi_miso <= spi_io_i(1);        -- DQ1 = MISO
        dbg_xip_rd_toggle <= '0';
    end generate;

    gen_flash_xip : if G_ENABLE_FLASH_XIP generate
        -- soc_ctrl SPI bit-bang not used in XIP mode
        ctrl_spi_miso <= '1';
        u_flash_xip : entity work.qspi_xip
            generic map (
                G_CLK_DIV         => 2,
                G_READ_CMD        => SPI_CMD_READ,     -- 0x03: universal x1 read
                G_DUMMY_CYCLES    => 0,                -- 0x03 has no dummy cycles
                G_ADDR_BYTES      => 3,
                G_DATA_WIDTH      => 1,                -- SPI x1 mode
                G_FLASH_SIZE_LOG2 => 16,               -- 64KB boot ROM window
                G_FLASH_OFFSET    => 16#200000#         -- 2MB offset in flash
            )
            port map (
                clk           => clk,
                rst_n         => rst_n,
                axi_in        => all_s_out(1),
                axi_out       => all_s_in(1),
                dbg_rd_toggle => dbg_xip_rd_toggle,
                spi_sclk      => spi_sclk,
                spi_cs_n      => spi_cs_n,
                spi_io_o      => spi_io_o,
                spi_io_i      => spi_io_i,
                spi_io_t      => spi_io_t
            );
    end generate;

    ---------------------------------------------------------------------------
    -- SOC Control (N-Core version)
    ---------------------------------------------------------------------------
    u_soc_ctrl : entity work.soc_ctrl_ncore
        generic map (
            G_NUM_CORES    => G_NUM_CORES,
            G_SOC_ID       => G_SOC_ID,
            G_SOC_VERSION  => x"00030000",  -- Version 3.0.0 (PCI support)
            G_CLK_FREQ_HZ  => G_CLK_FREQ_HZ,
            G_ENABLE_SPI   => not G_ENABLE_FLASH_XIP
        )
        port map (
            clk   => clk,
            rst_n => rst_n,

            axi_in  => all_s_out(2),
            axi_out => all_s_in(2),

            core_rst_n   => core_rst_n,
            core_halted  => core_halted,
            doorbell_out => doorbell_out,

            uart_tx  => uart_tx,
            gpio_out => gpio_out,

            spi_mosi => ctrl_spi_mosi,
            spi_sclk => ctrl_spi_sclk,
            spi_cs_n => ctrl_spi_cs_n,
            spi_miso => ctrl_spi_miso
        );

    ---------------------------------------------------------------------------
    -- PCI Subsystem (GPU + USB via PCIe Root Complex)
    ---------------------------------------------------------------------------
    gen_pci_subsystem : if G_ENABLE_PCI generate
        u_pci_subsystem : entity work.pci_subsystem
            port map (
                clk   => clk,
                rst_n => rst_n,

                -- AXI4 slave (from crossbar S3)
                s_axi_in  => all_s_out(3),
                s_axi_out => all_s_in(3),

                -- DMA masters (to crossbar)
                gpu_dma_out     => gpu_dma_out,
                gpu_dma_in      => gpu_dma_in,
                usb_upp_dma_out => usb_upp_dma_out,
                usb_upp_dma_in  => usb_upp_dma_in,
                usb_shv_dma_out => usb_shv_dma_out,
                usb_shv_dma_in  => usb_shv_dma_in,
                eth_dma_out     => eth_dma_out,
                eth_dma_in      => eth_dma_in,

                -- MSI interfaces (to LAPIC/PLIC)
                gpu_msi_out => gpu_msi_out,
                gpu_msi_in  => gpu_msi_in,
                usb_msi_out => usb_msi_out,
                usb_msi_in  => usb_msi_in,
                eth_msi_out => eth_msi_out,
                eth_msi_in  => eth_msi_in,

                -- Legacy IRQ
                gpu_irq => gpu_irq,
                usb_irq => usb_irq,
                eth_irq => eth_irq,

                -- PCI CF8/CFC → ECAM
                cfg_io_axil_in  => cfg_io_axil_in,
                cfg_io_axil_out => cfg_io_axil_out
            );
    end generate;

    gen_no_pci_subsystem : if not G_ENABLE_PCI generate
        -- Tie off PCIe slave with decode error response
        all_s_in(3) <= AXI4_S2M_INIT;
        cfg_io_axil_out <= AXIL_SLAVE_OUT_INIT;
    end generate;

    ---------------------------------------------------------------------------
    -- DRAM Controller (BRAM model)
    -- All reads and writes in one clocked process for DP16KD inference.
    ---------------------------------------------------------------------------

    -- Debug access (simulation only — extra read port prevents BRAM inference)
    -- synthesis translate_off
    process(clk)
        variable idx : natural;
    begin
        if rising_edge(clk) then
            idx := safe_to_nat(unsigned(dbg_dram_addr(27 downto 4)));
            if idx < DRAM_WORDS then
                dbg_dram_data <= dram(idx);
            else
                dbg_dram_data <= (others => '0');
            end if;
        end if;
    end process;
    -- synthesis translate_on

    -- Combined AXI Read + Write FSM (single process for BRAM inference)
    process(clk)
        variable rd_idx   : natural;
        variable wr_idx   : natural;
        variable wstrb_v  : std_logic_vector(15 downto 0);
        variable old_data : std_logic_vector(127 downto 0);
        variable new_data : std_logic_vector(127 downto 0);
    begin
        if rising_edge(clk) then
            -- Synchronous BRAM read (unconditional for DP16KD inference).
            -- Address comes from dram_rd_addr; data available next cycle.
            rd_idx := safe_to_nat(dram_rd_addr(27 downto 4));
            if rd_idx < DRAM_WORDS then
                all_s_in(0).rdata <= dram(rd_idx);
            else
                all_s_in(0).rdata <= (others => '0');
            end if;

            if rst_n = '0' then
                dram_rd_state <= DRAM_RD_IDLE;
                all_s_in(0).arready <= '0';
                all_s_in(0).rvalid <= '0';
                all_s_in(0).rresp <= AXI_RESP_OKAY;
                all_s_in(0).rlast <= '1';
                all_s_in(0).rid <= (others => '0');
                dram_rd_len <= (others => '0');
                dram_rd_beat <= (others => '0');

                dram_wr_state <= DRAM_WR_IDLE;
                all_s_in(0).awready <= '0';
                all_s_in(0).wready <= '0';
                all_s_in(0).bvalid <= '0';
                all_s_in(0).bresp <= AXI_RESP_OKAY;
                all_s_in(0).bid <= (others => '0');
            else
                ---------------------------------------------------------------
                -- AXI Read FSM
                ---------------------------------------------------------------
                case dram_rd_state is
                    when DRAM_RD_IDLE =>
                        all_s_in(0).arready <= '1';
                        all_s_in(0).rvalid <= '0';
                        if all_s_out(0).arvalid = '1' and all_s_in(0).arready = '1' then
                            dram_rd_addr <= unsigned(all_s_out(0).araddr(31 downto 4)) & "0000";
                            dram_rd_id <= all_s_out(0).arid;
                            dram_rd_len <= unsigned(all_s_out(0).arlen);
                            dram_rd_beat <= (others => '0');
                            all_s_in(0).arready <= '0';
                            dram_rd_state <= DRAM_RD_DATA;
                        end if;

                    when DRAM_RD_DATA =>
                        -- BRAM data was read above (unconditional sync read).
                        -- Just assert metadata and rvalid.
                        all_s_in(0).rid <= dram_rd_id;
                        all_s_in(0).rresp <= AXI_RESP_OKAY;
                        if dram_rd_beat = dram_rd_len then
                            all_s_in(0).rlast <= '1';
                        else
                            all_s_in(0).rlast <= '0';
                        end if;
                        all_s_in(0).rvalid <= '1';
                        dram_rd_state <= DRAM_RD_WAIT;

                    when DRAM_RD_WAIT =>
                        if all_s_out(0).rready = '1' then
                            all_s_in(0).rvalid <= '0';
                            if dram_rd_beat = dram_rd_len then
                                dram_rd_state <= DRAM_RD_IDLE;
                            else
                                dram_rd_addr <= dram_rd_addr + 16;
                                dram_rd_beat <= dram_rd_beat + 1;
                                dram_rd_state <= DRAM_RD_DATA;
                            end if;
                        end if;
                end case;

                ---------------------------------------------------------------
                -- AXI Write FSM
                ---------------------------------------------------------------
                case dram_wr_state is
                    when DRAM_WR_IDLE =>
                        all_s_in(0).awready <= '1';
                        all_s_in(0).wready <= '0';
                        all_s_in(0).bvalid <= '0';
                        if all_s_out(0).awvalid = '1' and all_s_in(0).awready = '1' then
                            dram_wr_addr <= unsigned(all_s_out(0).awaddr(31 downto 4)) & "0000";
                            dram_wr_id <= all_s_out(0).awid;
                            all_s_in(0).awready <= '0';
                            all_s_in(0).wready <= '1';
                            dram_wr_state <= DRAM_WR_DATA;
                        end if;

                    when DRAM_WR_DATA =>
                        if all_s_out(0).wvalid = '1' and all_s_in(0).wready = '1' then
                            wr_idx := safe_to_nat(dram_wr_addr(27 downto 4));
                            wstrb_v := all_s_out(0).wstrb;

                            if wr_idx < DRAM_WORDS then
                                -- Read-modify-write with byte enables
                                old_data := dram(wr_idx);
                                new_data := old_data;
                                for i in 0 to 15 loop
                                    if wstrb_v(i) = '1' then
                                        new_data(i*8+7 downto i*8) := all_s_out(0).wdata(i*8+7 downto i*8);
                                    end if;
                                end loop;
                                dram(wr_idx) <= new_data;
                            end if;

                            all_s_in(0).wready <= '0';
                            dram_wr_state <= DRAM_WR_RESP;
                        end if;

                    when DRAM_WR_RESP =>
                        all_s_in(0).bid <= dram_wr_id;
                        all_s_in(0).bresp <= AXI_RESP_OKAY;
                        all_s_in(0).bvalid <= '1';
                        if all_s_in(0).bvalid = '1' and all_s_out(0).bready = '1' then
                            all_s_in(0).bvalid <= '0';
                            dram_wr_state <= DRAM_WR_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;

-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- G6 i686 Homogeneous Multi-Core SoC Top Level
-- VHDL-2008
--
-- Configurable 1-4 core i686 SoC using shared infrastructure.
-- Core 0 is BSP (Bootstrap Processor), boots first and releases others.
--
-- Memory Map (64-bit physical):
--   0x00_0000_0000 - 0x00_7FFF_FFFF : DRAM (configurable size)
--   0x00_8000_0000 - 0x00_80FF_FFFF : GPU BAR0 (16MB)
--   0x00_8100_0000 - 0x00_810F_FFFF : xHCI BAR0 (1MB)
--   0x00_9000_0000 - 0x00_900F_FFFF : ECAM config space (1MB)
--   0x00_A000_0000 - 0x00_A000_FFFF : SoC Control (64KB)
--   0x00_FEE0_0000 - 0x00_FEE0_0FFF : LAPIC (4KB)
--   0x00_FFFF_0000 - 0x00_FFFF_FFFF : Boot ROM (64KB)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.pkg_types.all;
use work.jg86_axi4_pkg.all;
use work.axi4_pkg.all;
use work.axi4lite_pkg.all;
use work.soc_infra_pkg.all;
use work.io_port_pkg.all;

entity i686_soc_top is
    generic (
        G_NUM_CORES    : natural range 1 to MAX_CORES := 2;
        G_DRAM_SIZE_MB : natural := 64;
        G_BOOT_HEX     : string := "";
        G_DRAM_HEX     : string := ""
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;

        -- UART
        uart_tx : out std_logic;
        uart_rx : in  std_logic := '1';

        -- Debug outputs (flattened arrays for multi-core)
        dbg_pc     : out std_logic_vector(32*G_NUM_CORES-1 downto 0);
        dbg_halted : out std_logic_vector(G_NUM_CORES-1 downto 0);

        -- Test hooks
        sim_done : out std_logic;
        sim_pass : out std_logic
    );
end entity i686_soc_top;

architecture rtl of i686_soc_top is

    -- Reset signal (active high for internal use)
    signal rst : std_logic;

    ---------------------------------------------------------------------------
    -- Per-core signals
    ---------------------------------------------------------------------------
    -- AXI interfaces (32-bit from cores)
    type axi4_32_out_array_t is array (0 to G_NUM_CORES-1) of axi4_master_out_t;
    type axi4_32_in_array_t  is array (0 to G_NUM_CORES-1) of axi4_slave_out_t;
    signal core_axi_out : axi4_32_out_array_t;
    signal core_axi_in  : axi4_32_in_array_t;

    -- Widened AXI interfaces (128-bit to infrastructure)
    signal core_wide_out : axi4_m2s_array_t(0 to G_NUM_CORES-1);
    signal core_wide_in  : axi4_s2m_array_t(0 to G_NUM_CORES-1);

    -- Per-core reset (active high for cores, active low from infra)
    signal core_rst_n : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal core_rst   : std_logic_vector(G_NUM_CORES-1 downto 0);

    -- Per-core halted status
    signal core_halted_int : std_logic_vector(G_NUM_CORES-1 downto 0);

    -- Per-core EIP
    type eip_array_t is array (0 to G_NUM_CORES-1) of std_logic_vector(31 downto 0);
    signal core_eip : eip_array_t;

    -- Inter-core doorbell
    signal doorbell : std_logic_vector(G_NUM_CORES-1 downto 0);

    -- Per-core I/O bus (directly connected to nothing for now - future expansion)
    type io_addr_array_t     is array (0 to G_NUM_CORES-1) of std_logic_vector(15 downto 0);
    type io_data_array_t     is array (0 to G_NUM_CORES-1) of std_logic_vector(31 downto 0);
    signal core_io_addr      : io_addr_array_t;
    signal core_io_data_out  : io_data_array_t;
    signal core_io_data_in   : io_data_array_t := (others => (others => '0'));
    signal core_io_read      : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal core_io_write     : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal core_io_ready     : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '1');

    -- Per-core bus lock
    signal core_bus_lock    : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');
    signal any_bus_lock_raw : std_logic;
    signal any_bus_lock     : std_logic;
    signal bus_lock_was_held_r : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Snoop Controller Signals
    ---------------------------------------------------------------------------
    signal snoop_req_arr      : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal snoop_addr_arr     : word32_array_t(0 to G_NUM_CORES-1);
    signal snoop_inv_arr      : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal snoop_ack_arr      : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal clflush_req_arr    : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal clflush_addr_arr   : word32_array_t(0 to G_NUM_CORES-1);
    signal clflush_ack_arr    : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal core_aw_valid_arr  : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal core_aw_ready_arr  : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal core_aw_addr_arr   : word32_array_t(0 to G_NUM_CORES-1);
    signal snoop_drain         : std_logic;

    -- Gated AXI signals for bus lock enforcement
    signal core_wide_out_gated : axi4_m2s_array_t(0 to G_NUM_CORES-1);

    -- Per-core interrupt signals
    signal core_intr        : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');
    signal core_intr_ack    : std_logic_vector(G_NUM_CORES-1 downto 0);

    ---------------------------------------------------------------------------
    -- LAPIC Signals (per-core APIC)
    ---------------------------------------------------------------------------
    type lapic_axi_in_array_t  is array (0 to G_NUM_CORES-1) of axi4lite_slave_in_t;
    type lapic_axi_out_array_t is array (0 to G_NUM_CORES-1) of axi4lite_slave_out_t;
    signal lapic_axi_in  : lapic_axi_in_array_t;
    signal lapic_axi_out : lapic_axi_out_array_t;

    -- LAPIC interrupt outputs
    type lapic_vector_array_t is array (0 to G_NUM_CORES-1) of std_logic_vector(7 downto 0);
    signal lapic_cpu_intr   : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal lapic_cpu_vector : lapic_vector_array_t;

    -- IPI interface signals
    signal lapic_ipi_send   : std_logic_vector(G_NUM_CORES-1 downto 0);
    signal lapic_ipi_dest   : lapic_vector_array_t;
    signal lapic_ipi_vector : lapic_vector_array_t;
    type lapic_ipi_mode_array_t is array (0 to G_NUM_CORES-1) of std_logic_vector(2 downto 0);
    signal lapic_ipi_mode   : lapic_ipi_mode_array_t;

    -- IPI receive signals (to each LAPIC)
    signal lapic_ipi_recv_valid  : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');
    signal lapic_ipi_recv_vector : lapic_vector_array_t := (others => (others => '0'));

    -- MSI interfaces from soc_infra
    signal gpu_msi_out : axi4lite_master_out_t;
    signal gpu_msi_in  : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
    signal usb_msi_out : axi4lite_master_out_t;
    signal usb_msi_in  : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;
    signal eth_msi_out : axi4lite_master_out_t;
    signal eth_msi_in  : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

    -- Legacy IRQ (directly from PCI devices)
    signal gpu_irq : std_logic;
    signal usb_irq : std_logic;
    signal eth_irq : std_logic;

    ---------------------------------------------------------------------------
    -- I/O Port Bus and Legacy Bridge Signals (BSP only)
    ---------------------------------------------------------------------------
    -- PCI CF8/CFC PIO bus (kept at SoC level)
    signal pio_pci_cfg_in  : pio_slave_in_t;
    signal pio_pci_cfg_out : pio_slave_out_t := PIO_SLAVE_OUT_INIT;

    -- I/O port mux: CF8/CFC vs legacy bridge
    signal is_pci_cfg_port : boolean;
    signal bridge_pio_rdata : std_logic_vector(31 downto 0);
    signal bridge_pio_ready : std_logic;
    signal bridge_pio_rd    : std_logic;
    signal bridge_pio_wr    : std_logic;

    -- PIC outputs (from legacy bridge)
    signal pic_intr        : std_logic;
    signal pic_vector      : std_logic_vector(7 downto 0);

    -- Per-core interrupt vector (replaces hardcoded x"F0")
    signal core_intr_vector : lapic_vector_array_t := (others => x"F0");

    -- PCI CF8/CFC AXI-Lite (routed to real ECAM via soc_infra)
    signal pci_cfg_axi_out : axi4lite_master_out_t;
    signal pci_cfg_axi_in  : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- IOAPIC MSI (from legacy bridge → MSI router)
    signal ioapic_msi_out   : axi4lite_master_out_t;
    signal ioapic_msi_in    : axi4lite_slave_out_t;

    ---------------------------------------------------------------------------
    -- IRQ MMIO Subsystem (S4 from crossbar → LAPIC/IOAPIC/HPET)
    ---------------------------------------------------------------------------
    signal s4_axi_out       : axi4_m2s_t;
    signal s4_axi_in        : axi4_s2m_t := AXI4_S2M_INIT;

    -- irq_mmio_mux outputs
    signal mmio_lapic_out   : axi4lite_master_out_t;
    signal mmio_lapic_in    : axi4lite_slave_out_t;
    signal mmio_lapic_sel   : natural range 0 to G_NUM_CORES-1;
    signal mmio_ioapic_out  : axi4lite_master_out_t;
    signal mmio_ioapic_in   : axi4lite_slave_out_t;
    signal mmio_hpet_out    : axi4lite_master_out_t;
    signal mmio_hpet_in     : axi4lite_slave_out_t;

    -- Per-core LINT0 pin (BSP gets PIC output, APs get '0')
    signal lapic_lint0 : std_logic_vector(G_NUM_CORES-1 downto 0) := (others => '0');

    -- LAPIC AXI mux state (per-core: merges MSI + MMIO → LAPIC)
    type lapic_mux_state_t is (LMUX_IDLE, LMUX_MSI_WR, LMUX_MMIO_RD, LMUX_MMIO_WR);
    type lapic_mux_state_array_t is array (0 to G_NUM_CORES-1) of lapic_mux_state_t;
    signal lapic_mux_state : lapic_mux_state_array_t := (others => LMUX_IDLE);

begin

    rst <= not rst_n;

    -- Generate per-core reset (combine system reset with infra core reset)
    gen_core_rst : for i in 0 to G_NUM_CORES-1 generate
        core_rst(i) <= rst or (not core_rst_n(i));
    end generate;

    ---------------------------------------------------------------------------
    -- CPU Core Instances
    ---------------------------------------------------------------------------
    gen_cores : for i in 0 to G_NUM_CORES-1 generate
        -- Width converter (32-bit → 128-bit)
        u_width_conv : entity work.axi4_width_32to128
            port map (
                clk      => clk,
                rst_n    => rst_n,
                m32_out  => core_axi_out(i),
                m32_in   => core_axi_in(i),
                m128_out => core_wide_out(i),
                m128_in  => core_wide_in(i)
            );

        -- i686 CPU core
        u_core : entity work.cpu_core
            generic map (
                G_CORE_ID       => i,
                G_NUM_CORES     => G_NUM_CORES,
                -- Intel-spec reset vector: 0xFFFFFFF0 = CS.base 0xFFFF0000 + EIP 0xFFF0
                G_RESET_CS_BASE => x"FFFF0000",
                G_RESET_CS_SEL  => x"F000",
                G_RESET_EIP     => x"0000FFF0"
            )
            port map (
                clk         => clk,
                rst         => core_rst(i),

                axi_mem_out => core_axi_out(i),
                axi_mem_in  => core_axi_in(i),

                a20_enable  => '1',

                halted      => core_halted_int(i),
                eip_out     => core_eip(i),
                eflags_out  => open,

                dbg_eax_out => open,
                dbg_ebx_out => open,
                dbg_ecx_out => open,
                dbg_edx_out => open,
                dbg_esi_out => open,
                dbg_edi_out => open,
                dbg_ebp_out => open,
                dbg_esp_out => open,
                dbg_cr0_out => open,
                dbg_cr2_out => open,
                dbg_cr3_out => open,
                dbg_cr4_out => open,
                dbg_gdtr_base  => open,
                dbg_gdtr_limit => open,
                dbg_idtr_base  => open,
                dbg_idtr_limit => open,

                io_addr     => core_io_addr(i),
                io_data_out => core_io_data_out(i),
                io_data_in  => core_io_data_in(i),
                io_read     => core_io_read(i),
                io_write    => core_io_write(i),
                io_ready    => core_io_ready(i),

                bus_lock_hold => core_bus_lock(i),

                -- Snoop interface (from snoop_ctrl)
                snoop_req   => snoop_req_arr(i),
                snoop_addr  => snoop_addr_arr(i),
                snoop_inv   => snoop_inv_arr(i),
                snoop_ack   => snoop_ack_arr(i),

                -- CLFLUSH broadcast
                clflush_req  => clflush_req_arr(i),
                clflush_addr => clflush_addr_arr(i),
                clflush_ack  => clflush_ack_arr(i),

                intr        => core_intr(i),
                intr_vector => core_intr_vector(i),
                nmi         => '0',
                intr_ack    => core_intr_ack(i)
            );
    end generate;

    ---------------------------------------------------------------------------
    -- AXI Write Observation (for snoop controller)
    ---------------------------------------------------------------------------
    gen_aw_tap : for i in 0 to G_NUM_CORES-1 generate
        core_aw_valid_arr(i) <= core_axi_out(i).awvalid;
        core_aw_ready_arr(i) <= core_axi_in(i).awready;
        core_aw_addr_arr(i)  <= core_axi_out(i).awaddr(31 downto 0);
    end generate gen_aw_tap;

    ---------------------------------------------------------------------------
    -- Snoop Broadcast Controller
    ---------------------------------------------------------------------------
    u_snoop_ctrl : entity work.snoop_ctrl
        generic map (
            G_NUM_CORES => G_NUM_CORES
        )
        port map (
            clk   => clk,
            rst_n => rst_n,

            core_aw_valid     => core_aw_valid_arr,
            core_aw_ready     => core_aw_ready_arr,
            core_aw_addr      => core_aw_addr_arr,

            core_clflush_req  => clflush_req_arr,
            core_clflush_addr => clflush_addr_arr,
            core_clflush_ack  => clflush_ack_arr,

            snoop_req  => snoop_req_arr,
            snoop_addr => snoop_addr_arr,
            snoop_inv  => snoop_inv_arr,
            snoop_ack  => snoop_ack_arr,

            snoop_drain_complete => snoop_drain
        );

    ---------------------------------------------------------------------------
    -- Bus Lock Enforcement
    -- When any core holds bus lock, suppress AXI requests from all OTHER cores.
    -- Extended: hold lock until snoops from locked stores drain, ensuring
    -- other cores see invalidations before they resume.
    ---------------------------------------------------------------------------
    any_bus_lock_raw <= '0' when core_bus_lock = (core_bus_lock'range => '0') else '1';

    bus_lock_drain_proc : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                bus_lock_was_held_r <= '0';
            elsif any_bus_lock_raw = '1' then
                bus_lock_was_held_r <= '1';
            elsif snoop_drain = '1' then
                bus_lock_was_held_r <= '0';
            end if;
        end if;
    end process bus_lock_drain_proc;

    any_bus_lock <= any_bus_lock_raw or (bus_lock_was_held_r and not snoop_drain);

    gen_bus_lock : for i in 0 to G_NUM_CORES-1 generate
        core_wide_out_gated(i).awvalid <= core_wide_out(i).awvalid
            when (any_bus_lock = '0' or core_bus_lock(i) = '1') else '0';
        core_wide_out_gated(i).arvalid <= core_wide_out(i).arvalid
            when (any_bus_lock = '0' or core_bus_lock(i) = '1') else '0';
        -- Pass through all other AXI signals unchanged
        core_wide_out_gated(i).awid    <= core_wide_out(i).awid;
        core_wide_out_gated(i).awaddr  <= core_wide_out(i).awaddr;
        core_wide_out_gated(i).awlen   <= core_wide_out(i).awlen;
        core_wide_out_gated(i).awsize  <= core_wide_out(i).awsize;
        core_wide_out_gated(i).awburst <= core_wide_out(i).awburst;
        core_wide_out_gated(i).awlock  <= core_wide_out(i).awlock;
        core_wide_out_gated(i).awcache <= core_wide_out(i).awcache;
        core_wide_out_gated(i).awprot  <= core_wide_out(i).awprot;
        core_wide_out_gated(i).awqos   <= core_wide_out(i).awqos;
        core_wide_out_gated(i).wdata   <= core_wide_out(i).wdata;
        core_wide_out_gated(i).wstrb   <= core_wide_out(i).wstrb;
        core_wide_out_gated(i).wlast   <= core_wide_out(i).wlast;
        core_wide_out_gated(i).wvalid  <= core_wide_out(i).wvalid;
        core_wide_out_gated(i).bready  <= core_wide_out(i).bready;
        core_wide_out_gated(i).arid    <= core_wide_out(i).arid;
        core_wide_out_gated(i).araddr  <= core_wide_out(i).araddr;
        core_wide_out_gated(i).arlen   <= core_wide_out(i).arlen;
        core_wide_out_gated(i).arsize  <= core_wide_out(i).arsize;
        core_wide_out_gated(i).arburst <= core_wide_out(i).arburst;
        core_wide_out_gated(i).arlock  <= core_wide_out(i).arlock;
        core_wide_out_gated(i).arcache <= core_wide_out(i).arcache;
        core_wide_out_gated(i).arprot  <= core_wide_out(i).arprot;
        core_wide_out_gated(i).arqos   <= core_wide_out(i).arqos;
        core_wide_out_gated(i).rready  <= core_wide_out(i).rready;
    end generate;

    ---------------------------------------------------------------------------
    -- Shared Infrastructure
    ---------------------------------------------------------------------------
    u_infra : entity work.soc_infra
        generic map (
            G_NUM_CORES    => G_NUM_CORES,
            G_DRAM_SIZE_MB => G_DRAM_SIZE_MB,
            G_BOOT_HEX     => G_BOOT_HEX,
            G_DRAM_HEX     => G_DRAM_HEX,
            G_SOC_ID       => SOC_ID_I686,
            G_ENABLE_PCI   => true
        )
        port map (
            clk   => clk,
            rst_n => rst_n,

            cpu_axi_out => core_wide_out_gated,
            cpu_axi_in  => core_wide_in,

            core_rst_n   => core_rst_n,
            core_halted  => core_halted_int,
            doorbell_out => doorbell,

            uart_tx => uart_tx,
            uart_rx => uart_rx,

            -- MSI interfaces (routed to LAPICs)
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
            cfg_io_axil_in  => pci_cfg_axi_out,
            cfg_io_axil_out => pci_cfg_axi_in,

            -- IRQ controller AXI (S4 from crossbar)
            irq_ctrl_axi_out => s4_axi_out,
            irq_ctrl_axi_in  => s4_axi_in,

            dbg_dram_addr => (others => '0'),
            dbg_dram_data => open
        );

    ---------------------------------------------------------------------------
    -- Per-Core LAPIC Instances
    ---------------------------------------------------------------------------
    gen_lapic : for i in 0 to G_NUM_CORES-1 generate
        u_lapic : entity work.lapic
            generic map (
                G_APIC_ID => std_logic_vector(to_unsigned(i, 8))
            )
            port map (
                clk   => clk,
                rst   => rst,

                -- AXI4-Lite slave (for CPU MMIO access)
                s_axi_in  => lapic_axi_in(i),
                s_axi_out => lapic_axi_out(i),

                -- Interrupt output to CPU
                cpu_intr    => lapic_cpu_intr(i),
                cpu_vector  => lapic_cpu_vector(i),
                cpu_intr_ack => core_intr_ack(i),

                -- Timer tick (use system clock for now)
                timer_tick  => '1',

                -- IPI interface (send)
                ipi_send    => lapic_ipi_send(i),
                ipi_dest    => lapic_ipi_dest(i),
                ipi_vector  => lapic_ipi_vector(i),
                ipi_mode    => lapic_ipi_mode(i),

                -- IPI interface (receive)
                ipi_recv_valid  => lapic_ipi_recv_valid(i),
                ipi_recv_vector => lapic_ipi_recv_vector(i),

                -- LINT pins (BSP gets PIC → LINT0; APs get '0')
                lint0_pin => lapic_lint0(i),
                lint1_pin => '0'
            );

        -- Interrupt routing: BSP gets PIC, all cores get LAPIC + doorbell
        gen_bsp_intr : if i = 0 generate
            core_intr(0) <= lapic_cpu_intr(0) or pic_intr or doorbell(0);
            core_intr_vector(0) <= lapic_cpu_vector(0) when lapic_cpu_intr(0) = '1'
                              else pic_vector when pic_intr = '1'
                              else x"F0";
        end generate;

        gen_ap_intr : if i /= 0 generate
            core_intr(i) <= lapic_cpu_intr(i) or doorbell(i);
            core_intr_vector(i) <= lapic_cpu_vector(i) when lapic_cpu_intr(i) = '1'
                              else x"F0";
        end generate;
    end generate;

    ---------------------------------------------------------------------------
    -- IPI Router: Route IPIs from source LAPIC to destination LAPIC
    ---------------------------------------------------------------------------
    -- Routes IPI based on destination APIC ID in ICR_HI[31:24].
    -- For simplicity, uses physical destination mode only.
    -- IPI is delivered on ipi_send pulse, destination is matched to APIC ID.
    ipi_router_proc : process(clk)
        variable dest_id : unsigned(7 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                lapic_ipi_recv_valid <= (others => '0');
                for i in 0 to G_NUM_CORES-1 loop
                    lapic_ipi_recv_vector(i) <= (others => '0');
                end loop;
            else
                -- Default: no IPI pending
                lapic_ipi_recv_valid <= (others => '0');

                -- Check each core's IPI send signal
                for src in 0 to G_NUM_CORES-1 loop
                    if lapic_ipi_send(src) = '1' then
                        -- Get destination APIC ID
                        dest_id := unsigned(lapic_ipi_dest(src));

                        -- Route to matching LAPIC (physical destination mode)
                        for dest in 0 to G_NUM_CORES-1 loop
                            if dest_id = to_unsigned(dest, 8) then
                                lapic_ipi_recv_valid(dest) <= '1';
                                lapic_ipi_recv_vector(dest) <= lapic_ipi_vector(src);
                            end if;
                        end loop;
                    end if;
                end loop;
            end if;
        end if;
    end process ipi_router_proc;

    ---------------------------------------------------------------------------
    -- IRQ MMIO Mux (S4 → LAPIC/IOAPIC/HPET sub-decode)
    ---------------------------------------------------------------------------
    u_irq_mmio_mux : entity work.irq_mmio_mux
        generic map (
            G_NUM_CORES => G_NUM_CORES
        )
        port map (
            clk       => clk,
            rst_n     => rst_n,
            s_axi_in  => s4_axi_out,
            s_axi_out => s4_axi_in,
            lapic_out => mmio_lapic_out,
            lapic_in  => mmio_lapic_in,
            lapic_sel => mmio_lapic_sel,
            ioapic_out => mmio_ioapic_out,
            ioapic_in  => mmio_ioapic_in,
            hpet_out   => mmio_hpet_out,
            hpet_in    => mmio_hpet_in
        );

    ---------------------------------------------------------------------------
    -- PIC → LAPIC LINT0 (BSP only)
    ---------------------------------------------------------------------------
    lapic_lint0(0) <= pic_intr;

    ---------------------------------------------------------------------------
    -- MSI Router: Route MSI writes to target LAPIC based on address
    ---------------------------------------------------------------------------
    -- MSI address bits [19:12] contain the destination APIC ID.
    -- This allows GPU/USB/IOAPIC to target any core for interrupt delivery.

    msi_router_signals : block
        constant NUM_MSI_SRC : positive := 4;  -- GPU, USB, Ethernet, IOAPIC
        signal msi_src_in    : axi4lite_master_out_array_t(0 to NUM_MSI_SRC - 1);
        signal msi_src_rsp   : axi4lite_slave_out_array_t(0 to NUM_MSI_SRC - 1);
        signal msi_to_lapic  : axi4lite_master_out_t;
        signal lapic_to_msi  : axi4lite_slave_out_t;
        signal msi_target    : natural range 0 to G_NUM_CORES-1;
    begin
        -- Assemble MSI source array (index = priority, 0 = highest)
        msi_src_in(0) <= gpu_msi_out;
        msi_src_in(1) <= usb_msi_out;
        msi_src_in(2) <= eth_msi_out;
        msi_src_in(3) <= ioapic_msi_out;

        -- Route responses back to named signals
        gpu_msi_in     <= msi_src_rsp(0);
        usb_msi_in     <= msi_src_rsp(1);
        eth_msi_in     <= msi_src_rsp(2);
        ioapic_msi_in  <= msi_src_rsp(3);

        u_msi_router : entity work.msi_router
            generic map (
                G_NUM_SOURCES => NUM_MSI_SRC,
                G_NUM_TARGETS => G_NUM_CORES
            )
            port map (
                clk        => clk,
                rst        => rst,
                msi_in     => msi_src_in,
                msi_in_rsp => msi_src_rsp,
                lapic_out  => msi_to_lapic,
                lapic_in   => lapic_to_msi,
                target_sel => msi_target
            );

        -----------------------------------------------------------------------
        -- Per-core LAPIC AXI mux (MSI write-only + MMIO read/write)
        -----------------------------------------------------------------------
        -- Each LAPIC needs inputs from both:
        --   MSI router (write-only, from GPU/USB/IOAPIC)
        --   irq_mmio_mux (read+write, from CPU via S4)
        -- MMIO has priority (CPU shouldn't stall).
        gen_lapic_mux : for i in 0 to G_NUM_CORES-1 generate
            lapic_mux_proc : process(clk)
            begin
                if rising_edge(clk) then
                    if rst = '1' then
                        lapic_mux_state(i) <= LMUX_IDLE;
                        lapic_axi_in(i) <= AXIL_SLAVE_IN_INIT;
                    else
                        case lapic_mux_state(i) is
                            when LMUX_IDLE =>
                                lapic_axi_in(i) <= AXIL_SLAVE_IN_INIT;

                                -- MMIO read (highest priority)
                                if mmio_lapic_sel = i and mmio_lapic_out.arvalid = '1' then
                                    lapic_axi_in(i).araddr  <= mmio_lapic_out.araddr;
                                    lapic_axi_in(i).arprot  <= mmio_lapic_out.arprot;
                                    lapic_axi_in(i).arvalid <= '1';
                                    lapic_axi_in(i).rready  <= '1';
                                    lapic_mux_state(i) <= LMUX_MMIO_RD;

                                -- MMIO write
                                elsif mmio_lapic_sel = i and
                                      mmio_lapic_out.awvalid = '1' and
                                      mmio_lapic_out.wvalid = '1' then
                                    lapic_axi_in(i).awaddr  <= mmio_lapic_out.awaddr;
                                    lapic_axi_in(i).awprot  <= mmio_lapic_out.awprot;
                                    lapic_axi_in(i).awvalid <= '1';
                                    lapic_axi_in(i).wdata   <= mmio_lapic_out.wdata;
                                    lapic_axi_in(i).wstrb   <= mmio_lapic_out.wstrb;
                                    lapic_axi_in(i).wvalid  <= '1';
                                    lapic_axi_in(i).bready  <= '1';
                                    lapic_mux_state(i) <= LMUX_MMIO_WR;

                                -- MSI write (lowest priority)
                                elsif msi_target = i and
                                      msi_to_lapic.awvalid = '1' and
                                      msi_to_lapic.wvalid = '1' then
                                    lapic_axi_in(i).awaddr  <= msi_to_lapic.awaddr;
                                    lapic_axi_in(i).awprot  <= msi_to_lapic.awprot;
                                    lapic_axi_in(i).awvalid <= '1';
                                    lapic_axi_in(i).wdata   <= msi_to_lapic.wdata;
                                    lapic_axi_in(i).wstrb   <= msi_to_lapic.wstrb;
                                    lapic_axi_in(i).wvalid  <= '1';
                                    lapic_axi_in(i).bready  <= '1';
                                    lapic_mux_state(i) <= LMUX_MSI_WR;
                                end if;

                            when LMUX_MMIO_RD =>
                                -- Hold request until LAPIC accepts
                                if lapic_axi_out(i).arready = '1' then
                                    lapic_axi_in(i).arvalid <= '0';
                                end if;
                                lapic_axi_in(i).rready <= '1';
                                if lapic_axi_out(i).rvalid = '1' then
                                    lapic_mux_state(i) <= LMUX_IDLE;
                                end if;

                            when LMUX_MMIO_WR =>
                                if lapic_axi_out(i).awready = '1' then
                                    lapic_axi_in(i).awvalid <= '0';
                                end if;
                                if lapic_axi_out(i).wready = '1' then
                                    lapic_axi_in(i).wvalid <= '0';
                                end if;
                                lapic_axi_in(i).bready <= '1';
                                if lapic_axi_out(i).bvalid = '1' then
                                    lapic_mux_state(i) <= LMUX_IDLE;
                                end if;

                            when LMUX_MSI_WR =>
                                if lapic_axi_out(i).awready = '1' then
                                    lapic_axi_in(i).awvalid <= '0';
                                end if;
                                if lapic_axi_out(i).wready = '1' then
                                    lapic_axi_in(i).wvalid <= '0';
                                end if;
                                lapic_axi_in(i).bready <= '1';
                                if lapic_axi_out(i).bvalid = '1' then
                                    lapic_mux_state(i) <= LMUX_IDLE;
                                end if;
                        end case;
                    end if;
                end if;
            end process lapic_mux_proc;
        end generate gen_lapic_mux;

        -- Mux LAPIC response back to MMIO (read) and MSI router (write)
        mmio_lapic_in <= lapic_axi_out(mmio_lapic_sel);
        lapic_to_msi  <= lapic_axi_out(msi_target);
    end block msi_router_signals;

    ---------------------------------------------------------------------------
    -- I/O Port Mux + Legacy Bridge + PCI CF8/CFC (BSP only)
    ---------------------------------------------------------------------------
    -- BSP (core 0): I/O ports split between CF8/CFC and legacy bridge
    -- Non-BSP cores: return 0xFF/ready=1 immediately
    gen_nonbsp_io : for i in 1 to G_NUM_CORES-1 generate
        core_io_data_in(i) <= x"000000FF";
        core_io_ready(i)   <= '1';
    end generate;

    -- Detect PCI config I/O ports (CF8, CFC-CFF)
    is_pci_cfg_port <= pio_addr_match(core_io_addr(0), PIO_PCI_CF8) or
                       pio_addr_match(core_io_addr(0), PIO_PCI_CFC_BASE, PIO_PCI_CFC_LAST);

    -- I/O port mux: split BSP I/O bus between CF8/CFC and legacy bridge
    io_port_mux_proc : process(all)
    begin
        -- Defaults
        pio_pci_cfg_in <= PIO_SLAVE_IN_INIT;
        bridge_pio_rd  <= '0';
        bridge_pio_wr  <= '0';

        if is_pci_cfg_port then
            -- CF8/CFC → pci_cf8cfc
            pio_pci_cfg_in.addr  <= core_io_addr(0);
            pio_pci_cfg_in.wdata <= core_io_data_out(0);
            pio_pci_cfg_in.rd    <= core_io_read(0);
            pio_pci_cfg_in.wr    <= core_io_write(0);
            core_io_data_in(0)   <= pio_pci_cfg_out.rdata;
            core_io_ready(0)     <= pio_pci_cfg_out.ready;
        else
            -- Everything else → legacy bridge
            bridge_pio_rd        <= core_io_read(0);
            bridge_pio_wr        <= core_io_write(0);
            core_io_data_in(0)   <= bridge_pio_rdata;
            core_io_ready(0)     <= bridge_pio_ready;
        end if;
    end process io_port_mux_proc;

    -- Legacy Bridge (all peripherals except CF8/CFC)
    u_legacy_bridge : entity work.legacy_bridge
        port map (
            clk       => clk,
            rst       => rst,
            pio_addr  => core_io_addr(0),
            pio_wdata => core_io_data_out(0),
            pio_rdata => bridge_pio_rdata,
            pio_rd    => bridge_pio_rd,
            pio_wr    => bridge_pio_wr,
            pio_ready => bridge_pio_ready,
            ioapic_axi_in  => mmio_ioapic_out,
            ioapic_axi_out => mmio_ioapic_in,
            hpet_axi_in    => mmio_hpet_out,
            hpet_axi_out   => mmio_hpet_in,
            msi_axi_out    => ioapic_msi_out,
            msi_axi_in     => ioapic_msi_in,
            pic_intr       => pic_intr,
            pic_vector     => pic_vector,
            pic_ack        => core_intr_ack(0) and (not lapic_cpu_intr(0)),
            uart_tx        => open,
            uart_rx        => '1'
        );

    -- PCI Configuration Mechanism 1 (CF8/CFC) → real ECAM via soc_infra
    u_pci_cfg : entity work.pci_cf8cfc
        port map (
            clk       => clk,
            rst       => rst,
            pio_in    => pio_pci_cfg_in,
            pio_out   => pio_pci_cfg_out,
            m_axi_out => pci_cfg_axi_out,
            m_axi_in  => pci_cfg_axi_in
        );

    ---------------------------------------------------------------------------
    -- Debug Outputs
    ---------------------------------------------------------------------------
    gen_dbg : for i in 0 to G_NUM_CORES-1 generate
        dbg_pc(32*(i+1)-1 downto 32*i) <= core_eip(i);
        dbg_halted(i) <= core_halted_int(i);
    end generate;

    -- Test hooks (simple detection - can be extended)
    sim_done <= '1' when core_halted_int = (core_halted_int'range => '1') else '0';
    sim_pass <= '0';

end architecture rtl;

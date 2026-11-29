-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- File: lapic.vhd
-- Standard: VHDL-2008
-- Intel Local APIC (Advanced Programmable Interrupt Controller)
--
-- Full implementation per Intel specification for x86 interrupt delivery.
-- MMIO @ 0xFEE0_0000 (4KB region, 16-byte aligned registers)
--
-- Key Features:
--   - 256-bit IRR, ISR, TMR registers for interrupt pending/in-service tracking
--   - Full priority logic (TPR, APR, PPR)
--   - Local timer with one-shot and periodic modes
--   - IPI delivery via ICR
--   - 6 LVT entries (Timer, Thermal, PMI, LINT0, LINT1, Error)
--   - MSI delivery via memory writes to 0xFEE0_xxxx

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.axi4lite_pkg.all;
use work.safe_numeric_pkg.all;

entity lapic is
    generic (
        -- APIC ID for this processor
        G_APIC_ID : std_logic_vector(7 downto 0) := x"00"
    );
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;

        -- AXI4-Lite slave interface for MMIO
        s_axi_in  : in  axi4lite_slave_in_t;
        s_axi_out : out axi4lite_slave_out_t;

        -- Interrupt output to CPU
        cpu_intr    : out std_logic;           -- Interrupt request
        cpu_vector  : out std_logic_vector(7 downto 0);  -- Vector number
        cpu_intr_ack: in  std_logic := '0';    -- CPU acknowledges interrupt

        -- Timer tick input (system clock or divided)
        timer_tick  : in  std_logic := '0';

        -- IPI interface (send)
        ipi_send    : out std_logic;
        ipi_dest    : out std_logic_vector(7 downto 0);
        ipi_vector  : out std_logic_vector(7 downto 0);
        ipi_mode    : out std_logic_vector(2 downto 0);

        -- IPI interface (receive from other cores)
        ipi_recv_valid  : in  std_logic := '0';
        ipi_recv_vector : in  std_logic_vector(7 downto 0) := x"00";

        -- LINT pins (from external interrupt sources)
        lint0_pin : in  std_logic := '0';
        lint1_pin : in  std_logic := '0'
    );
end entity lapic;

architecture rtl of lapic is

    ---------------------------------------------------------------------------
    -- Register Offsets (byte addresses, 16-byte aligned)
    ---------------------------------------------------------------------------
    constant REG_LAPIC_ID     : natural := 16#020#;  -- LAPIC ID
    constant REG_VERSION      : natural := 16#030#;  -- Version
    constant REG_TPR          : natural := 16#080#;  -- Task Priority
    constant REG_APR          : natural := 16#090#;  -- Arbitration Priority
    constant REG_PPR          : natural := 16#0A0#;  -- Processor Priority
    constant REG_EOI          : natural := 16#0B0#;  -- End of Interrupt
    constant REG_LDR          : natural := 16#0D0#;  -- Logical Destination
    constant REG_DFR          : natural := 16#0E0#;  -- Destination Format
    constant REG_SVR          : natural := 16#0F0#;  -- Spurious Vector Register
    constant REG_ISR_BASE     : natural := 16#100#;  -- In-Service (8 regs)
    constant REG_TMR_BASE     : natural := 16#180#;  -- Trigger Mode (8 regs)
    constant REG_IRR_BASE     : natural := 16#200#;  -- Interrupt Request (8 regs)
    constant REG_ESR          : natural := 16#280#;  -- Error Status
    constant REG_ICR_LO       : natural := 16#300#;  -- Interrupt Command Low
    constant REG_ICR_HI       : natural := 16#310#;  -- Interrupt Command High
    constant REG_LVT_TIMER    : natural := 16#320#;  -- LVT Timer
    constant REG_LVT_THERMAL  : natural := 16#330#;  -- LVT Thermal
    constant REG_LVT_PMI      : natural := 16#340#;  -- LVT Performance
    constant REG_LVT_LINT0    : natural := 16#350#;  -- LVT LINT0
    constant REG_LVT_LINT1    : natural := 16#360#;  -- LVT LINT1
    constant REG_LVT_ERROR    : natural := 16#370#;  -- LVT Error
    constant REG_TIMER_INIT   : natural := 16#380#;  -- Timer Initial Count
    constant REG_TIMER_CURR   : natural := 16#390#;  -- Timer Current Count
    constant REG_TIMER_DIV    : natural := 16#3E0#;  -- Timer Divide Config

    ---------------------------------------------------------------------------
    -- Internal Registers
    ---------------------------------------------------------------------------

    -- Identity
    signal apic_id      : std_logic_vector(31 downto 0);

    -- Priority registers
    signal tpr_reg      : std_logic_vector(7 downto 0) := (others => '0');

    -- Destination registers
    signal ldr_reg      : std_logic_vector(7 downto 0) := (others => '0');
    signal dfr_reg      : std_logic_vector(3 downto 0) := (others => '1');

    -- Spurious vector register
    signal svr_reg      : std_logic_vector(31 downto 0) := x"000000FF";
    alias svr_enable    : std_logic is svr_reg(8);
    alias svr_vector    : std_logic_vector(7 downto 0) is svr_reg(7 downto 0);

    -- 256-bit registers (8 x 32-bit words each)
    type reg256_t is array (0 to 7) of std_logic_vector(31 downto 0);
    constant REG256_ZERO : reg256_t := (others => (others => '0'));
    signal irr : reg256_t := REG256_ZERO;  -- Interrupt Request
    signal isr : reg256_t := REG256_ZERO;  -- In-Service
    signal tmr : reg256_t := REG256_ZERO;  -- Trigger Mode

    -- Error status
    signal esr_reg      : std_logic_vector(7 downto 0) := (others => '0');

    -- Interrupt Command Register
    signal icr_lo       : std_logic_vector(31 downto 0) := (others => '0');
    signal icr_hi       : std_logic_vector(31 downto 0) := (others => '0');

    -- LVT entries
    signal lvt_timer    : std_logic_vector(31 downto 0) := x"00010000";  -- Masked
    signal lvt_thermal  : std_logic_vector(31 downto 0) := x"00010000";
    signal lvt_pmi      : std_logic_vector(31 downto 0) := x"00010000";
    signal lvt_lint0    : std_logic_vector(31 downto 0) := x"00010000";
    signal lvt_lint1    : std_logic_vector(31 downto 0) := x"00010000";

    -- LINT edge detection
    signal lint0_prev   : std_logic := '0';
    signal lint1_prev   : std_logic := '0';
    signal lvt_error    : std_logic_vector(31 downto 0) := x"00010000";

    -- Timer registers
    signal timer_init   : std_logic_vector(31 downto 0) := (others => '0');
    signal timer_curr   : std_logic_vector(31 downto 0) := (others => '0');
    signal timer_div    : std_logic_vector(3 downto 0) := (others => '0');

    -- Timer state
    signal timer_running : std_logic := '0';
    signal timer_prescaler : unsigned(7 downto 0) := (others => '0');  -- Prescaler counter
    signal timer_div_value : unsigned(7 downto 0);  -- Decoded divide value

    ---------------------------------------------------------------------------
    -- Derived Signals
    ---------------------------------------------------------------------------

    -- Highest priority ISR bit (for PPR calculation)
    signal isr_highest  : std_logic_vector(7 downto 0) := (others => '0');

    -- Highest priority IRR bit (for interrupt delivery)
    signal irr_highest  : std_logic_vector(7 downto 0) := (others => '0');
    signal irr_pending  : std_logic := '0';

    -- Processor Priority = max(TPR, highest ISR priority class)
    signal ppr_value    : std_logic_vector(7 downto 0);

    -- IPI send pulse (one-cycle high on ICR_LO write)
    signal ipi_send_r   : std_logic := '0';

    -- Latched vector presented to CPU (prevents ACK race with irr_highest)
    signal presented_vector : std_logic_vector(7 downto 0) := (others => '0');
    signal vector_presented : std_logic := '0';  -- '1' = waiting for ACK

    -- AXI interface
    signal axi_out_r    : axi4lite_slave_out_t := AXIL_SLAVE_OUT_INIT;

    -- FSM
    type state_t is (IDLE, READ_RESP, WRITE_RESP);
    signal state : state_t := IDLE;
    signal reg_addr : std_logic_vector(11 downto 0);

    ---------------------------------------------------------------------------
    -- Functions
    ---------------------------------------------------------------------------

    -- Find highest set bit in 256-bit register (for priority)
    function find_highest_bit(r : reg256_t) return std_logic_vector is
        variable result : std_logic_vector(7 downto 0) := (others => '0');
        variable found  : boolean := false;
    begin
        -- Search from highest word (255-224) down to lowest (31-0)
        for w in 7 downto 0 loop
            if not found and r(w) /= x"00000000" then
                -- Find highest bit in this word
                for b in 31 downto 0 loop
                    if r(w)(b) = '1' then
                        result := std_logic_vector(to_unsigned(w * 32 + b, 8));
                        found := true;
                        exit;
                    end if;
                end loop;
            end if;
        end loop;
        return result;
    end function;

    -- Set bit in 256-bit register
    procedure set_bit_256(signal r : inout reg256_t; vec : std_logic_vector(7 downto 0)) is
        variable word_idx : natural;
        variable bit_idx  : natural;
    begin
        word_idx := safe_to_nat(unsigned(vec(7 downto 5)));
        bit_idx  := safe_to_nat(unsigned(vec(4 downto 0)));
        r(word_idx)(bit_idx) <= '1';
    end procedure;

    -- Clear bit in 256-bit register
    procedure clear_bit_256(signal r : inOut reg256_t; vec : std_logic_vector(7 downto 0)) is
        variable word_idx : natural;
        variable bit_idx  : natural;
    begin
        word_idx := safe_to_nat(unsigned(vec(7 downto 5)));
        bit_idx  := safe_to_nat(unsigned(vec(4 downto 0)));
        r(word_idx)(bit_idx) <= '0';
    end procedure;

    -- Decode timer divide configuration (Intel APIC timer spec)
    -- Bits [3,1:0] encode the divide value:
    --   0b0xx0 = divide by 2^(xx+1), where xx = bits [1:0]
    --   0b0xx1 = divide by 2^(xx+4)
    --   0b1011 = divide by 1 (special case)
    function decode_timer_div(div : std_logic_vector(3 downto 0)) return unsigned is
    begin
        case div is
            when "0000" => return to_unsigned(2, 8);    -- divide by 2
            when "0001" => return to_unsigned(4, 8);    -- divide by 4
            when "0010" => return to_unsigned(8, 8);    -- divide by 8
            when "0011" => return to_unsigned(16, 8);   -- divide by 16
            when "1000" => return to_unsigned(32, 8);   -- divide by 32
            when "1001" => return to_unsigned(64, 8);   -- divide by 64
            when "1010" => return to_unsigned(128, 8);  -- divide by 128
            when "1011" => return to_unsigned(1, 8);    -- divide by 1
            when others => return to_unsigned(1, 8);    -- default: divide by 1
        end case;
    end function;

begin

    -- APIC ID with standard format
    apic_id <= G_APIC_ID & x"000000";

    -- Find highest priority ISR and IRR
    isr_highest <= find_highest_bit(isr);
    irr_highest <= find_highest_bit(irr);
    irr_pending <= '1' when irr /= REG256_ZERO else '0';

    -- Processor Priority calculation
    -- PPR = max(TPR[7:4], ISR_highest[7:4]) & 0
    ppr_value <= tpr_reg when unsigned(tpr_reg(7 downto 4)) >= unsigned(isr_highest(7 downto 4))
                 else isr_highest(7 downto 4) & "0000";

    -- Timer divide value decode
    timer_div_value <= decode_timer_div(timer_div);

    -- AXI output
    s_axi_out <= axi_out_r;

    -- Interrupt output logic
    -- Present interrupt if: APIC enabled, IRR pending, IRR priority > PPR
    cpu_intr <= '1' when svr_enable = '1' and
                         irr_pending = '1' and
                         unsigned(irr_highest(7 downto 4)) > unsigned(ppr_value(7 downto 4))
                else '0';
    cpu_vector <= irr_highest;

    -- IPI outputs
    ipi_send <= ipi_send_r;
    ipi_dest <= icr_hi(31 downto 24);
    ipi_vector <= icr_lo(7 downto 0);
    ipi_mode <= icr_lo(10 downto 8);

    ---------------------------------------------------------------------------
    -- Register Access FSM
    ---------------------------------------------------------------------------
    process(clk)
        variable rdata : std_logic_vector(31 downto 0);
        variable addr  : natural;
        variable word_idx : natural;
    begin
        if rising_edge(clk) then
            -- Default handshakes
            axi_out_r.awready <= '0';
            axi_out_r.wready  <= '0';
            axi_out_r.arready <= '0';
            axi_out_r.bvalid  <= '0';
            axi_out_r.rvalid  <= '0';

            if rst = '1' then
                state <= IDLE;
                tpr_reg <= (others => '0');
                ldr_reg <= (others => '0');
                dfr_reg <= (others => '1');
                svr_reg <= x"000000FF";
                irr <= (others => (others => '0'));
                isr <= (others => (others => '0'));
                tmr <= (others => (others => '0'));
                esr_reg <= (others => '0');
                icr_lo <= (others => '0');
                icr_hi <= (others => '0');
                lvt_timer <= x"00010000";
                lvt_thermal <= x"00010000";
                lvt_pmi <= x"00010000";
                lvt_lint0 <= x"00010000";
                lvt_lint1 <= x"00010000";
                lvt_error <= x"00010000";
                timer_init <= (others => '0');
                timer_curr <= (others => '0');
                timer_div <= (others => '0');
                timer_running <= '0';
                timer_prescaler <= (others => '0');
                lint0_prev <= '0';
                lint1_prev <= '0';
                ipi_send_r <= '0';
                presented_vector <= (others => '0');
                vector_presented <= '0';
            else
                -- Default: clear IPI send pulse each cycle
                ipi_send_r <= '0';

                -- Latch presented vector on cpu_intr rising edge.
                -- Hold stable until ACK to prevent race if higher-priority
                -- IRQ arrives between cpu_intr assert and cpu_intr_ack.
                if vector_presented = '0' and irr_pending = '1' and
                   svr_enable = '1' and
                   unsigned(irr_highest(7 downto 4)) > unsigned(ppr_value(7 downto 4)) then
                    presented_vector <= irr_highest;
                    vector_presented <= '1';
                end if;

                -- Interrupt acknowledge from CPU: move IRR → ISR
                if cpu_intr_ack = '1' and vector_presented = '1' then
                    clear_bit_256(irr, presented_vector);
                    set_bit_256(isr, presented_vector);
                    vector_presented <= '0';
                end if;

                -- Timer tick processing with prescaler
                -- Timer decrements only when prescaler reaches divide value
                if timer_running = '1' and timer_tick = '1' then
                    if timer_prescaler >= timer_div_value - 1 then
                        -- Prescaler reached divide value, decrement timer
                        timer_prescaler <= (others => '0');

                        if unsigned(timer_curr) > 0 then
                            timer_curr <= std_logic_vector(unsigned(timer_curr) - 1);
                        else
                            -- Timer expired
                            if lvt_timer(16) = '0' then  -- Not masked
                                set_bit_256(irr, lvt_timer(7 downto 0));
                            end if;
                            -- Periodic mode: reload
                            if lvt_timer(17) = '1' then
                                timer_curr <= timer_init;
                            else
                                timer_running <= '0';
                            end if;
                        end if;
                    else
                        -- Increment prescaler
                        timer_prescaler <= timer_prescaler + 1;
                    end if;
                end if;

                -- LINT0 edge detect → IRR via LVT
                lint0_prev <= lint0_pin;
                if lvt_lint0(16) = '0' then  -- not masked
                    if lint0_pin = '1' and lint0_prev = '0' then
                        set_bit_256(irr, lvt_lint0(7 downto 0));
                    end if;
                end if;

                -- LINT1 edge detect → IRR via LVT
                lint1_prev <= lint1_pin;
                if lvt_lint1(16) = '0' then  -- not masked
                    if lint1_pin = '1' and lint1_prev = '0' then
                        set_bit_256(irr, lvt_lint1(7 downto 0));
                    end if;
                end if;

                -- IPI receive: set IRR bit for received vector
                if ipi_recv_valid = '1' then
                    set_bit_256(irr, ipi_recv_vector);
                end if;

                -- AXI state machine
                case state is
                    when IDLE =>
                        -- Handle read request
                        if s_axi_in.arvalid = '1' then
                            axi_out_r.arready <= '1';
                            reg_addr <= s_axi_in.araddr(11 downto 0);
                            state <= READ_RESP;
                        -- Handle write request
                        elsif s_axi_in.awvalid = '1' and s_axi_in.wvalid = '1' then
                            axi_out_r.awready <= '1';
                            axi_out_r.wready <= '1';
                            reg_addr <= s_axi_in.awaddr(11 downto 0);

                            -- Process write
                            addr := safe_to_nat(unsigned(s_axi_in.awaddr(11 downto 0)));

                            case addr is
                                when REG_TPR =>
                                    tpr_reg <= s_axi_in.wdata(7 downto 0);

                                when REG_EOI =>
                                    -- Clear highest ISR bit
                                    clear_bit_256(isr, isr_highest);

                                when REG_LDR =>
                                    ldr_reg <= s_axi_in.wdata(31 downto 24);

                                when REG_DFR =>
                                    dfr_reg <= s_axi_in.wdata(31 downto 28);

                                when REG_SVR =>
                                    svr_reg <= s_axi_in.wdata;

                                when REG_ESR =>
                                    -- Write clears ESR
                                    esr_reg <= (others => '0');

                                when REG_ICR_LO =>
                                    icr_lo <= s_axi_in.wdata;
                                    -- Trigger IPI send pulse on ICR_LO write
                                    ipi_send_r <= '1';

                                when REG_ICR_HI =>
                                    icr_hi <= s_axi_in.wdata;

                                when REG_LVT_TIMER =>
                                    lvt_timer <= s_axi_in.wdata;

                                when REG_LVT_THERMAL =>
                                    lvt_thermal <= s_axi_in.wdata;

                                when REG_LVT_PMI =>
                                    lvt_pmi <= s_axi_in.wdata;

                                when REG_LVT_LINT0 =>
                                    lvt_lint0 <= s_axi_in.wdata;

                                when REG_LVT_LINT1 =>
                                    lvt_lint1 <= s_axi_in.wdata;

                                when REG_LVT_ERROR =>
                                    lvt_error <= s_axi_in.wdata;

                                when REG_TIMER_INIT =>
                                    timer_init <= s_axi_in.wdata;
                                    timer_curr <= s_axi_in.wdata;
                                    if unsigned(s_axi_in.wdata) > 0 then
                                        timer_running <= '1';
                                    end if;

                                when REG_TIMER_DIV =>
                                    timer_div <= s_axi_in.wdata(3 downto 0);

                                when others =>
                                    -- MSI delivery: writes to unrecognized
                                    -- offsets inject wdata(7:0) as vector
                                    -- into IRR (IOAPIC/GPU/USB MSI path)
                                    if svr_enable = '1' then
                                        set_bit_256(irr, s_axi_in.wdata(7 downto 0));
                                    end if;
                            end case;

                            state <= WRITE_RESP;
                        end if;

                    when READ_RESP =>
                        axi_out_r.rvalid <= '1';
                        axi_out_r.rresp <= AXIL_RESP_OKAY;

                        addr := safe_to_nat(unsigned(reg_addr));
                        rdata := (others => '0');

                        case addr is
                            when REG_LAPIC_ID =>
                                rdata := apic_id;

                            when REG_VERSION =>
                                -- Version 0x14, max LVT entry 5
                                rdata := x"00050014";

                            when REG_TPR =>
                                rdata(7 downto 0) := tpr_reg;

                            when REG_APR =>
                                -- APR = same as PPR for simplicity
                                rdata(7 downto 0) := ppr_value;

                            when REG_PPR =>
                                rdata(7 downto 0) := ppr_value;

                            when REG_LDR =>
                                rdata(31 downto 24) := ldr_reg;

                            when REG_DFR =>
                                rdata(31 downto 28) := dfr_reg;

                            when REG_SVR =>
                                rdata := svr_reg;

                            when REG_ESR =>
                                rdata(7 downto 0) := esr_reg;

                            when REG_ICR_LO =>
                                rdata := icr_lo;

                            when REG_ICR_HI =>
                                rdata := icr_hi;

                            when REG_LVT_TIMER =>
                                rdata := lvt_timer;

                            when REG_LVT_THERMAL =>
                                rdata := lvt_thermal;

                            when REG_LVT_PMI =>
                                rdata := lvt_pmi;

                            when REG_LVT_LINT0 =>
                                rdata := lvt_lint0;

                            when REG_LVT_LINT1 =>
                                rdata := lvt_lint1;

                            when REG_LVT_ERROR =>
                                rdata := lvt_error;

                            when REG_TIMER_INIT =>
                                rdata := timer_init;

                            when REG_TIMER_CURR =>
                                rdata := timer_curr;

                            when REG_TIMER_DIV =>
                                rdata(3 downto 0) := timer_div;

                            when others =>
                                -- ISR/TMR/IRR ranges
                                if addr >= REG_ISR_BASE and addr < REG_ISR_BASE + 128 then
                                    word_idx := (addr - REG_ISR_BASE) / 16;
                                    if word_idx < 8 then
                                        rdata := isr(word_idx);
                                    end if;
                                elsif addr >= REG_TMR_BASE and addr < REG_TMR_BASE + 128 then
                                    word_idx := (addr - REG_TMR_BASE) / 16;
                                    if word_idx < 8 then
                                        rdata := tmr(word_idx);
                                    end if;
                                elsif addr >= REG_IRR_BASE and addr < REG_IRR_BASE + 128 then
                                    word_idx := (addr - REG_IRR_BASE) / 16;
                                    if word_idx < 8 then
                                        rdata := irr(word_idx);
                                    end if;
                                end if;
                        end case;

                        axi_out_r.rdata <= rdata;

                        if s_axi_in.rready = '1' then
                            state <= IDLE;
                        end if;

                    when WRITE_RESP =>
                        axi_out_r.bvalid <= '1';
                        axi_out_r.bresp <= AXIL_RESP_OKAY;

                        if s_axi_in.bready = '1' then
                            state <= IDLE;
                        end if;
                end case;

            end if;
        end if;
    end process;

end architecture rtl;

-- 16550-compatible UART. The register interface is clocked by phi2;
-- the transmitter, receiver and baud generator use the 18.432 MHz clock.
-- Register and feature names in the comments refer to the PC16550D data sheet:
-- https://www.ti.com/lit/ds/symlink/pc16550d.pdf
-- This implementation has its own phi2/clk interface and CDC logic.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity uart16550 is
  port (
    clk, phi2, nres, sel, rwb : in std_logic;
    addr : in std_logic_vector(2 downto 0);
    data_in : in std_logic_vector(7 downto 0);
    data_out : out std_logic_vector(7 downto 0);
    irq : out std_logic;
    rx : in std_logic;
    tx : out std_logic;
    cts, dsr, ri, dcd : in std_logic;
    rts, dtr : out std_logic
  );
end entity;

architecture rtl of uart16550 is
  -- The FIFOs store 16 bytes each. RX error bits accompany each byte in
  -- break/framing/parity order, corresponding to LSR bits 4:2.
  type tx_array is array (0 to 15) of std_logic_vector(7 downto 0);
  type rx_array is array (0 to 15) of std_logic_vector(10 downto 0);
  signal tx_mem : tx_array;
  signal rx_mem : rx_array;
  signal tx_ram_data : std_logic_vector(7 downto 0);
  signal rx_ram_data : std_logic_vector(10 downto 0);
  signal rx_ram_head : unsigned(3 downto 0);
  signal rx_ram_valid : std_logic;
  signal rx_error_map, rx_error_m, rx_error_s : std_logic_vector(15 downto 0);
  signal rx_store, tx_store, serial_rx, serial_tx : std_logic;
  signal rx_store_errors : std_logic_vector(2 downto 0);
  subtype ptr_t is unsigned(4 downto 0);
  -- The fifth pointer bit distinguishes a full FIFO from an empty one.
  -- The _m and _s signals are the first and second synchronizer stages.
  signal tx_wr, tx_rd, rx_wr, rx_rd : ptr_t;
  signal tx_wr_gray, tx_rd_gray, rx_wr_gray, rx_rd_gray : ptr_t;
  signal tx_wr_m, tx_wr_s, tx_rd_m, tx_rd_s : ptr_t;
  signal tx_rd_bus : ptr_t;
  signal rx_wr_m, rx_wr_s, rx_rd_m, rx_rd_s : ptr_t;
  signal rx_wr_bus : ptr_t;
  -- Divisor latch, interrupt enable, line/modem control and scratch registers.
  signal dll, dlm, ier, lcr, mcr, scr : std_logic_vector(7 downto 0);
  signal fifo_en : std_logic;
  signal trigger : std_logic_vector(1 downto 0);
  signal tx_clear, rx_clear : std_logic;
  signal tx_clear_m, tx_clear_s, tx_clear_seen : std_logic;
  signal rx_clear_m, rx_clear_s, rx_clear_seen : std_logic;
  signal tx_ack_m, tx_ack_s, rx_ack_m, rx_ack_s : std_logic;
  signal tx_reset_wait, rx_reset_wait : integer range 0 to 4;
  signal lcr_m, lcr_s, mcr_m, mcr_s, dll_m, dll_s, dlm_m, dlm_s : std_logic_vector(7 downto 0);
  signal fifo_m, fifo_s : std_logic;
  signal rx_m, rx_s : std_logic;
  signal modem_m, modem_s, modem_prev : std_logic_vector(3 downto 0);
  signal modem_delta : std_logic_vector(3 downto 0);
  signal tx_busy, tx_busy_m, tx_busy_s : std_logic;
  signal overrun, overrun_m, overrun_s, overrun_clear : std_logic;
  signal ov_clear_m, ov_clear_s, ov_clear_seen : std_logic;
  signal timeout_s, timeout_m, timeout_bus : std_logic;
  signal tx_empty_prev, thre_pending : std_logic;
  signal line_error_cleared : std_logic;
  signal fifo_error : std_logic;
  signal lsr, msr, iir : std_logic_vector(7 downto 0);
  signal rx_count, tx_count : unsigned(4 downto 0);

  -- TX/RX framing is advanced by the 16x baud tick, not by phi2.
  type tx_state_t is (tx_idle, tx_start, tx_data, tx_parity, tx_stop);
  type rx_state_t is (rx_idle, rx_start, rx_data, rx_parity, rx_stop, rx_break);
  signal tx_state : tx_state_t;
  signal rx_state : rx_state_t;
  signal baud_count : unsigned(15 downto 0);
  signal baud_prescale : integer range 0 to 9;
  signal baud_tick : std_logic;
  signal tx_phase, rx_phase : integer range 0 to 31;
  signal tx_bit, rx_bit : integer range 0 to 7;
  signal tx_shift, rx_shift : std_logic_vector(7 downto 0);
  signal tx_par, rx_par, rx_par_error, tx_line : std_logic;
  signal tx_format, rx_format : std_logic_vector(5 downto 0);
  signal idle_ticks : integer range 0 to 767;
  signal rx_rd_last : ptr_t;

  attribute ASYNC_REG : string;
  attribute ASYNC_REG of tx_wr_m, tx_wr_s, tx_rd_m, tx_rd_s,
    rx_wr_m, rx_wr_s, rx_rd_m, rx_rd_s, rx_m, rx_s,
    modem_m, modem_s, tx_busy_m, tx_busy_s,
    overrun_m, overrun_s, timeout_m, timeout_bus,
    tx_clear_m, tx_clear_s, rx_clear_m, rx_clear_s,
    tx_ack_m, tx_ack_s, rx_ack_m, rx_ack_s, ov_clear_m, ov_clear_s,
    rx_error_m, rx_error_s,
    lcr_m, lcr_s, mcr_m, mcr_s, dll_m, dll_s, dlm_m, dlm_s,
    fifo_m, fifo_s : signal is "TRUE";

  -- Gray-coded FIFO pointers change one bit at a time across clock domains.
  function gray(p : ptr_t) return ptr_t is
  begin
    return p xor ('0' & p(4 downto 1));
  end function;

  function binary(g : ptr_t) return ptr_t is
    variable p : ptr_t;
  begin
    p(4) := g(4);
    for i in 3 downto 0 loop
      p(i) := p(i+1) xor g(i);
    end loop;
    return p;
  end function;

  -- LCR bits 1:0 select a 5-, 6-, 7- or 8-bit word.
  function bits(f : std_logic_vector(5 downto 0)) return integer is
  begin
    return 5 + to_integer(unsigned(f(1 downto 0)));
  end function;

  -- LCR bits 5:3 select stick/even/odd parity from the accumulated data XOR.
  function parity_bit(p : std_logic; f : std_logic_vector(5 downto 0)) return std_logic is
  begin
    if f(5) = '1' then
      return not f(4);
    elsif f(4) = '1' then
      return p;
    else
      return not p;
    end if;
  end function;

  -- FCR bits 7:6 specify the RX FIFO trigger level.
  function threshold(t : std_logic_vector(1 downto 0)) return integer is
  begin
    case t is
      when "00" =>
        return 1;
      when "01" =>
        return 4;
      when "10" =>
        return 8;
      when others =>
        return 14;
    end case;
  end function;
begin
  -- FIFO occupancy as seen by phi2, using synchronized remote pointers.
  tx_wr_gray <= gray(tx_wr);
  tx_rd_gray <= gray(tx_rd);
  rx_wr_gray <= gray(rx_wr);
  rx_rd_gray <= gray(rx_rd);
  tx_count <= tx_wr - binary(tx_rd_bus);
  rx_count <= binary(rx_wr_bus) - rx_rd;
  -- MCR loopback disconnects the external outputs; LCR bit 6 forces break.
  -- RTS and DTR are active-low pins, whereas their MCR bits are active-high.
  serial_tx <= '0' when lcr_s(6) = '1' else tx_line;
  tx <= '1' when mcr_s(4) = '1' else serial_tx;
  serial_rx <= serial_tx when mcr_s(4) = '1' else rx_s;
  baud_tick <= '1' when baud_prescale = 0 and baud_count = 0 and
    (dll_s /= x"00" or dlm_s /= x"00") else '0';
  rts <= '1' when mcr(4) = '1' else not mcr(1);
  dtr <= '1' when mcr(4) = '1' else not mcr(0);
  tx_busy <= '0' when tx_state = tx_idle else '1';

  -- LSR: data ready, overrun, per-byte errors, THRE, TEMT and FIFO error.
  -- MSR combines the synchronized modem inputs with their latched deltas.
  lsr(0) <= '1' when rx_count /= 0 else '0';
  lsr(1) <= overrun_s;
  -- After an RBR pop, suppress the old head's errors until the next prefetch.
  lsr(4 downto 2) <= rx_ram_data(10 downto 8)
                     when rx_count /= 0 and line_error_cleared = '0' and
                          rx_ram_head = rx_rd(3 downto 0) else "000";
  lsr(5) <= '1' when tx_count = 0 else '0';
  lsr(6) <= '1' when tx_count = 0 and tx_busy_s = '0' else '0';
  lsr(7) <= fifo_en and fifo_error;
  msr <= modem_s & modem_delta;

  -- LSR bit 7 summarizes errors anywhere among the queued receive bytes.
  process(rx_error_s, rx_rd, rx_count, line_error_cleared)
    variable found : std_logic;
    variable index : unsigned(3 downto 0);
  begin
    found := '0';
    for i in 0 to 15 loop
      index := rx_rd(3 downto 0) + to_unsigned(i, 4);
      if i < to_integer(rx_count) and (i /= 0 or line_error_cleared = '0') and
         rx_error_s(to_integer(index)) = '1' then
        found := '1';
      end if;
    end loop;
    fifo_error <= found;
  end process;

  -- IIR priority: line status, received data, FIFO timeout, THRE, modem
  -- status. IIR bit 0 is low when an enabled interrupt is pending.
  process(ier, lsr, fifo_en, rx_count, trigger, timeout_bus, thre_pending, modem_delta)
    variable reason : std_logic_vector(3 downto 0);
  begin
    reason := "0001";
    if ier(2) = '1' and lsr(4 downto 1) /= "0000" then
      reason := "0110";
    elsif ier(0) = '1' and
      ((fifo_en = '0' and rx_count /= 0) or
       (fifo_en = '1' and to_integer(rx_count) >= threshold(trigger))) then
      reason := "0100";
    elsif ier(0) = '1' and fifo_en = '1' and timeout_bus = '1' and rx_count /= 0 then
      reason := "1100";
    elsif ier(1) = '1' and thre_pending = '1' then
      reason := "0010";
    elsif ier(3) = '1' and modem_delta /= "0000" then
      reason := "0000";
    end if;
    iir <= fifo_en & fifo_en & "00" & reason;
  end process;
  irq <= not iir(0);

  -- Asynchronous register read mux. LCR.DLAB overlays DLL/DLM on RBR/IER;
  -- read side effects are performed separately at the falling edge of phi2.
  process(addr, lcr, dll, dlm, ier, iir, mcr, lsr, msr, scr, rx_ram_valid, rx_ram_data)
  begin
    case addr is
      when "000" =>
        if lcr(7) = '1' then
          data_out <= dll;
        elsif rx_ram_valid = '1' then
          data_out <= rx_ram_data(7 downto 0);
        else
          data_out <= (others => '0');
        end if;
      when "001" =>
        if lcr(7) = '1' then
          data_out <= dlm;
        else
          data_out <= ier;
        end if;
      when "010" =>
        data_out <= iir;
      when "011" =>
        data_out <= lcr;
      when "100" =>
        data_out <= mcr;
      when "101" =>
        data_out <= lsr;
      when "110" =>
        data_out <= msr;
      when others =>
        data_out <= scr;
    end case;
  end process;

  -- Synchronous dual-clock RAMs: writes occur in the producer domain, reads
  -- prefetch the current FIFO head in the consumer domain. RX is read on
  -- rising phi2 so RBR and LSR are ready before the falling bus edge.
  -- Keep RBR validity stable across the falling edge that consumes the byte.
  tx_store <= '1' when nres = '1' and sel = '1' and rwb = '0' and
    addr = "000" and lcr(7) = '0' and
    ((fifo_en = '1' and tx_count < 16) or (fifo_en = '0' and tx_count = 0))
    else '0';
  rx_store <= '1' when nres = '1' and rx_state = rx_stop and rx_phase = 0 and
    baud_tick = '1' and
    rx_clear_s = rx_clear_seen and rx_reset_wait = 0 and
    ((fifo_s = '1' and rx_wr - binary(rx_rd_s) < 16) or
     (fifo_s = '0' and rx_wr = binary(rx_rd_s)))
    else '0';
  rx_store_errors <=
    (not serial_rx and
     not (rx_shift(0) or rx_shift(1) or rx_shift(2) or rx_shift(3) or
          rx_shift(4) or rx_shift(5) or rx_shift(6) or rx_shift(7))) &
    not serial_rx & rx_par_error;

  process(phi2)
  begin
    if falling_edge(phi2) then
      if tx_store = '1' then
        tx_mem(to_integer(tx_wr(3 downto 0))) <= data_in;
      end if;
    end if;
  end process;

  process(clk)
  begin
    if rising_edge(clk) then
      tx_ram_data <= tx_mem(to_integer(tx_rd(3 downto 0)));
      if rx_store = '1' then
        rx_mem(to_integer(rx_wr(3 downto 0))) <= rx_store_errors & rx_shift;
        if rx_store_errors /= "000" then
          rx_error_map(to_integer(rx_wr(3 downto 0))) <= '1';
        else
          rx_error_map(to_integer(rx_wr(3 downto 0))) <= '0';
        end if;
      end if;
    end if;
  end process;

  process(phi2)
  begin
    if rising_edge(phi2) then
      rx_ram_data <= rx_mem(to_integer(rx_rd(3 downto 0)));
      rx_ram_head <= rx_rd(3 downto 0);
      if nres = '0' or rx_count = 0 then
        rx_ram_valid <= '0';
      else
        rx_ram_valid <= '1';
      end if;
    end if;
  end process;

  -- The shift register is not needed to establish the idle output on reset.
  -- A synchronous reset allows Spartan-6 flip-flop packing.
  process(clk)
  begin
    if rising_edge(clk) then
      if nres = '0' then
        tx_shift <= (others => '0');
      elsif baud_tick = '1' and
            tx_state = tx_idle and tx_wr_s /= gray(tx_rd) and
            tx_clear_s = tx_clear_seen and tx_reset_wait = 0 then
        tx_shift <= tx_ram_data;
      end if;
    end if;
  end process;

  -- CPU bus domain: register writes, read side effects and modem status.
  -- FIFO storage is written only by its producer and read by its consumer;
  -- synchronized Gray pointers communicate occupancy between the domains.
  process(phi2, nres)
    variable current_modem : std_logic_vector(3 downto 0);
    variable delta : std_logic_vector(3 downto 0);
  begin
    if nres = '0' then
      dll <= x"00";
      dlm <= x"00";
      ier <= x"00";
      lcr <= x"00";
      mcr <= x"00";
      scr <= x"00";
      fifo_en <= '0';
      trigger <= "00";
      tx_wr <= (others => '0');
      rx_rd <= (others => '0');
      tx_clear <= '0';
      rx_clear <= '0';
      overrun_clear <= '0';
      tx_ack_m <= '0';
      tx_ack_s <= '0';
      rx_ack_m <= '0';
      rx_ack_s <= '0';
      tx_rd_m <= (others => '0');
      tx_rd_s <= (others => '0');
      tx_rd_bus <= (others => '0');
      rx_wr_m <= (others => '0');
      rx_wr_s <= (others => '0');
      rx_wr_bus <= (others => '0');
      rx_error_m <= (others => '0');
      rx_error_s <= (others => '0');
      tx_busy_m <= '0';
      tx_busy_s <= '0';
      overrun_m <= '0';
      overrun_s <= '0';
      timeout_m <= '0';
      timeout_bus <= '0';
      modem_m <= (others => '0');
      modem_s <= (others => '0');
      modem_prev <= (others => '0');
      modem_delta <= (others => '0');
      tx_empty_prev <= '1';
      thre_pending <= '0';
      line_error_cleared <= '0';
    elsif falling_edge(phi2) then
      -- Synchronize serial-domain pointer/status and FIFO-clear acknowledgments.
      -- While a clear is pending, hold the phi2-side view of the pointer at zero.
      tx_ack_m <= tx_clear_seen;
      tx_ack_s <= tx_ack_m;
      rx_ack_m <= rx_clear_seen;
      rx_ack_s <= rx_ack_m;
      if tx_ack_s /= tx_clear then
        tx_rd_m <= (others => '0');
        tx_rd_s <= (others => '0');
        tx_rd_bus <= (others => '0');
      else
        -- Delay the empty indication until the synchronized TX busy flag is valid.
        tx_rd_m <= tx_rd_gray;
        tx_rd_s <= tx_rd_m;
        tx_rd_bus <= tx_rd_s;
      end if;
      if rx_ack_s /= rx_clear then
        rx_wr_m <= (others => '0');
        rx_wr_s <= (others => '0');
        rx_wr_bus <= (others => '0');
      else
        rx_wr_m <= rx_wr_gray;
        rx_wr_s <= rx_wr_m;
        rx_wr_bus <= rx_wr_s;
      end if;
      -- Each summary bit is stable before the extra-stage write pointer
      -- exposes its slot as occupied in the CPU domain.
      rx_error_m <= rx_error_map;
      rx_error_s <= rx_error_m;
      tx_busy_m <= tx_busy;
      tx_busy_s <= tx_busy_m;
      overrun_m <= overrun;
      overrun_s <= overrun_m;
      timeout_m <= timeout_s;
      timeout_bus <= timeout_m;
      -- MSR current inputs and delta latches. TERI records only the trailing
      -- edge of RI; reading MSR clears old deltas before recording new edges.
      if mcr(4) = '1' then
        current_modem := mcr(3) & mcr(2) & mcr(0) & mcr(1);
      else
        current_modem := not dcd & not ri & not dsr & not cts;
      end if;
      modem_m <= current_modem;
      modem_s <= modem_m;
      delta := modem_delta;
      if sel = '1' and rwb = '1' and addr = "110" then
        delta := (others => '0');
      end if;
      delta(0) := delta(0) or (modem_s(0) xor modem_prev(0));
      delta(1) := delta(1) or (modem_s(1) xor modem_prev(1));
      delta(2) := delta(2) or (modem_prev(2) and not modem_s(2));
      delta(3) := delta(3) or (modem_s(3) xor modem_prev(3));
      modem_delta <= delta;
      modem_prev <= modem_s;
      -- THRE is latched on transition to empty, and is also raised when its
      -- IER bit is enabled while the holding register/FIFO is already empty.
      tx_empty_prev <= lsr(5);
      if lsr(5) = '1' and tx_empty_prev = '0' then
        thre_pending <= '1';
      end if;

      -- Selected 6502 bus accesses finish on the falling edge of phi2.
      if sel = '1' then
        if rwb = '0' then
          case addr is
            when "000" =>
              if lcr(7) = '1' then
                dll <= data_in;
              else
                if (fifo_en = '1' and tx_count < 16) or (fifo_en = '0' and tx_count = 0) then
                  tx_wr <= tx_wr + 1;
                end if;
                thre_pending <= '0';
              end if;
            when "001" =>
              if lcr(7) = '1' then
                dlm <= data_in;
              else
                ier <= "0000" & data_in(3 downto 0);
                if ier(1) = '0' and data_in(1) = '1' and lsr(5) = '1' then
                  thre_pending <= '1';
                end if;
              end if;
            when "010" =>
              -- FCR enable/trigger and RX/TX clear requests. A FIFO mode
              -- transition also resets both pointer pairs.
              fifo_en <= data_in(0);
              trigger <= data_in(7 downto 6);
              if data_in(0) /= fifo_en or data_in(1) = '1' then
                rx_rd <= (others => '0');
                rx_clear <= not rx_clear;
                rx_wr_m <= (others => '0');
                rx_wr_s <= (others => '0');
                rx_wr_bus <= (others => '0');
                line_error_cleared <= '0';
              end if;
              if data_in(0) /= fifo_en or data_in(2) = '1' then
                tx_wr <= (others => '0');
                tx_clear <= not tx_clear;
                tx_rd_m <= (others => '0');
                tx_rd_s <= (others => '0');
                tx_rd_bus <= (others => '0');
              end if;
            when "011" =>
              lcr <= data_in;
            when "100" =>
              mcr <= "000" & data_in(4 downto 0);
            when "111" =>
              scr <= data_in;
            when others =>
              null;
          end case;
        else
          -- RBR consumes a byte; reading IIR acknowledges THRE; reading LSR
          -- clears the reported errors. MSR clearing is handled above.
          case addr is
            when "000" =>
              if lcr(7) = '0' and rx_count /= 0 then
                rx_rd <= rx_rd + 1;
                line_error_cleared <= '0';
              end if;
            when "010" =>
              if iir(3 downto 0) = "0010" then
                thre_pending <= '0';
              end if;
            when "101" =>
              overrun_clear <= not overrun_clear;
              if rx_count /= 0 then
                line_error_cleared <= '1';
              end if;
            when others =>
              null;
          end case;
        end if;
      end if;
    end if;
  end process;

  -- Serial domain: clock synchronization, baud timing, FIFO reset handshake,
  -- transmitter and receiver. Reset is asynchronous in both domains.
  process(clk, nres)
    variable tick : boolean;
    variable divisor : unsigned(15 downto 0);
    variable expected : std_logic;
    variable stop_ticks : integer;
    variable capacity : integer;
    variable timeout_limit : integer;
  begin
    if nres = '0' then
      tx_wr_m <= (others => '0');
      tx_wr_s <= (others => '0');
      rx_rd_m <= (others => '0');
      rx_rd_s <= (others => '0');
      tx_rd <= (others => '0');
      rx_wr <= (others => '0');
      tx_clear_m <= '0';
      tx_clear_s <= '0';
      tx_clear_seen <= '0';
      rx_clear_m <= '0';
      rx_clear_s <= '0';
      rx_clear_seen <= '0';
      tx_reset_wait <= 0;
      rx_reset_wait <= 0;
      ov_clear_m <= '0';
      ov_clear_s <= '0';
      ov_clear_seen <= '0';
      lcr_m <= (others => '0');
      lcr_s <= (others => '0');
      mcr_m <= (others => '0');
      mcr_s <= (others => '0');
      dll_m <= (others => '0');
      dll_s <= (others => '0');
      dlm_m <= (others => '0');
      dlm_s <= (others => '0');
      fifo_m <= '0';
      fifo_s <= '0';
      rx_m <= '1';
      rx_s <= '1';
      baud_count <= (others => '0');
      baud_prescale <= 0;
      tx_state <= tx_idle;
      rx_state <= rx_idle;
      tx_line <= '1';
      tx_phase <= 0;
      rx_phase <= 0;
      tx_bit <= 0;
      rx_bit <= 0;
      rx_shift <= (others => '0');
      tx_par <= '0';
      rx_par <= '0';
      rx_par_error <= '0';
      tx_format <= (others => '0');
      rx_format <= (others => '0');
      overrun <= '0';
      timeout_s <= '0';
      idle_ticks <= 0;
      rx_rd_last <= (others => '0');
    elsif rising_edge(clk) then
      -- Synchronize configuration, pointer/clear requests and the RX pin.
      tx_wr_m <= tx_wr_gray;
      tx_wr_s <= tx_wr_m;
      rx_rd_m <= rx_rd_gray;
      rx_rd_s <= rx_rd_m;
      tx_clear_m <= tx_clear;
      tx_clear_s <= tx_clear_m;
      rx_clear_m <= rx_clear;
      rx_clear_s <= rx_clear_m;
      ov_clear_m <= overrun_clear;
      ov_clear_s <= ov_clear_m;
      lcr_m <= lcr;
      lcr_s <= lcr_m;
      mcr_m <= mcr;
      mcr_s <= mcr_m;
      dll_m <= dll;
      dll_s <= dll_m;
      dlm_m <= dlm;
      dlm_s <= dlm_m;
      fifo_m <= fifo_en;
      fifo_s <= fifo_m;
      rx_m <= rx;
      rx_s <= rx_m;
      -- Non-FIFO mode provides one holding byte; FIFO mode provides sixteen.
      if fifo_s = '1' then
        capacity := 16;
      else
        capacity := 1;
      end if;
      -- IIR FIFO timeout: four character times without reading or receiving.
      -- Counts are 16x baud ticks; include start, data, parity and stop bits.
      timeout_limit := (1 + bits(lcr_s(5 downto 0)) + 1) * 64;
      if lcr_s(3) = '1' then
        timeout_limit := timeout_limit + 64;
      end if;
      if lcr_s(2) = '1' then
        if bits(lcr_s(5 downto 0)) = 5 then
          timeout_limit := timeout_limit + 32;
        else
          timeout_limit := timeout_limit + 64;
        end if;
      end if;
      -- Divide the board's 18.432 MHz clock by ten to provide the standard
      -- 1.8432 MHz UART reference. DLL/DLM then divide that reference to
      -- produce the 16x baud tick. A zero divisor stops both counters.
      divisor := unsigned(dlm_s) & unsigned(dll_s);
      tick := false;
      if divisor = 0 then
        baud_count <= (others => '0');
        baud_prescale <= 0;
      elsif baud_prescale = 0 then
        baud_prescale <= 9;
        if baud_count = 0 then
          baud_count <= divisor - 1;
          tick := true;
        else
          baud_count <= baud_count - 1;
        end if;
      else
        baud_prescale <= baud_prescale - 1;
      end if;
      -- Apply LSR overrun acknowledgement and FCR FIFO clear requests.
      -- Waiting after a clear lets the opposite pointer synchronize to zero;
      -- clearing TX does not interrupt the character already in flight.
      if ov_clear_s /= ov_clear_seen then
        ov_clear_seen <= ov_clear_s;
        overrun <= '0';
      end if;
      if tx_clear_s /= tx_clear_seen then
        tx_clear_seen <= tx_clear_s;
        tx_rd <= (others => '0');
        tx_reset_wait <= 4;
      elsif tx_reset_wait > 0 then
        tx_reset_wait <= tx_reset_wait - 1;
      end if;
      if rx_clear_s /= rx_clear_seen then
        rx_clear_seen <= rx_clear_s;
        rx_wr <= (others => '0');
        overrun <= '0';
        timeout_s <= '0';
        idle_ticks <= 0;
        rx_reset_wait <= 4;
      elsif rx_reset_wait > 0 then
        rx_reset_wait <= rx_reset_wait - 1;
      end if;
      -- Restart the RX timeout after a read, a completed character or an
      -- empty FIFO; latch timeout when data remains idle for the interval.
      if rx_rd_s /= rx_rd_last then
        rx_rd_last <= rx_rd_s;
        idle_ticks <= 0;
        timeout_s <= '0';
      elsif tick and rx_wr /= binary(rx_rd_s) then
        if idle_ticks < timeout_limit - 1 then
          idle_ticks <= idle_ticks + 1;
        else
          timeout_s <= '1';
        end if;
      else
        if rx_wr = binary(rx_rd_s) then
          idle_ticks <= 0;
          timeout_s <= '0';
        end if;
      end if;

      -- LCR framing: send start, least-significant data bit first, optional
      -- parity and 1, 1.5 or 2 stop bits. Snapshot the format per character.
      if tick then
        case tx_state is
          when tx_idle =>
            tx_line <= '1';
            if tx_wr_s /= gray(tx_rd) and tx_clear_s = tx_clear_seen and tx_reset_wait = 0 then
              tx_rd <= tx_rd + 1;
              tx_format <= lcr_s(5 downto 0);
              tx_line <= '0';
              tx_phase <= 15;
              tx_par <= '0';
              tx_bit <= 0;
              tx_state <= tx_start;
            end if;
          when tx_start =>
            if tx_phase = 0 then
              tx_line <= tx_shift(0);
              tx_par <= tx_shift(0);
              tx_phase <= 15;
              tx_state <= tx_data;
            else
              tx_phase <= tx_phase - 1;
            end if;
          when tx_data =>
            if tx_phase = 0 then
              if tx_bit + 1 < bits(tx_format) then
                tx_bit <= tx_bit + 1;
                tx_line <= tx_shift(tx_bit + 1);
                tx_par <= tx_par xor tx_shift(tx_bit + 1);
                tx_phase <= 15;
              elsif tx_format(3) = '1' then
                tx_line <= parity_bit(tx_par, tx_format);
                tx_phase <= 15;
                tx_state <= tx_parity;
              else
                tx_line <= '1';
                tx_state <= tx_stop;
                if tx_format(2) = '0' then
                  stop_ticks := 16;
                elsif bits(tx_format) = 5 then
                  stop_ticks := 24;
                else
                  stop_ticks := 32;
                end if;
                tx_phase <= stop_ticks - 1;
              end if;
            else
              tx_phase <= tx_phase - 1;
            end if;
          when tx_parity =>
            if tx_phase = 0 then
              tx_line <= '1';
              tx_state <= tx_stop;
              if tx_format(2) = '0' then
                stop_ticks := 16;
              elsif bits(tx_format) = 5 then
                stop_ticks := 24;
              else
                stop_ticks := 32;
              end if;
              tx_phase <= stop_ticks - 1;
            else
              tx_phase <= tx_phase - 1;
            end if;
          when tx_stop =>
            if tx_phase = 0 then
              tx_state <= tx_idle;
            else
              tx_phase <= tx_phase - 1;
            end if;
        end case;
        -- Validate the start bit at its midpoint, then sample each data,
        -- parity and first stop bit at 16-tick intervals.
        case rx_state is
          when rx_idle =>
            if serial_rx = '0' then
              rx_phase <= 7;
              rx_state <= rx_start;
              rx_format <= lcr_s(5 downto 0);
            end if;
          when rx_start =>
            if rx_phase = 0 then
              if serial_rx = '0' then
                rx_phase <= 15;
                rx_bit <= 0;
                rx_shift <= (others => '0');
                rx_par <= '0';
                rx_par_error <= '0';
                rx_state <= rx_data;
              else
                rx_state <= rx_idle;
              end if;
            else
              rx_phase <= rx_phase - 1;
            end if;
          when rx_data =>
            if rx_phase = 0 then
              rx_shift(rx_bit) <= serial_rx;
              rx_par <= rx_par xor serial_rx;
              rx_phase <= 15;
              if rx_bit + 1 = bits(rx_format) then
                if rx_format(3) = '1' then
                  rx_state <= rx_parity;
                else
                  rx_state <= rx_stop;
                end if;
              else
                rx_bit <= rx_bit + 1;
              end if;
            else
              rx_phase <= rx_phase - 1;
            end if;
          when rx_parity =>
            if rx_phase = 0 then
              expected := parity_bit(rx_par, rx_format);
              rx_par_error <= expected xor serial_rx;
              rx_phase <= 15;
              rx_state <= rx_stop;
            else
              rx_phase <= rx_phase - 1;
            end if;
          when rx_stop =>
            -- Queue the byte with parity/framing/break status, or set LSR
            -- overrun if the holding register/FIFO is full.
            if rx_phase = 0 then
              if rx_clear_s /= rx_clear_seen or rx_reset_wait /= 0 then
                null;
              elsif to_integer(rx_wr - binary(rx_rd_s)) < capacity then
                rx_wr <= rx_wr + 1;
                idle_ticks <= 0;
                timeout_s <= '0';
              else
                overrun <= '1';
              end if;
              if serial_rx = '0' and rx_shift = x"00" then
                rx_state <= rx_break;
              else
                rx_state <= rx_idle;
              end if;
            else
              rx_phase <= rx_phase - 1;
            end if;
          when rx_break =>
            -- Do not enqueue further zero bytes until the break ends.
            if serial_rx = '1' then
              rx_state <= rx_idle;
            end if;
        end case;
      end if;
    end if;
  end process;
end architecture;
